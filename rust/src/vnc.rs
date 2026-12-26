use std::collections::{HashMap, HashSet};
use std::pin::Pin;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, LazyLock};
use std::task::{Context as TaskContext, Poll};
use std::time::Duration;

use ::vnc::{
    DesktopStatus, ExtendedClipboard, PixelFormat, Rect, ResizeError, VncClient, VncConnector,
    VncError, VncEvent, X11Event,
};
use anyhow::{anyhow, bail, Context, Result};
use tokio::io::{AsyncRead, AsyncWrite, ReadBuf};
use tokio::net::TcpStream;
use tokio::sync::{mpsc, oneshot, watch, Mutex};
use tokio::time::{Instant, MissedTickBehavior};
use tokio_util::sync::CancellationToken;

use crate::api::desktop::{
    DesktopClipboardEvent, DesktopCursor, DesktopFrame, DesktopNetworkStats,
};
use crate::api::vnc::VncInputEvent;
use crate::desktop::{ImageLease, Transport};
use crate::desktop_audio::SessionAudio;
use crate::desktop_frame::{FrameEncoder, OpaquePixels};
use crate::desktop_frame_stream::ProducerVisibility;
use crate::desktop_network::{
    DesktopNetworkTracker, QualityTier, TcpInfoSampler, QUALITY_MODE_AUTO, QUALITY_MODE_LOW,
    TRANSPORT_TCP, TRANSPORT_TUNNEL,
};

mod quality;
use quality::WireQuality;

#[cfg(test)]
#[path = "vnc_tests.rs"]
pub(crate) mod tests;

const TIMEOUT: Duration = Duration::from_secs(30);
const INPUT_TIMEOUT: Duration = Duration::from_secs(5);
const FRAME_INTERVAL: Duration = Duration::from_millis(16);
const PARTIAL_FLUSH: Duration = Duration::from_millis(80);
const MAX_UNCONSUMED_UPDATES: u8 = 2;
const SLOW_UPDATE: Duration = Duration::from_millis(120);
const MAX_PIXELS: usize = 24_000_000;
const MAX_INPUT_BATCH: usize = 64;
const MAX_CLIPBOARD_TEXT: usize = 1024 * 1024;
static SESSIONS: LazyLock<Mutex<HashMap<u32, Arc<Session>>>> = LazyLock::new(Default::default);

pub(crate) fn reserve_session_id() -> u32 {
    crate::desktop_frame::reserve_desktop_session_id()
}

pub(crate) fn validate_desktop_size(width: u16, height: u16) -> Result<()> {
    let count = usize::from(width) * usize::from(height);
    if width == 0 || height == 0 || width > 8192 || height > 8192 || count > MAX_PIXELS {
        bail!("VNC 画面尺寸无效或过大");
    }
    Ok(())
}

struct MeteredTransport {
    inner: Transport,
    rx_bytes: Arc<AtomicU64>,
}

impl AsyncRead for MeteredTransport {
    fn poll_read(
        self: Pin<&mut Self>,
        cx: &mut TaskContext<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<std::io::Result<()>> {
        let this = self.get_mut();
        let before = buf.filled().len();
        let poll = Pin::new(&mut this.inner).poll_read(cx, buf);
        if matches!(poll, Poll::Ready(Ok(()))) {
            let read = buf.filled().len().saturating_sub(before);
            if read > 0 {
                this.rx_bytes.fetch_add(read as u64, Ordering::Relaxed);
            }
        }
        poll
    }
}

impl AsyncWrite for MeteredTransport {
    fn poll_write(
        self: Pin<&mut Self>,
        cx: &mut TaskContext<'_>,
        buf: &[u8],
    ) -> Poll<std::io::Result<usize>> {
        Pin::new(&mut self.get_mut().inner).poll_write(cx, buf)
    }

    fn poll_flush(self: Pin<&mut Self>, cx: &mut TaskContext<'_>) -> Poll<std::io::Result<()>> {
        Pin::new(&mut self.get_mut().inner).poll_flush(cx)
    }

    fn poll_shutdown(self: Pin<&mut Self>, cx: &mut TaskContext<'_>) -> Poll<std::io::Result<()>> {
        Pin::new(&mut self.get_mut().inner).poll_shutdown(cx)
    }
}

struct VncClipboard {
    state: std::sync::Mutex<VncClipboardState>,
    events: watch::Sender<DesktopClipboardEvent>,
}

#[derive(Default)]
struct VncClipboardState {
    active: bool,
    sequence: u32,
    last_text: Option<String>,
    local_text: Option<String>,
    capabilities: u32,
    remote_offer: Option<u32>,
    requested_offer: Option<u32>,
    queued_offer: Option<u32>,
}

impl VncClipboardState {
    fn supports(&self, flags: u32) -> bool {
        self.capabilities & flags == flags
    }

    fn can_notify(&self) -> bool {
        self.supports(
            ExtendedClipboard::TEXT | ExtendedClipboard::NOTIFY | ExtendedClipboard::PROVIDE,
        )
    }

    fn clear_remote(&mut self) -> bool {
        self.queued_offer = None;
        self.remote_offer.take().is_some()
    }
}

impl VncClipboard {
    fn new() -> Self {
        Self {
            state: std::sync::Mutex::new(VncClipboardState::default()),
            events: watch::channel(DesktopClipboardEvent::default()).0,
        }
    }

    fn set_active(&self, active: bool) {
        let mut state = self
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        state.active = active;
        state.clear_remote();
        state.local_text = None;
        if active {
            state.sequence = state.sequence.wrapping_add(1).max(1);
            let sequence = state.sequence;
            self.events.send_replace(DesktopClipboardEvent {
                sequence,
                kind: 0,
                ..Default::default()
            });
        }
    }

    fn announce_local(&self, text: Option<String>) -> Option<ExtendedClipboard> {
        let mut state = self
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if !state.active {
            return None;
        }
        state.clear_remote();
        state.local_text = text;
        state
            .can_notify()
            .then(|| ExtendedClipboard::Notify(state.local_text.is_some()))
    }

    fn legacy_paste(&self) -> Option<String> {
        let mut state = self
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if !state.active || state.can_notify() {
            return None;
        }
        let text = state.local_text.clone()?;
        state.last_text = Some(text.clone());
        Some(text)
    }

    fn request(&self, offer_id: u32) -> Result<bool> {
        let mut state = self
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if !state.active || state.remote_offer != Some(offer_id) {
            bail!("远端剪贴板已变更，请重新复制");
        }
        if let Some(pending) = state.requested_offer {
            if pending != offer_id {
                // Provide carries no ID. Wait for the old reply before
                // asking for a newer copy.
                state.queued_offer = Some(offer_id);
            }
            return Ok(false);
        }
        state.requested_offer = Some(offer_id);
        Ok(true)
    }

    fn cancel(&self) {
        let mut state = self
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        state.clear_remote();
    }

    fn extended(&self, message: ExtendedClipboard) -> [Option<ExtendedClipboard>; 2] {
        use ExtendedClipboard as Clip;
        let mut state = self
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let reply = match message {
            Clip::Capabilities(flags) => {
                state.capabilities = flags;
                return [
                    Some(Clip::Capabilities(
                        Clip::TEXT | Clip::REQUEST | Clip::PEEK | Clip::NOTIFY | Clip::PROVIDE,
                    )),
                    (state.active && state.local_text.is_some() && state.can_notify())
                        .then_some(Clip::Notify(true)),
                ];
            }
            Clip::RequestText if state.can_notify() => Some(Clip::Provide(if state.active {
                state.local_text.clone()
            } else {
                None
            })),
            Clip::Peek if state.can_notify() => {
                Some(Clip::Notify(state.active && state.local_text.is_some()))
            }
            Clip::Notify(has_text) if state.active => {
                let had_offer = state.clear_remote();
                if has_text && state.supports(Clip::TEXT | Clip::REQUEST) {
                    state.sequence = state.sequence.wrapping_add(1).max(1);
                    let offer_id = state.sequence;
                    state.remote_offer = Some(offer_id);
                    state.local_text = None;
                    self.events.send_replace(DesktopClipboardEvent {
                        sequence: offer_id,
                        kind: 5,
                        offer_id,
                        ..Default::default()
                    });
                } else if had_offer {
                    state.sequence = state.sequence.wrapping_add(1).max(1);
                    self.events.send_replace(DesktopClipboardEvent {
                        sequence: state.sequence,
                        kind: 7,
                        ..Default::default()
                    });
                }
                None
            }
            Clip::Provide(text) => {
                // There are no IDs in this protocol. Never assign an old reply to a new copy.
                if let Some(offer_id) = state.requested_offer.take() {
                    if state.active && state.remote_offer == Some(offer_id) {
                        state.sequence = state.sequence.wrapping_add(1).max(1);
                        self.events.send_replace(DesktopClipboardEvent {
                            sequence: state.sequence,
                            offer_id,
                            kind: if text.is_some() { 1 } else { 4 },
                            error: text
                                .is_none()
                                .then(|| "无法读取远端剪贴板，请重新复制".into()),
                            text,
                            ..Default::default()
                        });
                    }
                }
                let queued = state.queued_offer.take();
                if state.active && queued.is_some() && queued == state.remote_offer {
                    state.requested_offer = queued;
                    Some(Clip::RequestText)
                } else {
                    None
                }
            }
            _ => None,
        };
        [reply, None]
    }

    fn receive_remote(&self, text: String) {
        let mut state = self
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if !state.active || state.last_text.as_deref() == Some(text.as_str()) {
            return;
        }
        state.last_text = Some(text.clone());
        state.local_text = None;
        state.clear_remote();
        state.sequence = state.sequence.wrapping_add(1).max(1);
        let sequence = state.sequence;
        self.events.send_replace(DesktopClipboardEvent {
            sequence,
            kind: 1,
            text: Some(text),
            ..Default::default()
        });
    }
}

struct Session {
    client: VncClient,
    audio: SessionAudio,
    audio_confirmed: Mutex<bool>,
    frames: mpsc::Sender<FrameRequest>,
    inputs: mpsc::Sender<InputRequest>,
    network_stats: watch::Sender<DesktopNetworkStats>,
    quality_mode: watch::Sender<u8>,
    clipboard: Arc<VncClipboard>,
    probes: mpsc::Sender<oneshot::Sender<()>>,
    cancel: CancellationToken,
    finished: watch::Sender<bool>,
}

struct FrameReply {
    frame: DesktopFrame,
    #[cfg(any(target_os = "macos", target_os = "linux"))]
    source: Option<(
        crate::desktop_texture::Presenter,
        crate::desktop_texture::Source,
    )>,
    #[cfg(any(windows, target_os = "macos"))]
    is_bgra: bool,
    published: bool,
    need_space: Option<usize>,
}

struct FrameRequest {
    after: u32,
    reply: oneshot::Sender<FrameReply>,
    texture_session: Option<u32>,
    #[cfg(any(windows, target_os = "macos"))]
    native_bgra: bool,
    destination: Option<Box<dyn crate::desktop_frame::FrameDestination>>,
}

enum InputCommand {
    Single {
        kind: u8,
        code: u32,
        flags: u16,
        x: u16,
        y: u16,
        text: String,
    },
    Batch(Vec<VncInputEvent>),
}

struct InputRequest {
    command: InputCommand,
    reply: oneshot::Sender<Result<()>>,
}

#[derive(Default)]
struct HeldInputs {
    keys: HashSet<u32>,
    buttons: u8,
    x: u16,
    y: u16,
    typed_key: Option<u32>,
    wheel_active: bool,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct PixelOrder {
    r: usize,
    g: usize,
    b: usize,
    a: usize,
}

impl PixelOrder {
    const RGBA: Self = Self {
        r: 0,
        g: 1,
        b: 2,
        a: 3,
    };
    const BGRA: Self = Self {
        r: 2,
        g: 1,
        b: 0,
        a: 3,
    };
    const XRGB_BE: Self = Self {
        r: 1,
        g: 2,
        b: 3,
        a: 0,
    };

    fn from_format(pf: &PixelFormat) -> Result<Self> {
        if !pf.is_native_true_color_32() {
            bail!("VNC 像素格式不受支持");
        }
        let byte_index = |shift: u8| -> usize {
            let index = usize::from(shift / 8);
            if pf.big_endian_flag != 0 {
                3 - index
            } else {
                index
            }
        };
        let r = byte_index(pf.red_shift);
        let g = byte_index(pf.green_shift);
        let b = byte_index(pf.blue_shift);
        let a = 6 - (r + g + b);
        Ok(Self { r, g, b, a })
    }

    fn is_rgba(self) -> bool {
        self == Self::RGBA
    }
}

#[cfg(any(target_os = "macos", windows))]
const FRAMEBUFFER_LAYOUT: OpaquePixels = OpaquePixels::Bgra;
#[cfg(not(any(target_os = "macos", windows)))]
const FRAMEBUFFER_LAYOUT: OpaquePixels = OpaquePixels::Rgba;

#[cfg(any(target_os = "macos", windows))]
const FRAMEBUFFER_ORDER: PixelOrder = PixelOrder::BGRA;
#[cfg(not(any(target_os = "macos", windows)))]
const FRAMEBUFFER_ORDER: PixelOrder = PixelOrder::RGBA;

fn framebuffer_pixel(r: u8, g: u8, b: u8) -> [u8; 4] {
    if cfg!(any(target_os = "macos", windows)) {
        [b, g, r, 255]
    } else {
        [r, g, b, 255]
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum WirePixelFormat {
    TrueColor32(PixelOrder),
    Rgb565Le,
    TrueColor16 {
        big_endian: bool,
        r_max: u16,
        g_max: u16,
        b_max: u16,
        r_shift: u8,
        g_shift: u8,
        b_shift: u8,
    },
}

impl WirePixelFormat {
    fn from_format(pf: &PixelFormat) -> Result<Self> {
        if pf.is_native_true_color_32() {
            return Ok(Self::TrueColor32(PixelOrder::from_format(pf)?));
        }
        if pf.bits_per_pixel == 16 && pf.true_color_flag != 0 {
            if *pf == PixelFormat::rgb565() {
                return Ok(Self::Rgb565Le);
            }
            if pf.red_max == 0 || pf.green_max == 0 || pf.blue_max == 0 {
                bail!("VNC 像素格式不受支持");
            }
            return Ok(Self::TrueColor16 {
                big_endian: pf.big_endian_flag != 0,
                r_max: pf.red_max,
                g_max: pf.green_max,
                b_max: pf.blue_max,
                r_shift: pf.red_shift,
                g_shift: pf.green_shift,
                b_shift: pf.blue_shift,
            });
        }
        bail!("VNC 像素格式不受支持")
    }

    fn bytes_per_pixel(self) -> usize {
        match self {
            Self::TrueColor32(_) => 4,
            Self::Rgb565Le | Self::TrueColor16 { .. } => 2,
        }
    }
}

struct Framebuffer {
    width: u16,
    height: u16,
    first_row: u16,
    pixels: Arc<Vec<u8>>,
    pixel_format: WirePixelFormat,
    encoder: FrameEncoder,
    #[cfg(any(target_os = "macos", target_os = "linux"))]
    used_texture: bool,
}

impl Default for Framebuffer {
    fn default() -> Self {
        Self {
            width: 0,
            height: 0,
            first_row: 0,
            pixels: Arc::default(),
            pixel_format: WirePixelFormat::TrueColor32(PixelOrder::RGBA),
            encoder: FrameEncoder::new(0, 0),
            #[cfg(any(target_os = "macos", target_os = "linux"))]
            used_texture: false,
        }
    }
}

impl Framebuffer {
    fn resize(&mut self, width: u16, height: u16) -> Result<()> {
        let count = usize::from(width) * usize::from(height);
        if width == 0 || height == 0 || width > 8192 || height > 8192 || count > MAX_PIXELS {
            bail!("VNC 画面尺寸无效或过大");
        }
        if self.width == width && self.height == height {
            return Ok(());
        }
        self.width = width;
        self.height = height;
        self.first_row = 0;
        let mut pixels = vec![0; count * 4];
        for px in pixels.as_chunks_mut::<4>().0 {
            px[3] = 255;
        }
        self.pixels = Arc::new(pixels);
        self.encoder.resize(width, height);
        Ok(())
    }

    fn valid(&self, r: Rect) -> bool {
        r.width > 0
            && r.height > 0
            && u32::from(r.x) + u32::from(r.width) <= u32::from(self.width)
            && u32::from(r.y) + u32::from(r.height) <= u32::from(self.height)
    }

    // A vertical scroll may move the logical top of the desktop. A rectangle
    // is at most one screen tall, so its rows cross the seam at most once.
    fn row_offsets(&self, x: u16, y: u16) -> impl Fn(usize) -> usize {
        let width = usize::from(self.width);
        let height = usize::from(self.height);
        let start = usize::from(self.first_row + y);
        let start = if start < height {
            start
        } else {
            start - height
        };
        move |row| {
            let y = start + row;
            let physical = if y < height { y } else { y - height };
            physical * width + usize::from(x)
        }
    }

    fn blit(&mut self, r: Rect, pixels: &[u8]) -> Result<()> {
        let src_bpp = self.pixel_format.bytes_per_pixel();
        if !self.valid(r) || pixels.len() != usize::from(r.width) * usize::from(r.height) * src_bpp
        {
            bail!("VNC 画面数据无效");
        }
        let dst_stride = usize::from(r.width) * 4;
        let src_stride = usize::from(r.width) * src_bpp;
        let position = self.row_offsets(r.x, r.y);
        // A callback that outlives the short write deferral keeps its old pixels.
        let fb_pixels = Arc::make_mut(&mut self.pixels);
        match self.pixel_format {
            WirePixelFormat::TrueColor32(order) => {
                for (row, source) in pixels.chunks_exact(src_stride).enumerate() {
                    let offset = position(row) * 4;
                    let target = &mut fb_pixels[offset..offset + dst_stride];
                    let pairs = target
                        .as_chunks_mut::<4>()
                        .0
                        .iter_mut()
                        .zip(source.as_chunks::<4>().0);
                    // Write each opaque pixel once. The byte conversions are
                    // alignment-independent and let LLVM vectorize whole rows.
                    const ALPHA: u32 = 0xff00_0000;
                    match order {
                        o if o == FRAMEBUFFER_ORDER => {
                            for (dst, src) in pairs {
                                *dst = (u32::from_le_bytes(*src) | ALPHA).to_le_bytes();
                            }
                        }
                        PixelOrder::RGBA | PixelOrder::BGRA => {
                            for (dst, src) in pairs {
                                *dst = (u32::from_be_bytes(*src).rotate_right(8) | ALPHA)
                                    .to_le_bytes();
                            }
                        }
                        PixelOrder::XRGB_BE => {
                            for (dst, src) in pairs {
                                let rgb = if FRAMEBUFFER_ORDER == PixelOrder::BGRA {
                                    u32::from_be_bytes(*src)
                                } else {
                                    u32::from_le_bytes(*src).rotate_right(8)
                                };
                                *dst = (rgb | ALPHA).to_le_bytes();
                            }
                        }
                        _ => {
                            for (dst, src) in pairs {
                                *dst = framebuffer_pixel(src[order.r], src[order.g], src[order.b]);
                            }
                        }
                    }
                }
            }
            WirePixelFormat::Rgb565Le => {
                for row in 0..usize::from(r.height) {
                    let offset = position(row) * 4;
                    let dst_row = fb_pixels[offset..offset + dst_stride]
                        .as_chunks_mut::<4>()
                        .0;
                    let src_row = pixels[row * src_stride..(row + 1) * src_stride]
                        .as_chunks::<2>()
                        .0;
                    for (dst, src) in dst_row.iter_mut().zip(src_row) {
                        let v = u16::from_le_bytes(*src);
                        let r5 = ((v >> 11) & 0x1f) as u8;
                        let g6 = ((v >> 5) & 0x3f) as u8;
                        let b5 = (v & 0x1f) as u8;
                        *dst = framebuffer_pixel(
                            (r5 << 3) | (r5 >> 2),
                            (g6 << 2) | (g6 >> 4),
                            (b5 << 3) | (b5 >> 2),
                        );
                    }
                }
            }
            WirePixelFormat::TrueColor16 {
                big_endian,
                r_max,
                g_max,
                b_max,
                r_shift,
                g_shift,
                b_shift,
            } => {
                let (rm, gm, bm) = (u32::from(r_max), u32::from(g_max), u32::from(b_max));
                for row in 0..usize::from(r.height) {
                    let offset = position(row) * 4;
                    let dst_row = fb_pixels[offset..offset + dst_stride]
                        .as_chunks_mut::<4>()
                        .0;
                    let src_row = pixels[row * src_stride..(row + 1) * src_stride]
                        .as_chunks::<2>()
                        .0;
                    for (dst, src) in dst_row.iter_mut().zip(src_row) {
                        let v = if big_endian {
                            u16::from_be_bytes(*src)
                        } else {
                            u16::from_le_bytes(*src)
                        };
                        let r = ((u32::from(v) >> r_shift) & rm) * 255 + rm / 2;
                        let g = ((u32::from(v) >> g_shift) & gm) * 255 + gm / 2;
                        let b = ((u32::from(v) >> b_shift) & bm) * 255 + bm / 2;
                        *dst = framebuffer_pixel((r / rm) as u8, (g / gm) as u8, (b / bm) as u8);
                    }
                }
            }
        }
        self.encoder.damage_region(r.x, r.y, r.width, r.height);
        Ok(())
    }

    fn fill(&mut self, r: Rect, color: [u8; 4]) -> Result<()> {
        let WirePixelFormat::TrueColor32(order) = self.pixel_format else {
            bail!("VNC 画面数据无效");
        };
        if !self.valid(r) {
            bail!("VNC 画面数据无效");
        }
        let pixel = framebuffer_pixel(color[order.r], color[order.g], color[order.b]);
        let width = usize::from(r.width);
        let position = self.row_offsets(r.x, r.y);
        let pixels = Arc::make_mut(&mut self.pixels).as_chunks_mut::<4>().0;
        for row in 0..usize::from(r.height) {
            let offset = position(row);
            pixels[offset..offset + width].fill(pixel);
        }
        self.encoder.damage_region(r.x, r.y, r.width, r.height);
        Ok(())
    }

    fn copy(&mut self, dst: Rect, src: Rect) -> Result<()> {
        if !self.valid(src)
            || !self.valid(dst)
            || dst.width != src.width
            || dst.height != src.height
        {
            bail!("VNC 画面数据无效");
        }
        #[cfg(any(target_os = "macos", target_os = "linux"))]
        let scroll = self.used_texture
            && src.width == self.width
            && src.y != dst.y
            && src.height > self.height / 2;
        #[cfg(not(any(target_os = "macos", target_os = "linux")))]
        let scroll = false;
        // For a large vertical scroll, leave the copied rows in place. Move
        // the complementary run (footer then header) by the opposite delta.
        // Its length plus the shift fits in one screen, even across the seam.
        let (sy, dy, rows, reverse) = if scroll {
            (
                dst.y + dst.height,
                src.y + src.height,
                self.height - src.height,
                src.y > dst.y,
            )
        } else {
            (src.y, dst.y, src.height, dst.y > src.y)
        };
        let source = self.row_offsets(src.x, sy);
        let target = self.row_offsets(dst.x, dy);
        let bytes = usize::from(src.width) * 4;
        let (rows, bytes) = if !scroll && self.first_row == 0 && reverse && src.width == self.width
        {
            (1, bytes * usize::from(rows))
        } else {
            (rows, bytes)
        };
        let pixels = Arc::make_mut(&mut self.pixels);
        for at in 0..rows {
            let row = usize::from(if reverse { rows - at - 1 } else { at });
            let from = source(row) * 4;
            pixels.copy_within(from..from + bytes, target(row) * 4);
        }
        if scroll {
            self.first_row = (self.first_row + self.height + src.y - dst.y) % self.height;
        }
        self.encoder
            .damage_region(dst.x, dst.y, dst.width, dst.height);
        Ok(())
    }

    fn apply(&mut self, event: VncEvent) -> Result<()> {
        match event {
            VncEvent::SetResolution(s) => self.resize(s.width, s.height)?,
            VncEvent::SetPixelFormat(pf) => self.pixel_format = WirePixelFormat::from_format(&pf)?,
            VncEvent::DesktopUpdate(update) => {
                if let Some(layout) = update.layout {
                    self.resize(layout.width, layout.height)?;
                }
            }
            VncEvent::RawImage(r, pixels) => self.blit(r, &pixels)?,
            VncEvent::Fill(r, color) => self.fill(r, color)?,
            VncEvent::Copy(dst, src) => self.copy(dst, src)?,
            VncEvent::SetCursor(r, mut rgba) => {
                if rgba.len() != usize::from(r.width) * usize::from(r.height) * 4 {
                    bail!("VNC 光标无效");
                }
                if let WirePixelFormat::TrueColor32(order) = self.pixel_format {
                    if !order.is_rgba() {
                        for px in rgba.as_chunks_mut::<4>().0 {
                            let converted = [px[order.r], px[order.g], px[order.b], px[order.a]];
                            px.copy_from_slice(&converted);
                        }
                    }
                }
                self.encoder.cursor(DesktopCursor {
                    kind: if r.width == 0 || r.height == 0 { 1 } else { 2 },
                    width: r.width,
                    height: r.height,
                    hotspot_x: r.x,
                    hotspot_y: r.y,
                    rgba,
                });
            }
            VncEvent::Error(_) => bail!("VNC 连接已断开，请重新连接"),
            _ => {}
        }
        Ok(())
    }

    fn ready(&self, after: u32) -> bool {
        self.width > 0 && self.encoder.ready(after)
    }

    fn frame_into(
        &mut self,
        after: u32,
        destination: Option<&mut Box<dyn crate::desktop_frame::FrameDestination>>,
    ) -> Option<Result<(DesktopFrame, bool), usize>> {
        self.ready(after).then(|| {
            if self.first_row != 0 {
                let start = usize::from(self.first_row) * usize::from(self.width) * 4;
                Arc::make_mut(&mut self.pixels).rotate_left(start);
                self.first_row = 0;
            }
            self.encoder.snapshot_opaque_into(
                self.width,
                self.height,
                &self.pixels,
                after,
                FRAMEBUFFER_LAYOUT,
                destination,
            )
        })
    }

    #[cfg(test)]
    fn frame(&mut self, after: u32) -> Option<DesktopFrame> {
        self.frame_into(after, None)
            .map(|res| res.expect("owned allocation").0)
    }

    #[cfg(any(windows, target_os = "macos"))]
    fn frame_native_into(
        &mut self,
        after: u32,
        destination: Option<&mut Box<dyn crate::desktop_frame::FrameDestination>>,
    ) -> Option<Result<(DesktopFrame, bool, bool), usize>> {
        self.ready(after).then(|| {
            if self.first_row != 0 {
                let start = usize::from(self.first_row) * usize::from(self.width) * 4;
                Arc::make_mut(&mut self.pixels).rotate_left(start);
                self.first_row = 0;
            }
            self.encoder
                .snapshot_native_opaque_into(
                    self.width,
                    self.height,
                    &self.pixels,
                    after,
                    FRAMEBUFFER_LAYOUT,
                    destination,
                )
                .map(|(frame, layout, published)| (frame, layout == OpaquePixels::Bgra, published))
        })
    }

    fn frame_for_request(
        &mut self,
        request: &mut FrameRequest,
        trace: bool,
        lease: &mut ImageLease,
    ) -> FrameReply {
        let after = request.after;
        #[cfg(any(target_os = "macos", target_os = "linux"))]
        let after = {
            use crate::desktop_texture::{Presenter, Source};
            if let Some(presenter) = request.texture_session.and_then(Presenter::for_session) {
                let start = trace.then(Instant::now);
                let after = if self.used_texture { after } else { 0 };
                let frame = self.encoder.snapshot_source(self.width, self.height, after);
                trace_snapshot(start);
                self.used_texture = true;
                let source = Source::Vnc {
                    pixels: Arc::clone(&self.pixels),
                    layout: FRAMEBUFFER_LAYOUT,
                    first_row: self.first_row,
                    _release: lease.begin(),
                };
                return FrameReply {
                    frame,
                    source: Some((presenter, source)),
                    #[cfg(target_os = "macos")]
                    is_bgra: false,
                    published: false,
                    need_space: None,
                };
            }
            // Switching back to Flutter always requires a complete CPU base.
            if std::mem::take(&mut self.used_texture) {
                0
            } else {
                after
            }
        };
        #[cfg(not(any(target_os = "macos", target_os = "linux")))]
        let _ = (request.texture_session, lease);
        let start = trace.then(Instant::now);
        let mut destination = request.destination.as_ref().map(|_| ());
        let _ = &mut destination;
        let empty_frame = |after, width, height| DesktopFrame {
            sequence: after,
            width,
            height,
            bitmap_width: 0,
            bitmap_height: 0,
            rgba: Vec::new(),
            tiles: Vec::new(),
            cursor: None,
            texture_id: None,
        };
        let mut dest = request.destination.take();
        #[cfg(any(windows, target_os = "macos"))]
        let reply = {
            if request.native_bgra {
                let res = match self.frame_native_into(after, dest.as_mut()) {
                    Some(v) => v,
                    None => unreachable!("ready VNC framebuffer"),
                };
                match res {
                    Ok((frame, is_bgra, published)) => FrameReply {
                        frame,
                        #[cfg(target_os = "macos")]
                        source: None,
                        is_bgra,
                        published,
                        need_space: None,
                    },
                    Err(required) => FrameReply {
                        frame: empty_frame(after, self.width, self.height),
                        #[cfg(target_os = "macos")]
                        source: None,
                        is_bgra: false,
                        published: false,
                        need_space: Some(required),
                    },
                }
            } else {
                match self
                    .frame_into(after, dest.as_mut())
                    .expect("ready VNC framebuffer")
                {
                    Ok((frame, published)) => FrameReply {
                        frame,
                        #[cfg(target_os = "macos")]
                        source: None,
                        is_bgra: false,
                        published,
                        need_space: None,
                    },
                    Err(required) => FrameReply {
                        frame: empty_frame(after, self.width, self.height),
                        #[cfg(target_os = "macos")]
                        source: None,
                        is_bgra: false,
                        published: false,
                        need_space: Some(required),
                    },
                }
            }
        };
        #[cfg(not(any(windows, target_os = "macos")))]
        let reply = match self
            .frame_into(after, dest.as_mut())
            .expect("ready VNC framebuffer")
        {
            Ok((frame, published)) => FrameReply {
                frame,
                #[cfg(target_os = "linux")]
                source: None,
                published,
                need_space: None,
            },
            Err(required) => FrameReply {
                frame: empty_frame(after, self.width, self.height),
                #[cfg(target_os = "linux")]
                source: None,
                published: false,
                need_space: Some(required),
            },
        };
        trace_snapshot(start);
        reply
    }
}

fn trace_snapshot(start: Option<Instant>) {
    if let Some(start) = start {
        crate::desktop_diagnostics::protocol_timing("VNC", "vnc_snapshot_ms", start.elapsed());
    }
}

pub(crate) async fn connect(
    host: String,
    port: u16,
    username: String,
    password: String,
    audio_playback: bool,
    ssh_gateway: Option<u32>,
    page_gateway: Option<crate::api::page::PageGateway>,
) -> Result<u32> {
    let deadline = tokio::time::Instant::now() + TIMEOUT;
    connect_inner(username, password, audio_playback, deadline, async move {
        if let Some(gateway) = page_gateway {
            Ok(Transport::Page(Box::new(
                crate::page::connect(gateway, &host, port, deadline).await?,
            )))
        } else if let Some(id) = ssh_gateway {
            Ok(Transport::Ssh(
                crate::api::ssh::desktop_tunnel(id, host, port).await?,
            ))
        } else {
            let stream = TcpStream::connect((host.as_str(), port))
                .await
                .context("VNC TCP 连接失败")?;
            stream.set_nodelay(true)?;
            Ok(Transport::Direct {
                stream,
                probe: std::sync::Arc::new(crate::desktop_network::TcpInfoSampler::default()),
            })
        }
    })
    .await
}

pub(crate) async fn connect_transport(
    username: String,
    password: String,
    audio_playback: bool,
    stream: Transport,
) -> Result<u32> {
    let deadline = tokio::time::Instant::now() + TIMEOUT;
    connect_inner(username, password, audio_playback, deadline, async move {
        Ok(stream)
    })
    .await
}

struct TelemetryContext {
    transport_kind: u8,
    tcp_probe: Option<Arc<TcpInfoSampler>>,
    rx_bytes: Arc<AtomicU64>,
    handshake_rtt: Option<Duration>,
}

async fn connect_inner(
    username: String,
    password: String,
    audio_playback: bool,
    deadline: tokio::time::Instant,
    open_stream: impl std::future::Future<Output = Result<Transport>>,
) -> Result<u32> {
    let used_ard_username = !username.trim().is_empty();
    let audio = SessionAudio::default();
    audio.set_enabled(audio_playback);
    let sink = audio.clone();
    let rx_bytes = Arc::new(AtomicU64::new(0));
    let metered_rx = Arc::clone(&rx_bytes);
    let (client, transport_kind, tcp_probe, handshake_rtt) =
        tokio::time::timeout_at(deadline, async move {
            let connect_started = Instant::now();
            let stream = open_stream.await?;
            let (transport_kind, tcp_probe) = match &stream {
                Transport::Direct { probe, .. } => (TRANSPORT_TCP, Some(Arc::clone(probe))),
                Transport::Ssh(_) | Transport::Page(_) | Transport::Pipe(_) => {
                    (TRANSPORT_TUNNEL, None)
                }
            };
            let handshake_started = Instant::now();
            let metered = MeteredTransport {
                inner: stream,
                rx_bytes: metered_rx,
            };
            let initial = WireQuality::new(
                PixelFormat::rgba(),
                false,
                QualityTier::High,
                QUALITY_MODE_AUTO,
                false,
            );
            let apple_initial = WireQuality::new(
                PixelFormat::rgba(),
                true,
                QualityTier::High,
                QUALITY_MODE_AUTO,
                false,
            );
            let state = VncConnector::new(metered)
                .set_username(username)
                .set_auth_method(async move { Ok(password) })
                .set_pixel_format(PixelFormat::rgba())
                .prefer_server_true_color_32(true)
                .emit_frame_complete(true)
                .emit_pixel_payload_start(128 * 128)
                .emit_fills(true)
                .measure_frame_bytes(crate::desktop_diagnostics::frame_metrics_enabled())
                .set_audio_handler(move |event| match event {
                    ::vnc::AudioEvent::Pcm(data) => sink.stereo_pcm(::vnc::QEMU_AUDIO_RATE, data),
                    ::vnc::AudioEvent::End => sink.end(),
                    ::vnc::AudioEvent::Bell => sink.bell(),
                })
                .output_channel_capacity(8)
                .allow_shared(true)
                .set_encodings(initial.encodings())
                .set_apple_encodings(apple_initial.encodings())
                .set_encoding_hints(initial.hints)
                .build()
                .map_err(|e| connect_error(e, used_ard_username))?;
            let client = state
                .try_start()
                .await
                .map_err(|e| connect_error(e, used_ard_username))?
                .finish()
                .map_err(|e| connect_error(e, used_ard_username))?;
            let handshake_rtt = Some(if transport_kind == TRANSPORT_TCP {
                handshake_started.saturating_duration_since(connect_started)
            } else {
                handshake_started.elapsed()
            });
            Ok::<_, anyhow::Error>((client, transport_kind, tcp_probe, handshake_rtt))
        })
        .await
        .context("VNC 连接超时")??;
    let initial_stats = DesktopNetworkTracker::new(transport_kind, handshake_rtt).snapshot();
    let (frames, frame_rx) = mpsc::channel(4);
    let (inputs, input_rx) = mpsc::channel(64);
    let (network_stats, _) = watch::channel(initial_stats);
    let (quality_mode, _) = watch::channel(QUALITY_MODE_AUTO);
    let (probes, probe_rx) = mpsc::channel(4);
    let (finished, _) = watch::channel(false);
    let session = Arc::new(Session {
        client: client.clone(),
        audio,
        audio_confirmed: Mutex::new(false),
        frames,
        inputs,
        network_stats,
        quality_mode,
        clipboard: Arc::new(VncClipboard::new()),
        probes,
        cancel: CancellationToken::new(),
        finished,
    });
    let telemetry = TelemetryContext {
        transport_kind,
        tcp_probe,
        rx_bytes,
        handshake_rtt,
    };
    let id = crate::desktop_frame::reserve_desktop_session_id();
    let visibility = crate::desktop_frame_stream::watch_producer_visibility(id);
    SESSIONS.lock().await.insert(id, Arc::clone(&session));
    tokio::spawn(run(
        session, client, telemetry, visibility, frame_rx, input_rx, probe_rx,
    ));
    Ok(id)
}

fn connect_error(error: VncError, used_ard_username: bool) -> anyhow::Error {
    match error {
        VncError::UsernameRequired => anyhow!("VNC_ARD_USERNAME_REQUIRED"),
        VncError::WrongPassword | VncError::NoPassword => {
            if used_ard_username {
                anyhow!("VNC_ARD_AUTH_FAILED")
            } else {
                anyhow!("VNC_AUTH_FAILED")
            }
        }
        VncError::CredentialTooLong => {
            anyhow!("macOS 远程桌面用户名或密码长度不能超过 63 字节")
        }
        VncError::InvalidSecurityTyep(_) | VncError::UnsupportedSecurityType => {
            anyhow!("VNC 服务器认证方式不受支持，请启用标准 VNC 密码或 macOS 屏幕共享")
        }
        // Do not expose arbitrary untrusted server error strings directly in UI.
        VncError::General(_) => anyhow!("VNC 认证或协议协商失败，请检查账号密码及服务器认证方式"),
        _ => anyhow!("VNC 连接失败，请检查地址、端口及服务器设置"),
    }
}

fn quality_tier_from_u8(value: u8) -> QualityTier {
    match value {
        1 => QualityTier::Balanced,
        2 => QualityTier::Low,
        _ => QualityTier::High,
    }
}

fn vnc_frame_interval(tier: QualityTier) -> Duration {
    match tier {
        QualityTier::High => FRAME_INTERVAL,
        QualityTier::Balanced => Duration::from_millis(33),
        QualityTier::Low => Duration::from_millis(50),
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum PushUpdates {
    Unknown,
    Ready,
    Active,
    Stopping(Instant),
    UnconfirmedStop,
    PullOnly,
}

impl PushUpdates {
    fn draining(self) -> bool {
        matches!(self, Self::Active | Self::Stopping(_))
    }

    fn can_switch_format(self) -> bool {
        !self.draining() && self != Self::UnconfirmedStop
    }

    fn stopped(&mut self) {
        *self = match *self {
            Self::Unknown | Self::Stopping(_) => Self::Ready,
            // A peer that stops without a request, or misses the acknowledgement
            // deadline, can still be used safely in pull mode.
            Self::UnconfirmedStop | Self::Active => Self::PullOnly,
            other => other,
        };
    }
}

#[derive(Default)]
struct UpdateActivity {
    total: u32,
    slow: u32,
    last_push: Option<Instant>,
}

impl UpdateActivity {
    fn record(&mut self, now: Instant, request: Option<Instant>, push: PushUpdates) {
        let wait = if push == PushUpdates::Active {
            self.last_push
                .replace(now)
                .map(|previous| now - previous)
                .filter(|wait| *wait <= Duration::from_secs(2))
        } else {
            request.map(|sent| now - sent)
        };
        if let Some(wait) = wait {
            self.total += 1;
            self.slow += u32::from(wait >= SLOW_UPDATE);
        }
    }

    fn roll(&mut self) -> bool {
        let (total, slow) = (
            std::mem::take(&mut self.total),
            std::mem::take(&mut self.slow),
        );
        slow != 0 && slow * 2 >= total
    }
}

#[derive(Clone, Copy)]
enum Pull {
    Idle,
    Full(Instant),
    Incremental(Instant),
    // The server is already sending a single pixel rectangle. Only the
    // next request can still be waiting for a response to begin.
    Receiving {
        sent: Instant,
        next: Option<Instant>,
    },
}

impl Pull {
    fn sent_at(self) -> Option<Instant> {
        match self {
            Self::Idle => None,
            Self::Full(sent) | Self::Incremental(sent) | Self::Receiving { sent, .. } => Some(sent),
        }
    }

    fn complete(&mut self) -> Option<Instant> {
        let sent = self.sent_at();
        *self = match *self {
            Self::Receiving {
                next: Some(next), ..
            } => Self::Incremental(next),
            _ => Self::Idle,
        };
        sent
    }
}

struct RefreshPipeline {
    pull: Pull,
    next_refresh_at: Instant,
    input_refresh_at: Option<Instant>,
    input_until: Option<Instant>,
    need_full_refresh: bool,
    has_base: bool,
    update_dirty: bool,
    dirty_since: Option<Instant>,
    unconsumed: u8,
    trace: bool,
    blit_elapsed: Duration,
    push: PushUpdates,
    activity: UpdateActivity,
    observed_jpeg: bool,
}

impl RefreshPipeline {
    fn new(now: Instant) -> Self {
        Self {
            // The library queues the first full request during connect.
            pull: Pull::Full(now),
            next_refresh_at: now,
            input_refresh_at: None,
            input_until: None,
            need_full_refresh: false,
            has_base: false,
            update_dirty: false,
            dirty_since: None,
            unconsumed: 0,
            trace: crate::desktop_diagnostics::frame_metrics_enabled(),
            blit_elapsed: Duration::ZERO,
            push: PushUpdates::Unknown,
            activity: UpdateActivity::default(),
            observed_jpeg: false,
        }
    }

    fn mark_dirty(&mut self) {
        self.update_dirty = true;
        self.dirty_since.get_or_insert_with(Instant::now);
    }

    fn completed(&mut self, stats: ::vnc::FrameStats) {
        let sent_at = self.pull.complete();
        self.observed_jpeg |= stats.tight_jpeg_rects != 0;
        self.input_refresh_at = None;
        if self.has_base && stats.pixel_rects != 0 && self.push != PushUpdates::UnconfirmedStop {
            self.activity.record(Instant::now(), sent_at, self.push);
            // Use the planned cadence, allowing at most 4 ms of timer slip.
            // Keep this absolute so repeated input cannot advance it twice.
            if matches!(self.pull, Pull::Idle) {
                self.input_refresh_at = sent_at.map(|sent| {
                    (self.next_refresh_at - FRAME_INTERVAL / 2).max(sent + FRAME_INTERVAL / 4)
                });
            }
        }
        self.has_base = true;
        if std::mem::take(&mut self.update_dirty) {
            self.unconsumed = (self.unconsumed + 1).min(MAX_UNCONSUMED_UPDATES);
        }
        if self.trace {
            crate::desktop_diagnostics::vnc_update(
                sent_at.map(|sent| sent.elapsed()),
                std::mem::take(&mut self.blit_elapsed),
                stats,
            );
        }
    }

    fn delivered(&mut self) {
        self.unconsumed = 0;
        self.has_base = true;
        self.update_dirty = false;
        self.dirty_since = None;
    }

    fn observe_viewer(&mut self, receiver: &mut watch::Receiver<Option<bool>>) -> Option<bool> {
        // Input or a frame may win select! at the same time the tab hides.
        // Clear activity where the watch value is actually marked as seen.
        let viewer = *receiver.borrow_and_update();
        if viewer == Some(false) {
            self.activity = UpdateActivity::default();
            self.input_until = None;
            self.input_refresh_at = None;
        }
        viewer
    }

    fn refresh_deadline(&self, visible: bool, format_change_pending: bool) -> Option<Instant> {
        // An incremental response can be held while the remote is idle. Do
        // not retry by queuing ambiguous requests across a SetPixelFormat.
        (visible
            && matches!(self.pull, Pull::Idle)
            && !self.push.draining()
            && !format_change_pending
            && self.unconsumed < MAX_UNCONSUMED_UPDATES)
            .then_some(self.next_refresh_at)
    }

    fn payload_deadline(&self, tier: QualityTier) -> Option<Instant> {
        // Reserve both slots for this response and the one we request.
        (matches!(self.pull, Pull::Receiving { next: None, .. })
            && matches!(self.push, PushUpdates::Unknown | PushUpdates::PullOnly)
            && tier == QualityTier::High
            && self.has_base
            && !self.need_full_refresh
            && self.unconsumed == 0)
            .then_some(self.next_refresh_at)
    }

    fn request(&mut self, now: Instant) -> X11Event {
        if let Pull::Receiving { next, .. } = &mut self.pull {
            *next = Some(now);
        } else if std::mem::take(&mut self.need_full_refresh) {
            self.pull = Pull::Full(now);
            return X11Event::FullRefresh;
        } else {
            self.pull = Pull::Incremental(now);
        }
        X11Event::Refresh
    }

    fn pace_pull(&mut self, now: Instant, tier: QualityTier, interactive: bool) -> Instant {
        let interval = vnc_frame_interval(tier);
        if tier != QualityTier::High || self.unconsumed > 1 {
            return now + interval;
        }
        // The viewer requested another frame after consuming the last one.
        // An input can arrive while the previous reply is still in flight.
        if self.unconsumed == 0 && self.input_until.is_some_and(|until| now <= until) {
            if let Some(at) = self.input_refresh_at {
                self.next_refresh_at = self.next_refresh_at.min(at);
            }
        }
        if !interactive || self.unconsumed == 0 {
            // A timer often wakes a few milliseconds late. Keep the original
            // cadence without catching up after a long decode or viewer stall.
            let late = now.saturating_duration_since(self.next_refresh_at);
            return if late <= interval / 4 {
                now - late + interval
            } else {
                now + interval
            };
        }
        // The viewer is ready for a complete, small update. Halve the
        // high-quality pull interval once, before delivery clears the damage.
        if self.next_refresh_at > now {
            self.next_refresh_at -= FRAME_INTERVAL / 2;
        }
        // A peer can hold an incremental request indefinitely. Reclaim at
        // most two missed intervals and never accrue credit on empty replies.
        let carry = now
            .saturating_duration_since(self.next_refresh_at)
            .min(interval * 2);
        now - carry + interval
    }
}

async fn run(
    session: Arc<Session>,
    client: VncClient,
    telemetry: TelemetryContext,
    mut visibility: ProducerVisibility,
    mut frames: mpsc::Receiver<FrameRequest>,
    mut inputs: mpsc::Receiver<InputRequest>,
    mut probes: mpsc::Receiver<oneshot::Sender<()>>,
) {
    let mut image = Framebuffer::default();
    let mut lease = ImageLease::default();
    let mut held = HeldInputs::default();
    let mut pending: Option<FrameRequest> = None;
    let mut refresh = RefreshPipeline::new(Instant::now());

    let native_pf = client.pixel_format();
    let apple = client.is_apple_server();
    let mut mode = QUALITY_MODE_AUTO;
    let mut tier = QualityTier::High;
    let mut active_quality = WireQuality::new(native_pf, apple, tier, mode, false);

    let mut tracker = DesktopNetworkTracker::new(telemetry.transport_kind, telemetry.handshake_rtt);
    let mut published_first_frame = false;
    let mut quality_rx = session.quality_mode.subscribe();
    let mut telemetry_tick = tokio::time::interval_at(
        Instant::now() + Duration::from_secs(1),
        Duration::from_secs(1),
    );
    telemetry_tick.set_missed_tick_behavior(MissedTickBehavior::Skip);

    let result: Result<()> = async {
        loop {
            if session.cancel.is_cancelled() {
                return Ok(());
            }
            if pending.as_ref().is_some_and(|request| request.reply.is_closed()) {
                pending = None;
            }
            let frame_ready = pending
                .as_ref()
                .is_some_and(|request| image.ready(request.after));
            let viewer = refresh.observe_viewer(&mut visibility.receiver);
            let visible = viewer.unwrap_or(pending.is_some() && !frame_ready);
            // Keep input, cancellation and refresh timers live during upload.
            // Only image writes, format changes and another snapshot must wait.
            let leased = lease.active();
            let can_deliver = !leased && frame_ready && viewer != Some(false);
            let now = Instant::now();
            if matches!(refresh.push, PushUpdates::Stopping(deadline) if deadline <= now) {
                // Try pull requests again if a faulty peer omits the stop
                // acknowledgement, but keep the current pixel format until
                // the incoming stream has a known boundary.
                refresh.push = PushUpdates::UnconfirmedStop;
                refresh.next_refresh_at = now;
            }
            let desired = WireQuality::new(native_pf, apple, tier, mode, refresh.observed_jpeg);
            let change_format = desired.format != active_quality.format;
            if refresh.push == PushUpdates::Active
                && (viewer != Some(true)
                    || (refresh.unconsumed >= MAX_UNCONSUMED_UPDATES && !can_deliver)
                    || change_format
                    || refresh.need_full_refresh)
            {
                update_control(&session, client.set_continuous_updates(false)).await?;
                refresh.push = PushUpdates::Stopping(Instant::now() + INPUT_TIMEOUT);
                refresh.activity.last_push = None;
            }
            if !leased && change_format && matches!(refresh.pull, Pull::Idle) && refresh.push.can_switch_format() {
                // EndOfContinuousUpdates is ordered after the last pushed
                // update. For pull mode also drain any queued events first.
                if let Some(event) = client.poll_event().await? {
                    accept_event(&mut image, &session, &mut refresh, event).await?;
                    continue;
                }
                update_control(&session, client.set_pixel_format(desired.format)).await?;
                active_quality.format = desired.format;
                refresh.need_full_refresh = true;
                refresh.next_refresh_at = now;
            }
            if desired.encoding_preferences_changed(active_quality)
                && (active_quality.format == desired.format || refresh.push == PushUpdates::UnconfirmedStop)
            {
                update_control(&session, client.set_encodings(desired.encodings(), desired.hints)).await?;
                let format = active_quality.format;
                active_quality = desired;
                active_quality.format = format;
            }
            let format_pending = active_quality.format != desired.format
                && refresh.push != PushUpdates::UnconfirmedStop;
            let mut fetch = refresh.refresh_deadline(visible, format_pending);
            let mut next_refresh = now + vnc_frame_interval(tier);
            if fetch.is_some() && viewer == Some(true) && pending.is_some()
                && !refresh.need_full_refresh && refresh.push != PushUpdates::Ready
            {
                next_refresh = refresh.pace_pull(now, tier, can_deliver && image.encoder.small_update());
                fetch = Some(refresh.next_refresh_at);
            } else if viewer == Some(true) && pending.is_some() && !frame_ready && !format_pending
                && matches!(refresh.pull, Pull::Receiving { .. })
            {
                fetch = refresh.payload_deadline(tier);
            }
            // Start the next request before preparing the frame for the viewer.
            // The transport can receive that response while native upload runs.
            if fetch.is_some_and(|deadline| deadline <= now) {
                if refresh.push == PushUpdates::Ready && viewer == Some(true)
                    && refresh.has_base && !refresh.need_full_refresh
                {
                    update_control(&session, client.set_continuous_updates(true)).await?;
                    refresh.push = PushUpdates::Active;
                } else {
                    let event = refresh.request(now);
                    tokio::select! {
                        _ = session.cancel.cancelled() => return Ok(()),
                        result = send(&client, event) => result?,
                    }
                }
                refresh.next_refresh_at = next_refresh;
            }
            let partial = if can_deliver {
                refresh.dirty_since.map(|since| since + PARTIAL_FLUSH)
            } else {
                None
            };
            if can_deliver
                && ((matches!(refresh.pull, Pull::Idle) && !refresh.push.draining())
                    || (refresh.has_base && !refresh.update_dirty)
                    || partial.is_some_and(|deadline| deadline <= now))
            {
                let mut request = pending.take().expect("ready VNC frame request");
                if !request.reply.is_closed() {
                    let frame = image.frame_for_request(&mut request, refresh.trace, &mut lease);
                    refresh.delivered();
                    if request.reply.send(frame).is_ok() {
                        tracker.record_frame_delivered();
                        if !published_first_frame {
                            published_first_frame = true;
                            let rx = telemetry.rx_bytes.swap(0, Ordering::Relaxed);
                            tracker.record_rx_bytes(rx as usize);
                            session.network_stats.send_replace(tracker.snapshot());
                        }
                    }
                }
                continue;
            }
            let stop_deadline = match refresh.push {
                PushUpdates::Stopping(at) => Some(at),
                _ => None,
            };
            let deadline = fetch.filter(|at| *at > now).into_iter().chain(partial).chain(stop_deadline).min();
            let next_probe = probes.recv();
            tokio::select! {
                _ = session.cancel.cancelled() => return Ok(()),
                _ = lease.released(), if leased => {},
                _ = visibility.receiver.changed() => {},
                probe = next_probe => {
                    if let Some(reply) = probe {
                        let _ = reply.send(());
                    }
                }
                changed = quality_rx.changed() => {
                    if changed.is_ok() {
                        mode = *quality_rx.borrow_and_update();
                        let outcome = tracker.set_quality_mode(mode);
                        tier = quality_tier_from_u8(outcome.stats.quality_tier);
                        session.network_stats.send_replace(outcome.stats);
                    }
                }
                _ = telemetry_tick.tick() => {
                    let rx = telemetry.rx_bytes.swap(0, Ordering::Relaxed);
                    tracker.record_rx_bytes(rx as usize);
                    if let Some(probe) = &telemetry.tcp_probe {
                        if let Some(sample) = probe.latest() {
                            tracker.observe_tcp_sample(sample);
                        }
                    }
                    let frame_backlog = if let Some(sent) = refresh.pull.sent_at()
                        .filter(|_| viewer != Some(false) && pending.is_some())
                    {
                        let elapsed = sent.elapsed();
                        if elapsed >= Duration::from_millis(250) {
                            4
                        } else if elapsed >= Duration::from_millis(120) {
                            2
                        } else {
                            0
                        }
                    } else {
                        0
                    };
                    let slow_active = refresh.activity.roll() && viewer != Some(false);
                    let outcome = tracker.tick_vnc(Instant::now(), frame_backlog, slow_active);
                    tier = quality_tier_from_u8(outcome.stats.quality_tier);
                    session.network_stats.send_replace(outcome.stats);
                }
                event = client.recv_event(), if !leased => {
                    let mut next = Some(event?);
                    for _ in 0..256 {
                        let Some(mut current) = next.take() else { break };
                        if matches!(current, VncEvent::Fill(..)) {
                            // Tight splits wide areas. Only look ahead for a solid
                            // color, never wait for a second tile or hold two bitmaps.
                            next = client.poll_event().await?;
                            if next.as_ref().is_some_and(|e| join_fills(&mut current, e)) {
                                next = Some(current);
                                continue;
                            }
                            accept_event(&mut image, &session, &mut refresh, current).await?;
                        } else if !accept_event(&mut image, &session, &mut refresh, current).await? {
                            next = client.poll_event().await?;
                        }
                    }
                    if let Some(last) = next {
                        accept_event(&mut image, &session, &mut refresh, last).await?;
                    }
                }
                request = frames.recv() => pending = request,
                request = inputs.recv() => {
                    if let Some(InputRequest { command, mut reply }) = request {
                        let result = tokio::select! {
                            _ = session.cancel.cancelled() => return Ok(()),
                            _ = reply.closed() => None,
                            result = apply_input_command(&client, &mut held, command) => Some(result),
                        };
                        if matches!(&result, Some(Ok(()))) {
                            if viewer == Some(true) && tier == QualityTier::High && !format_pending
                                && matches!(refresh.push, PushUpdates::Unknown | PushUpdates::PullOnly)
                            {
                                refresh.input_until = Some(Instant::now() + FRAME_INTERVAL * 2);
                            }
                        } else {
                            let _ = tokio::time::timeout(
                                Duration::from_millis(200),
                                held.release_transient(&client),
                            )
                            .await;
                        }
                        if let Some(result) = result {
                            let _ = reply.send(result);
                        }
                    }
                }
                _ = tokio::time::sleep_until(deadline.unwrap_or(now)), if deadline.is_some() => {}
            }
        }
    }
    .await;
    let _ = result; // Protocol details and server strings never enter logs/UI.
    drop(frames);
    drop(pending);
    drop(inputs);
    drop(probes);
    if session.cancel.is_cancelled() {
        let _ = tokio::time::timeout(Duration::from_secs(1), async {
            if let Some(code) = held.typed_key.take() {
                held.keys.insert(code);
            }
            for code in held.keys.drain() {
                let _ = client.input(X11Event::KeyEvent((code, false).into())).await;
            }
            let _ = client
                .input(X11Event::PointerEvent((held.x, held.y, 0).into()))
                .await;
        })
        .await;
    }
    session.audio.set_enabled(false);
    let _ = client.close().await;
    session.finished.send_replace(true);
}

impl HeldInputs {
    async fn release_transient(&mut self, client: &VncClient) {
        if let Some(key) = self.typed_key {
            if client
                .input(X11Event::KeyEvent((key, false).into()))
                .await
                .is_ok()
            {
                self.typed_key = None;
            }
        }
        if self.wheel_active
            && client
                .input(X11Event::PointerEvent(
                    (self.x, self.y, self.buttons).into(),
                ))
                .await
                .is_ok()
        {
            self.wheel_active = false;
        }
    }
}

fn join_fills(current: &mut VncEvent, next: &VncEvent) -> bool {
    let (VncEvent::Fill(a, color), VncEvent::Fill(b, other)) = (current, next) else {
        return false;
    };
    if color != other {
        return false;
    }
    // Both rectangles have already been clipped to the same negotiated screen.
    if a.y == b.y && a.height == b.height && a.x + a.width == b.x {
        a.width += b.width;
    } else if a.x == b.x && a.width == b.width && a.y + a.height == b.y {
        a.height += b.height;
    } else {
        return false;
    }
    true
}

async fn accept_event(
    image: &mut Framebuffer,
    session: &Session,
    refresh: &mut RefreshPipeline,
    event: VncEvent,
) -> Result<bool> {
    match event {
        VncEvent::QemuAudioSupported => {
            // Serialize the initial response with toolbar changes. The peer
            // may advertise support after a user has already toggled audio.
            let mut confirmed = session.audio_confirmed.lock().await;
            if !*confirmed && session.audio.enabled() {
                update_control(session, session.client.set_qemu_audio(true)).await?;
            }
            *confirmed = true;
            return Ok(false);
        }
        VncEvent::Bell => {
            session.audio.bell();
            return Ok(false);
        }
        VncEvent::PixelPayloadStart => {
            if let Pull::Incremental(sent) = refresh.pull {
                refresh.pull = Pull::Receiving { sent, next: None };
                return Ok(true);
            }
            return Ok(false);
        }
        VncEvent::FrameComplete(stats) => {
            refresh.completed(stats);
            return Ok(true);
        }
        VncEvent::EndOfContinuousUpdates => {
            refresh.push.stopped();
            refresh.activity.last_push = None;
            return Ok(false);
        }
        VncEvent::Fence { flags, payload } => {
            update_control(session, session.client.reply_to_fence(flags, payload)).await?;
            return Ok(false);
        }
        VncEvent::Text(text) => {
            session.clipboard.receive_remote(text);
            return Ok(false);
        }
        VncEvent::Clipboard(message) => {
            for reply in session.clipboard.extended(message).into_iter().flatten() {
                let _ = send(&session.client, X11Event::Clipboard(reply)).await;
            }
            return Ok(false);
        }
        VncEvent::SetResolution(size) => {
            if image.width != 0 && (image.width != size.width || image.height != size.height) {
                refresh.need_full_refresh = true;
                refresh.mark_dirty();
            }
            image.apply(VncEvent::SetResolution(size))?;
            return Ok(false);
        }
        VncEvent::DesktopUpdate(update) => {
            if let Some(layout) = &update.layout {
                if image.width != 0
                    && (image.width != layout.width || image.height != layout.height)
                {
                    refresh.need_full_refresh = true;
                    refresh.mark_dirty();
                }
            }
            image.apply(VncEvent::DesktopUpdate(update))?;
            return Ok(false);
        }
        VncEvent::RawImage(..) | VncEvent::Fill(..) | VncEvent::Copy(..) => {
            let started = refresh.trace.then(Instant::now);
            let result = if let VncEvent::RawImage(rect, pixels) = event {
                let result = image.blit(rect, &pixels);
                session.client.recycle_rect_pixels(pixels);
                result
            } else {
                image.apply(event)
            };
            if let Some(started) = started {
                refresh.blit_elapsed += started.elapsed();
            }
            result?;
            refresh.mark_dirty();
            return Ok(false);
        }
        VncEvent::SetCursor(..) => {
            refresh.mark_dirty();
        }
        _ => {}
    }
    image.apply(event)?;
    Ok(false)
}

async fn update_control(
    session: &Session,
    command: impl std::future::Future<Output = std::result::Result<(), VncError>>,
) -> Result<()> {
    tokio::select! {
        _ = session.cancel.cancelled() => bail!("VNC 会话已关闭"),
        result = tokio::time::timeout(INPUT_TIMEOUT, command) => {
            result.context("VNC 画面更新控制超时")?
                .map_err(|_| anyhow!("VNC 连接已断开，请重新连接"))
        }
    }
}

pub(crate) async fn is_session(id: u32) -> bool {
    SESSIONS.lock().await.contains_key(&id)
}

pub(crate) async fn frame_stream_end(id: u32) -> anyhow::Error {
    if let Ok(session) = get(id).await {
        let mut finished = session.finished.subscribe();
        tokio::select! {
            _ = finished.wait_for(|done| *done) => {}
            _ = session.cancel.cancelled() => {}
        }
    }
    anyhow!("VNC 连接已断开，请重新连接")
}

async fn get(id: u32) -> Result<Arc<Session>> {
    SESSIONS
        .lock()
        .await
        .get(&id)
        .cloned()
        .context("VNC 会话已关闭")
}

pub(crate) async fn network_stats(id: u32) -> Result<DesktopNetworkStats> {
    let session = get(id).await?;
    let stats = *session.network_stats.borrow();
    Ok(stats)
}

pub(crate) async fn set_audio_playback(id: u32, enabled: bool) -> Result<()> {
    let session = get(id).await?;
    let confirmed = session.audio_confirmed.lock().await;
    if session.audio.enabled() != enabled {
        if *confirmed {
            update_control(&session, session.client.set_qemu_audio(enabled)).await?;
        }
        session.audio.set_enabled(enabled);
    }
    Ok(())
}

pub(crate) async fn set_quality_mode(id: u32, mode: u8) -> Result<()> {
    let session = get(id).await?;
    let clamped = if mode <= QUALITY_MODE_LOW {
        mode
    } else {
        QUALITY_MODE_AUTO
    };
    session.quality_mode.send_replace(clamped);
    Ok(())
}

pub(crate) async fn resize(id: u32, width: u16, height: u16) -> Result<bool> {
    validate_desktop_size(width, height)?;
    let session = get(id).await?;
    let result = tokio::select! {
        _ = session.cancel.cancelled() => bail!("VNC 会话已关闭"),
        result = session.client.resize_desktop(width, height) => result,
    };
    match result {
        Ok(_) => Ok(true),
        Err(ResizeError::Unsupported | ResizeError::UnsupportedLayout | ResizeError::Uncertain) => {
            Ok(false)
        }
        Err(ResizeError::Denied(DesktopStatus::OutOfResources | DesktopStatus::InvalidLayout)) => {
            bail!("远端不支持所选分辨率，请选择较小的尺寸")
        }
        Err(ResizeError::Denied(_)) => Ok(false),
        Err(ResizeError::Timeout | ResizeError::DispatchTimeout) => {
            bail!("远端未确认分辨率调整，已保留当前画面")
        }
        Err(ResizeError::Busy) => bail!("正在调整分辨率，请稍候"),
        Err(ResizeError::InvalidDimensions) => bail!("VNC 画面尺寸无效或过大"),
        Err(ResizeError::Disconnected) => bail!("VNC 会话已关闭"),
    }
}

pub(crate) async fn clipboard_active(id: u32, active: bool) -> Result<()> {
    let session = get(id).await?;
    session.clipboard.set_active(active);
    Ok(())
}

pub(crate) async fn clipboard_update(id: u32, text: Option<String>) -> Result<()> {
    let session = get(id).await?;
    let text = text.map(|text| text.replace("\r\n", "\n").replace('\r', "\n"));
    if text
        .as_ref()
        .is_some_and(|text| text.len() > MAX_CLIPBOARD_TEXT)
    {
        bail!("剪贴板文本超出 VNC 大小限制");
    }
    if let Some(notification) = session.clipboard.announce_local(text) {
        send(&session.client, X11Event::Clipboard(notification)).await?;
    }
    Ok(())
}

pub(crate) async fn clipboard_prepare_paste(id: u32) -> Result<()> {
    let session = get(id).await?;
    if let Some(text) = session.clipboard.legacy_paste() {
        send(&session.client, X11Event::CopyText(text)).await?;
    }
    Ok(())
}

pub(crate) async fn clipboard_request(id: u32, offer_id: u32) -> Result<()> {
    let session = get(id).await?;
    if session.clipboard.request(offer_id)? {
        send(
            &session.client,
            X11Event::Clipboard(ExtendedClipboard::RequestText),
        )
        .await?;
    }
    Ok(())
}

pub(crate) async fn clipboard_cancel(id: u32) -> Result<()> {
    get(id).await?.clipboard.cancel();
    Ok(())
}

pub(crate) async fn clipboard_event(id: u32, after: u32) -> Result<Option<DesktopClipboardEvent>> {
    let session = get(id).await?;
    let mut events = session.clipboard.events.subscribe();
    let mut finished = session.finished.subscribe();
    {
        let current = events.borrow();
        if current.sequence != 0 && current.sequence != after {
            return Ok(Some(current.clone()));
        }
    }
    if *finished.borrow() || session.cancel.is_cancelled() {
        bail!("VNC 剪贴板已断开，请重新连接");
    }
    let wait = async {
        loop {
            tokio::select! {
                _ = session.cancel.cancelled() => bail!("VNC 剪贴板已断开，请重新连接"),
                _ = finished.wait_for(|done| *done) => bail!("VNC 剪贴板已断开，请重新连接"),
                changed = events.changed() => {
                    if changed.is_err() {
                        bail!("VNC 剪贴板已断开，请重新连接");
                    }
                    let current = events.borrow_and_update();
                    if current.sequence != 0 && current.sequence != after {
                        return Ok(Some(current.clone()));
                    }
                }
            }
        }
    };
    tokio::time::timeout(Duration::from_millis(500), wait)
        .await
        .unwrap_or(Ok(None))
}

#[cfg(test)]
pub(crate) async fn frame(id: u32, after: u32) -> Result<Option<DesktopFrame>> {
    request_frame(id, after, None).await
}

pub(crate) async fn frame_into(
    id: u32,
    after: u32,
    destination: Option<Box<dyn crate::desktop_frame::FrameDestination>>,
) -> Result<Option<(DesktopFrame, bool, Option<usize>)>> {
    request_frame_reply(
        id,
        after,
        None,
        #[cfg(any(windows, target_os = "macos"))]
        false,
        destination,
    )
    .await
    .map(|reply| reply.map(|item| (item.frame, item.published, item.need_space)))
}

#[cfg(any(windows, target_os = "macos"))]
pub(crate) async fn frame_native_into(
    id: u32,
    after: u32,
    destination: Option<Box<dyn crate::desktop_frame::FrameDestination>>,
) -> Result<Option<(DesktopFrame, bool, bool, Option<usize>)>> {
    request_frame_reply(id, after, None, true, destination)
        .await
        .map(|reply| reply.map(|item| (item.frame, item.is_bgra, item.published, item.need_space)))
}

pub(crate) async fn request_frame(
    id: u32,
    after: u32,
    texture_session: Option<u32>,
) -> Result<Option<DesktopFrame>> {
    let reply = request_frame_reply(
        id,
        after,
        texture_session,
        #[cfg(any(windows, target_os = "macos"))]
        false,
        None,
    )
    .await?;
    let Some(reply) = reply else { return Ok(None) };
    #[cfg(any(target_os = "macos", target_os = "linux"))]
    if let Some((presenter, source)) = reply.source {
        // The long poll and the native upload have separate deadlines. Never
        // lose a full CPU recovery to the timeout on the original request.
        if let Ok(frame) =
            crate::desktop_texture::present_source(id, presenter, reply.frame, source).await
        {
            return Ok(Some(frame));
        }
        return Ok(request_frame_reply(
            id,
            0,
            None,
            #[cfg(target_os = "macos")]
            false,
            None,
        )
        .await?
        .map(|r| r.frame));
    }
    Ok(Some(reply.frame))
}

async fn request_frame_reply(
    id: u32,
    after: u32,
    texture_session: Option<u32>,
    #[cfg(any(windows, target_os = "macos"))] native_bgra: bool,
    destination: Option<Box<dyn crate::desktop_frame::FrameDestination>>,
) -> Result<Option<FrameReply>> {
    let session = get(id).await?;
    let wait = async {
        let (reply, result) = oneshot::channel();
        session
            .frames
            .send(FrameRequest {
                after,
                reply,
                texture_session,
                #[cfg(any(windows, target_os = "macos"))]
                native_bgra,
                destination,
            })
            .await
            .map_err(|_| anyhow!("VNC 连接已断开，请重新连接"))?;
        match result.await {
            Ok(reply) => Ok(Some(reply)),
            Err(_) if session.frames.is_closed() || session.cancel.is_cancelled() => {
                bail!("VNC 连接已断开，请重新连接")
            }
            Err(_) => Ok(None),
        }
    };
    tokio::time::timeout(Duration::from_millis(500), wait)
        .await
        .unwrap_or(Ok(None))
}

async fn send(client: &VncClient, event: X11Event) -> Result<()> {
    tokio::time::timeout(INPUT_TIMEOUT, client.input(event))
        .await
        .context("VNC 输入超时")?
        .map_err(|_| anyhow!("VNC 输入失败，连接已断开"))
}

async fn send_input_command(id: u32, command: InputCommand) -> Result<()> {
    let session = get(id).await?;
    let (reply, result) = oneshot::channel();
    tokio::time::timeout(INPUT_TIMEOUT, async {
        session
            .inputs
            .send(InputRequest { command, reply })
            .await
            .map_err(|_| anyhow!("VNC 输入失败，连接已断开"))?;
        result
            .await
            .map_err(|_| anyhow!("VNC 输入失败，连接已断开"))?
    })
    .await
    .context("VNC 输入超时")?
}

#[allow(clippy::too_many_arguments)]
pub(crate) async fn input(
    id: u32,
    kind: u8,
    code: u32,
    flags: u16,
    x: u16,
    y: u16,
    text: String,
) -> Result<()> {
    anyhow::ensure!(kind <= 2, "VNC 输入类型无效");
    anyhow::ensure!(kind != 2 || text.len() <= 65536, "VNC 输入文本过长");
    send_input_command(
        id,
        InputCommand::Single {
            kind,
            code,
            flags,
            x,
            y,
            text,
        },
    )
    .await
}

pub(crate) async fn input_batch(id: u32, events: Vec<VncInputEvent>) -> Result<()> {
    if events.is_empty() {
        return Ok(());
    }
    anyhow::ensure!(events.len() <= MAX_INPUT_BATCH, "VNC 批量输入过多");
    send_input_command(id, InputCommand::Batch(events)).await
}

async fn apply_input_command(
    client: &VncClient,
    held: &mut HeldInputs,
    command: InputCommand,
) -> Result<()> {
    match command {
        InputCommand::Single {
            kind,
            code,
            flags,
            x,
            y,
            text,
        } => apply_input(client, held, kind, code, flags, x, y, text).await,
        InputCommand::Batch(events) => {
            for event in events {
                let kind = u8::from(event.pointer);
                apply_input(
                    client,
                    held,
                    kind,
                    event.code,
                    event.flags,
                    event.x,
                    event.y,
                    String::new(),
                )
                .await?;
            }
            Ok(())
        }
    }
}

fn map_keysym(code: u32, is_apple_server: bool) -> u32 {
    if !is_apple_server {
        return code;
    }
    // macOS Screen Sharing interprets Alt_L/Alt_R (0xffe9/0xffea) as Command and
    // Meta_L/Meta_R (0xffe7/0xffe8) as Option. Keep Super_L/Super_R as Command
    // and remap Alt to Option so both modifiers work natively on remote Macs.
    match code {
        0xffe9 => 0xffe7,
        0xffea => 0xffe8,
        _ => code,
    }
}

#[allow(clippy::too_many_arguments)]
async fn apply_input(
    client: &VncClient,
    held: &mut HeldInputs,
    kind: u8,
    code: u32,
    flags: u16,
    x: u16,
    y: u16,
    text: String,
) -> Result<()> {
    match kind {
        0 => {
            let code = map_keysym(code, client.is_apple_server());
            let down = flags & 1 == 0;
            send(client, X11Event::KeyEvent((code, down).into())).await?;
            if down {
                held.keys.insert(code);
            } else {
                held.keys.remove(&code);
            }
        }
        1 => {
            held.x = x;
            held.y = y;
            for (flag, bit) in [(0x1000, 1), (0x2000, 4), (0x4000, 2)] {
                if flags & flag != 0 {
                    if flags & 0x8000 != 0 {
                        held.buttons |= bit;
                    } else {
                        held.buttons &= !bit;
                    }
                }
            }
            let wheel = if flags & 0x0200 != 0 {
                if flags & 0x0100 != 0 {
                    16
                } else {
                    8
                }
            } else if flags & 0x0400 != 0 {
                if flags & 0x0100 != 0 {
                    64
                } else {
                    32
                }
            } else {
                0
            };
            if wheel != 0 {
                for _ in 0..code.div_ceil(120).clamp(1, 8) {
                    send(
                        client,
                        X11Event::PointerEvent((x, y, held.buttons | wheel).into()),
                    )
                    .await?;
                    held.wheel_active = true;
                    send(client, X11Event::PointerEvent((x, y, held.buttons).into())).await?;
                    held.wheel_active = false;
                }
            } else {
                send(client, X11Event::PointerEvent((x, y, held.buttons).into())).await?;
            }
        }
        2 => {
            for c in text.chars() {
                let code = if c == '\n' || c == '\r' {
                    0xff0d
                } else if c == '\t' {
                    0xff09
                } else if u32::from(c) <= 255 {
                    u32::from(c)
                } else {
                    0x01000000 | u32::from(c)
                };
                send(client, X11Event::KeyEvent((code, true).into())).await?;
                held.typed_key = Some(code);
                send(client, X11Event::KeyEvent((code, false).into())).await?;
                held.typed_key = None;
            }
        }
        _ => bail!("VNC 输入类型无效"),
    }
    Ok(())
}

pub(crate) async fn probe(id: u32) -> Result<()> {
    let session = get(id).await?;
    let (reply, waiter) = oneshot::channel();
    session
        .probes
        .send(reply)
        .await
        .map_err(|_| anyhow!("VNC 连接已断开，请重新连接"))?;
    waiter
        .await
        .map_err(|_| anyhow!("VNC 连接已断开，请重新连接"))
}

pub(crate) async fn disconnect(id: u32) {
    let Some(session) = SESSIONS.lock().await.remove(&id) else {
        return;
    };
    session.cancel.cancel();
    let _ = tokio::time::timeout(
        Duration::from_secs(2),
        session.finished.subscribe().wait_for(|finished| *finished),
    )
    .await;
}

pub(crate) async fn disconnect_worker(id: u32) {
    let Some(session) = SESSIONS.lock().await.remove(&id) else {
        return;
    };
    session.cancel.cancel();
    let _ = tokio::time::timeout(
        Duration::from_millis(650),
        session.finished.subscribe().wait_for(|finished| *finished),
    )
    .await;
}
