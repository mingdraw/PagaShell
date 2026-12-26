//! Interactive RDP desktop APIs, over direct TCP or an SSH gateway.
use anyhow::Result;
use flutter_rust_bridge::{for_generated::DcoCodec, frb};

use crate::frb_generated::StreamSink;

macro_rules! route_worker {
    ($id:expr, $method:ident($($arg:expr),* $(,)?)) => {
        if let Some(worker) = crate::desktop_worker::get($id).await {
            return worker.$method($($arg),*).await;
        }
    };
}

#[derive(serde::Serialize, serde::Deserialize)]
pub struct DesktopHandshake {
    pub session_id: u32,
    pub fingerprint: String,
    pub certificate_error: Option<String>,
}

#[derive(Clone, Debug, Default, serde::Serialize, serde::Deserialize)]
pub struct DesktopClipboardEvent {
    pub sequence: u32,
    /// 0: ready, 1: text, 2: cached files, 3: receiving, 4: error,
    /// 5: text offer, 6: file list ready, 7: offer cleared, 8: file offer.
    pub kind: u8,
    /// Nonzero for an offer and the information returned for that offer.
    #[serde(default)]
    pub offer_id: u32,
    pub text: Option<String>,
    /// File names in the list (kind 6), local cache paths on completion (kind 2).
    pub files: Vec<String>,
    pub transferred: u64,
    pub total: u64,
    pub error: Option<String>,
}

pub async fn desktop_clipboard_active(
    session_id: u32,
    active: bool,
    cache_directory: String,
) -> Result<()> {
    route_worker!(session_id, clipboard_active(active, cache_directory));
    crate::desktop::clipboard_active(session_id, active, cache_directory).await
}

pub async fn desktop_clipboard_update(
    session_id: u32,
    text: Option<String>,
    files: Vec<String>,
) -> Result<()> {
    route_worker!(session_id, clipboard_update(text, files));
    crate::desktop::clipboard_update(session_id, text, files).await
}

pub async fn desktop_clipboard_event(
    session_id: u32,
    after_sequence: u32,
) -> Result<Option<DesktopClipboardEvent>> {
    route_worker!(session_id, clipboard_event(after_sequence));
    crate::desktop::clipboard_event(session_id, after_sequence).await
}

pub async fn desktop_clipboard_request(
    session_id: u32,
    offer_id: u32,
    file_list_only: bool,
) -> Result<()> {
    route_worker!(session_id, clipboard_request(offer_id, file_list_only));
    crate::desktop::clipboard_request(session_id, offer_id, file_list_only).await
}

pub async fn desktop_clipboard_cancel(session_id: u32) -> Result<()> {
    route_worker!(session_id, clipboard_cancel());
    crate::desktop::clipboard_cancel(session_id).await
}

#[derive(serde::Serialize, serde::Deserialize)]
pub struct DesktopFrame {
    pub sequence: u32,
    /// Full desktop size. Pixels contain the whole image or a packed atlas.
    pub width: u16,
    pub height: u16,
    pub bitmap_width: u16,
    pub bitmap_height: u16,
    // The process transport carries the actual pixels in shared memory.
    #[serde(skip)]
    pub rgba: Vec<u8>,
    pub tiles: Vec<DesktopTile>,
    pub cursor: Option<DesktopCursor>,
    #[serde(skip)]
    pub texture_id: Option<i64>,
}

#[repr(C)]
#[derive(serde::Serialize, serde::Deserialize)]
pub struct DesktopTile {
    pub x: u16,
    pub y: u16,
    pub width: u16,
    pub height: u16,
    pub source_x: u16,
    pub source_y: u16,
}

#[derive(Clone, serde::Serialize, serde::Deserialize)]
pub struct DesktopCursor {
    /// 0: local default pointer; 1: hidden; 2: RGBA bitmap.
    pub kind: u8,
    pub width: u16,
    pub height: u16,
    pub hotspot_x: u16,
    pub hotspot_y: u16,
    pub rgba: Vec<u8>,
}

/// Real-time RDP network telemetry and adaptive quality status.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub struct DesktopNetworkStats {
    /// Smoothed round-trip latency in milliseconds, when measured.
    pub rtt_ms: Option<u32>,
    /// Live receive throughput in kilobits per second.
    pub throughput_kbps: u32,
    /// Estimated link bandwidth in kilobits per second, when known.
    pub bandwidth_kbps: Option<u32>,
    /// Packet loss / retransmission ratio in permille (0..=1000 => 0.0%..=100.0%).
    pub packet_loss_permille: Option<u16>,
    /// Recent delivered frame rate (frames per second).
    pub fps: u16,
    /// Signal bars: 0 = measuring, 1 = poor, 2 = fair, 3 = good, 4 = excellent.
    pub signal_level: u8,
    /// Active visual quality tier: 0 = High, 1 = Balanced, 2 = Low.
    pub quality_tier: u8,
    /// Quality selection mode: 0 = Auto, 1 = High, 2 = Balanced, 3 = Low.
    pub quality_mode: u8,
    /// Active transport kind: 0 = TCP, 1 = UDP, 2 = Tunnel/Gateway.
    pub transport_kind: u8,
}

pub struct DesktopWorkerStarted {
    pub session_id: u32,
    pub process_id: u32,
}

/// Starts an RDP worker and returns its cancellable session before
/// any network operation starts. No target or credentials are passed on argv.
pub async fn desktop_worker_open() -> Result<DesktopWorkerStarted> {
    crate::desktop_worker::open().await
}

pub async fn desktop_worker_handshake(
    session_id: u32,
    host: String,
    port: u16,
) -> Result<DesktopHandshake> {
    route_worker!(session_id, handshake(session_id, host, port));
    let _ = (session_id, host, port);
    anyhow::bail!("RDP 会话进程已关闭");
}

pub async fn desktop_worker_handshake_via_page(
    session_id: u32,
    host: String,
    port: u16,
    gateway: crate::api::page::PageGateway,
) -> Result<DesktopHandshake> {
    route_worker!(
        session_id,
        handshake_via_page(session_id, host, port, gateway)
    );
    let _ = (session_id, host, port, gateway);
    anyhow::bail!("RDP 会话进程已关闭");
}

pub async fn desktop_worker_handshake_via_ssh(
    session_id: u32,
    host: String,
    port: u16,
    ssh_gateway_id: u32,
) -> Result<DesktopHandshake> {
    route_worker!(
        session_id,
        handshake_via_ssh(session_id, host, port, ssh_gateway_id)
    );
    let _ = (session_id, host, port, ssh_gateway_id);
    anyhow::bail!("RDP 会话进程已关闭");
}

#[derive(serde::Serialize, serde::Deserialize)]
pub struct DesktopDriveMapping {
    pub name: String,
    pub local_path: String,
}

#[derive(serde::Serialize, serde::Deserialize)]
pub struct DesktopBitmapCache {
    pub directory: String,
    pub key: Vec<u8>,
}

// FRB maps these to named arguments in Dart.
#[allow(clippy::too_many_arguments)]
pub async fn desktop_authenticate(
    session_id: u32,
    expected_fingerprint: String,
    username: String,
    password: String,
    domain: String,
    keyboard_layout: Option<u32>,
    performance_mode: bool,
    audio_playback: bool,
    gpu_compositing: bool,
    h264_hardware_decoding: bool,
    rdp_drive_mappings: Vec<DesktopDriveMapping>,
    bitmap_cache: Option<DesktopBitmapCache>,
) -> Result<()> {
    let preferences = crate::rdp::ClientPreferences {
        keyboard_layout,
        performance_mode,
        audio_playback,
        h264_hardware_decoding,
        rdp_drive_mappings,
        bitmap_cache,
    };
    #[cfg(windows)]
    let gpu_adapter_luid =
        crate::desktop_texture::Presenter::for_session(session_id).and_then(|p| p.adapter_luid());
    #[cfg(target_os = "macos")]
    let gpu_adapter_luid = crate::desktop_texture::Presenter::for_session(session_id)
        .filter(|p| p.supports_gpu())
        .map(|_| 0u64);
    #[cfg(not(any(windows, target_os = "macos")))]
    let gpu_adapter_luid: Option<u64> = None;
    let gpu_adapter_luid = gpu_adapter_luid.filter(|_| gpu_compositing);

    route_worker!(
        session_id,
        authenticate(
            expected_fingerprint,
            username,
            password,
            domain,
            preferences,
            gpu_adapter_luid,
        )
    );
    crate::desktop::authenticate_with_gpu(
        session_id,
        expected_fingerprint,
        username,
        password,
        domain,
        preferences,
        gpu_adapter_luid,
    )
    .await
}

/// Long poll coalesced damage. Pixels are copied only when a consumer is ready.
/// The single result travels as DCO typed data rather than byte-by-byte SSE.
#[frb(stream_dart_await)]
pub async fn desktop_frame(
    session_id: u32,
    after_sequence: u32,
    sink: StreamSink<Option<DesktopFrame>, DcoCodec>,
) -> Result<()> {
    let _ = sink.add(frame_once(session_id, after_sequence).await?);
    Ok(())
}

async fn frame_once(session_id: u32, after_sequence: u32) -> Result<Option<DesktopFrame>> {
    if let Some(worker) = crate::desktop_worker::get(session_id).await {
        return worker.frame(session_id, after_sequence).await;
    }
    if let Some(worker) = crate::desktop_worker::get_vnc(session_id).await {
        return worker.vnc_frame(session_id, after_sequence).await;
    }
    if crate::vnc::is_session(session_id).await {
        return super::vnc::frame_once(session_id, after_sequence).await;
    }
    #[cfg(any(windows, target_os = "macos", target_os = "linux"))]
    let native = crate::desktop_texture::Presenter::for_session(session_id).is_some();
    #[cfg(not(any(windows, target_os = "macos", target_os = "linux")))]
    let native = false;
    let mode = if !native {
        crate::desktop_frame::SnapshotMode::FlutterAtlas
    } else {
        #[cfg(any(target_os = "macos", target_os = "linux"))]
        {
            crate::desktop_frame::SnapshotMode::NativeBorrow
        }
        #[cfg(not(any(target_os = "macos", target_os = "linux")))]
        {
            crate::desktop_frame::SnapshotMode::NativePacked
        }
    };
    let delivery = crate::desktop::frame_delivery(session_id, after_sequence, mode, None).await?;
    let frame = match delivery {
        None => None,
        #[cfg(any(target_os = "macos", target_os = "linux"))]
        Some(crate::desktop_frame::FrameDelivery {
            frame,
            source: Some(source),
            ..
        }) => {
            use crate::desktop_texture::{present_source, Presenter};
            if let Some(presenter) = Presenter::for_session(session_id) {
                if let Ok(frame) = present_source(session_id, presenter, frame, source).await {
                    return Ok(Some(frame));
                }
            } else {
                drop(source);
            }
            // The texture can disappear while a long poll is in progress.
            // A borrowed frame never contains a usable Flutter base.
            crate::desktop::frame_delivery(
                session_id,
                0,
                crate::desktop_frame::SnapshotMode::FlutterAtlas,
                None,
            )
            .await?
            .map(|d| d.frame)
        }
        Some(crate::desktop_frame::FrameDelivery { frame, gpu, .. }) => {
            #[cfg(any(windows, target_os = "macos"))]
            let presented = if let Some(gpu) = gpu {
                match crate::desktop_texture::present_gpu(session_id, frame, gpu).await {
                    Ok(frame) => Ok(frame),
                    Err(()) => {
                        crate::desktop::disable_gpu(session_id).await;
                        let Some(cpu) = crate::desktop::frame_delivery(
                            session_id,
                            0,
                            crate::desktop_frame::SnapshotMode::FlutterAtlas,
                            None,
                        )
                        .await?
                        else {
                            return Ok(None);
                        };
                        crate::desktop_texture::present(session_id, cpu.frame).await
                    }
                }
            } else {
                crate::desktop_texture::present(session_id, frame).await
            };
            #[cfg(target_os = "linux")]
            let presented = {
                let _ = gpu;
                crate::desktop_texture::present(session_id, frame).await
            };
            #[cfg(not(any(windows, target_os = "macos", target_os = "linux")))]
            let presented: std::result::Result<DesktopFrame, ()> = {
                let _ = gpu;
                Ok(frame)
            };
            match presented {
                Ok(frame) if !native || frame.texture_id.is_some() => Some(frame),
                // The texture can be detached while the long poll is waiting.
                // Never send a packed texture patch to Dart's tiled renderer.
                _ => crate::desktop::frame_delivery(
                    session_id,
                    0,
                    crate::desktop_frame::SnapshotMode::FlutterAtlas,
                    None,
                )
                .await?
                .map(|d| d.frame),
            }
        }
    };
    Ok(frame)
}

#[frb(sync)]
pub fn desktop_frame_stream_open(session_id: u32) -> u32 {
    crate::desktop_frame_stream::open(session_id)
}

async fn frame_stream_end(session_id: u32) -> anyhow::Error {
    if let Some(worker) = crate::desktop_worker::get(session_id).await {
        return worker.frame_stream_end().await;
    }
    if let Some(worker) = crate::desktop_worker::get_vnc(session_id).await {
        return worker.frame_stream_end().await;
    }
    if crate::vnc::is_session(session_id).await {
        return crate::vnc::frame_stream_end(session_id).await;
    }
    crate::desktop::frame_stream_end(session_id).await
}

/// Push coalesced damage through one stream for the lifetime of the viewer.
/// Sequence zero grants the first frame. Later credits acknowledge the
/// previous frame and allow one more delivery.
pub async fn desktop_frame_stream(
    session_id: u32,
    token: u32,
    sink: StreamSink<DesktopFrame, DcoCodec>,
) {
    let Some(stream) = crate::desktop_frame_stream::FrameStream::start(session_id, token) else {
        return;
    };
    let mut after = 0;
    #[cfg(any(windows, target_os = "macos", target_os = "linux"))]
    let mut texture_was_used = false;
    let mut ended = Box::pin(frame_stream_end(session_id));
    loop {
        let ready = tokio::select! {
            ready = stream.ready() => ready,
            error = &mut ended => {
                if !stream.closed() {
                    let _ = sink.add_error(error);
                }
                false
            }
        };
        if !ready {
            return;
        }
        let frame = {
            let _upload = stream.upload.lock().await;
            if stream.closed() {
                return;
            }
            if !stream.can_fetch() {
                continue;
            }
            #[cfg(any(windows, target_os = "macos", target_os = "linux"))]
            let after = if texture_was_used
                && crate::desktop_texture::Presenter::for_session(session_id).is_none()
            {
                // Some backends first see upload errors on Flutter's raster
                // thread. Recover a full CPU base even on a static desktop.
                0
            } else {
                after
            };
            frame_once(session_id, after).await
        };
        match frame {
            Ok(Some(frame)) => {
                after = frame.sequence;
                #[cfg(any(windows, target_os = "macos", target_os = "linux"))]
                {
                    texture_was_used = frame.texture_id.is_some();
                }
                if !stream.delivered(after) || sink.add(frame).is_err() {
                    return;
                }
            }
            Ok(None) => {}
            Err(error) => {
                if !stream.closed() {
                    let _ = sink.add_error(error);
                }
                return;
            }
        }
    }
}

#[frb(sync)]
pub fn desktop_frame_consume(session_id: u32, token: u32, sequence: u32) {
    crate::desktop_frame_stream::consume(session_id, token, sequence);
}

#[frb(sync)]
pub fn desktop_frame_stream_stop(session_id: u32, token: u32) {
    crate::desktop_frame_stream::stop(session_id, Some(token));
}

#[frb(sync)]
pub fn desktop_frame_stream_set_visible(session_id: u32, token: u32, visible: bool) {
    crate::desktop_frame_stream::set_visible(session_id, token, visible);
}

/// kind: 0 scan code, 1 pointer, 2 Unicode text, 3 synchronize keyboard locks.
pub async fn desktop_input(
    session_id: u32,
    kind: u8,
    code: u16,
    flags: u16,
    x: u16,
    y: u16,
    text: String,
) -> Result<()> {
    route_worker!(session_id, input(kind, code, flags, x, y, text));
    crate::desktop::input(session_id, kind, code, flags, x, y, text).await
}

#[derive(serde::Serialize, serde::Deserialize)]
pub struct DesktopInputEvent {
    pub pointer: bool,
    pub code: u16,
    pub flags: u16,
    pub x: u16,
    pub y: u16,
}

/// Send ordered keyboard and pointer edges in one Fast-Path input PDU.
pub async fn desktop_input_batch(session_id: u32, events: Vec<DesktopInputEvent>) -> Result<()> {
    route_worker!(session_id, input_batch(events));
    crate::desktop::input_batch(session_id, events).await
}

/// Requests a remote monitor size. False means Display Control was unavailable.
pub async fn desktop_resize(session_id: u32, width: u16, height: u16) -> Result<bool> {
    route_worker!(session_id, resize(width, height));
    crate::desktop::resize(session_id, width, height).await
}

/// Returns the latest RDP network latency, speed, packet loss, and adaptive quality snapshot.
pub async fn desktop_network_stats(session_id: u32) -> Result<DesktopNetworkStats> {
    route_worker!(session_id, network_stats());
    crate::desktop::network_stats(session_id).await
}

/// Selects the RDP adaptive quality policy: 0 = Auto, 1 = High, 2 = Balanced, 3 = Low.
pub async fn desktop_set_quality_mode(session_id: u32, mode: u8) -> Result<()> {
    route_worker!(session_id, set_quality_mode(mode));
    crate::desktop::set_quality_mode(session_id, mode).await
}

/// Mute or resume an already negotiated RDP audio channel.
pub async fn desktop_set_audio_playback(session_id: u32, enabled: bool) -> Result<()> {
    route_worker!(session_id, set_audio_playback(enabled));
    crate::desktop::set_audio_playback(session_id, enabled).await
}

pub async fn desktop_disconnect(session_id: u32) -> Result<()> {
    crate::desktop_frame_stream::stop(session_id, None);
    #[cfg(any(windows, target_os = "macos", target_os = "linux"))]
    crate::desktop_texture::pagashell_rdp_texture_detach(session_id);
    if let Some(worker) = crate::desktop_worker::remove(session_id).await {
        worker.close().await;
        return Ok(());
    }
    crate::desktop::disconnect(session_id).await;
    Ok(())
}
