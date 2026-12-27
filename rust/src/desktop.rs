use std::collections::{HashMap, VecDeque};
use std::pin::Pin;
use std::sync::atomic::{AtomicU8, Ordering};
use std::sync::{Arc, LazyLock};
use std::task::{Context as TaskContext, Poll};
use std::time::Duration;

use crate::api::desktop::{
    DesktopCursor, DesktopFrame, DesktopHandshake, DesktopInputEvent, DesktopNetworkStats,
};
use crate::desktop_audio::SessionAudio;
use crate::desktop_clipboard::{Clipboard, Command as ClipboardCommand};
use crate::desktop_display::{DisplayControl, PreparedResize, ResizeRequest};
use crate::desktop_frame::{FrameDelivery, FrameEncoder, FrameRequest, SnapshotMode};
use crate::desktop_frame_flow::FrameFlow;
use crate::desktop_graphics::{GraphicsChannel, GraphicsDecode};
use crate::desktop_network::{
    DesktopNetworkTracker, TcpInfoSampler, QUALITY_MODE_AUTO, QUALITY_MODE_LOW, TRANSPORT_TCP,
    TRANSPORT_TUNNEL, TRANSPORT_UDP,
};
use crate::desktop_transport::{Packet, PacketReader};
use crate::desktop_udp::Sideband;
use crate::rdp::ServerDisconnect;
use anyhow::{anyhow, bail, Context, Result};
use futures_util::FutureExt;
use ironrdp::connector::{self, ClientConnector, Credentials};
use ironrdp::core::WriteBuf;
use ironrdp::dvc::{
    pdu::SoftSyncTunnelType, DrdynvcClient, DvcClientProcessor, DvcMessage, DvcMessageBatch,
};
use ironrdp::pdu::input::fast_path::{FastPathInputEvent, KeyboardFlags, SynchronizeFlags};
use ironrdp::pdu::input::mouse::{MousePdu, PointerFlags};
use ironrdp::pdu::rdp::autodetect::AutoDetectRequest;
use ironrdp::session::{ActiveStage, ActiveStageBuilder, ActiveStageOutput, DrawingOrdersConfig};
use ironrdp_egfx::client::{BitmapUpdate, GraphicsPipelineClient, GraphicsPipelineHandler};
use ironrdp_egfx::decode::{H264Decoder, OpenH264Decoder};
use ironrdp_egfx::pdu::{CacheToSurfacePdu, CapabilityVersion, SolidFillPdu, SurfaceToSurfacePdu};
use ironrdp_tokio::{split_tokio_framed, FramedWrite, TokioFramed};
use sha2::{Digest, Sha256};
use tokio::io::{AsyncRead, AsyncWrite, ReadBuf, WriteHalf};
use tokio::net::TcpStream;
use tokio::sync::{mpsc, oneshot, watch, Mutex};
use tokio::time::Instant;
use tokio_rustls::{client::TlsStream, rustls, TlsConnector};
use tokio_util::sync::CancellationToken;
use x509_cert::der::Decode;

pub(crate) enum Transport {
    Direct {
        stream: TcpStream,
        probe: Arc<TcpInfoSampler>,
    },
    Ssh(russh::ChannelStream<russh::client::Msg>),
    Page(Box<crate::page::PageStream>),
    #[cfg(windows)]
    Pipe(tokio::net::windows::named_pipe::NamedPipeClient),
    #[cfg(unix)]
    Pipe(tokio::net::UnixStream),
}
impl Transport {
    pub(crate) async fn connect(
        host: &str,
        port: u16,
        ssh_gateway: Option<u32>,
        page_gateway: Option<crate::api::page::PageGateway>,
        deadline: Instant,
        tcp_error: &'static str,
    ) -> Result<Self> {
        if let Some(gateway) = page_gateway {
            return Ok(Self::Page(Box::new(
                crate::page::connect(gateway, host, port, deadline).await?,
            )));
        }
        if let Some(id) = ssh_gateway {
            return Ok(Self::Ssh(
                crate::api::ssh::desktop_tunnel(id, host.to_owned(), port).await?,
            ));
        }
        let stream = TcpStream::connect((host, port)).await.context(tcp_error)?;
        stream.set_nodelay(true)?;
        Ok(Self::Direct {
            stream,
            probe: Arc::default(),
        })
    }

    pub(crate) fn tcp_probe(&self) -> Option<Arc<TcpInfoSampler>> {
        match self {
            Self::Direct { probe, .. } => Some(Arc::clone(probe)),
            _ => None,
        }
    }
}

impl AsyncRead for Transport {
    fn poll_read(
        self: Pin<&mut Self>,
        cx: &mut TaskContext<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<std::io::Result<()>> {
        match self.get_mut() {
            Self::Direct { stream, probe } => {
                probe.maybe_sample(stream);
                Pin::new(stream).poll_read(cx, buf)
            }
            Self::Ssh(s) => Pin::new(s).poll_read(cx, buf),
            Self::Page(s) => Pin::new(s).poll_read(cx, buf),
            Self::Pipe(s) => Pin::new(s).poll_read(cx, buf),
        }
    }
}
impl AsyncWrite for Transport {
    fn poll_write(
        self: Pin<&mut Self>,
        cx: &mut TaskContext<'_>,
        buf: &[u8],
    ) -> Poll<std::io::Result<usize>> {
        match self.get_mut() {
            Self::Direct { stream, probe } => {
                probe.maybe_sample(stream);
                Pin::new(stream).poll_write(cx, buf)
            }
            Self::Ssh(s) => Pin::new(s).poll_write(cx, buf),
            Self::Page(s) => Pin::new(s).poll_write(cx, buf),
            Self::Pipe(s) => Pin::new(s).poll_write(cx, buf),
        }
    }
    fn poll_flush(self: Pin<&mut Self>, cx: &mut TaskContext<'_>) -> Poll<std::io::Result<()>> {
        match self.get_mut() {
            Self::Direct { stream, .. } => Pin::new(stream).poll_flush(cx),
            Self::Ssh(s) => Pin::new(s).poll_flush(cx),
            Self::Page(s) => Pin::new(s).poll_flush(cx),
            Self::Pipe(s) => Pin::new(s).poll_flush(cx),
        }
    }
    fn poll_shutdown(self: Pin<&mut Self>, cx: &mut TaskContext<'_>) -> Poll<std::io::Result<()>> {
        match self.get_mut() {
            Self::Direct { stream, .. } => Pin::new(stream).poll_shutdown(cx),
            Self::Ssh(s) => Pin::new(s).poll_shutdown(cx),
            Self::Page(s) => Pin::new(s).poll_shutdown(cx),
            Self::Pipe(s) => Pin::new(s).poll_shutdown(cx),
        }
    }
}
type SessionStream = TlsStream<Transport>;
type Framed = TokioFramed<SessionStream>;
type Writer = TokioFramed<WriteHalf<SessionStream>>;
type UdpAttempt =
    Pin<Box<dyn std::future::Future<Output = Option<ironrdp_rdpeudp_tokio::UdpTransport>> + Send>>;
const TIMEOUT: Duration = Duration::from_secs(30);
const REDRAW_INTERVAL: Duration = Duration::from_secs(2);
const DISPLAY_CHANGE_WINDOW: Duration = Duration::from_secs(3);
static SESSIONS: LazyLock<Mutex<HashMap<u32, Arc<Desktop>>>> = LazyLock::new(Default::default);

pub(crate) use crate::desktop_frame::reserve_desktop_session_id as reserve_session_id;

struct Pending {
    connector: ClientConnector,
    upgraded: ironrdp_tokio::Upgraded,
    framed: Framed,
    public_key: Vec<u8>,
    host: String,
    port: u16,
    udp: Sideband,
    tcp_probe: Option<Arc<TcpInfoSampler>>,
    tracker: DesktopNetworkTracker,
}

struct SessionChannels {
    result: connector::ConnectionResult,
    display: DisplayControl,
    audio: SessionAudio,
    graphics: GraphicsEvents,
    decode: GraphicsDecode,
    udp: Sideband,
    tcp_probe: Option<Arc<TcpInfoSampler>>,
    tracker: DesktopNetworkTracker,
    quality_mode: watch::Receiver<u8>,
}

// Authentication consumes the handshake. Only the running worker can take
// the three receivers, and it always takes them together.
struct Startup {
    pending: Option<Box<Pending>>,
    commands: mpsc::Receiver<Vec<FastPathInputEvent>>,
    requests: mpsc::Receiver<FrameRequest>,
    resizes: mpsc::Receiver<ResizeRequest>,
}

struct Desktop {
    fingerprint: String,
    audio: std::sync::OnceLock<SessionAudio>,
    startup: Mutex<Option<Startup>>,
    cancel: CancellationToken,
    gpu_disable: CancellationToken,
    network_stats: watch::Sender<DesktopNetworkStats>,
    quality_mode: watch::Sender<u8>,
    commands: mpsc::Sender<Vec<FastPathInputEvent>>,
    frames: mpsc::Sender<FrameRequest>,
    finished: watch::Sender<Option<String>>,
    resizes: mpsc::Sender<ResizeRequest>,
    clipboard: Clipboard,
}

impl Desktop {
    fn new(fingerprint: String, clipboard: Clipboard, pending: Option<Pending>) -> Self {
        let stats = pending
            .as_ref()
            .map(|p| p.tracker.snapshot())
            .unwrap_or_default();
        let (commands, input) = mpsc::channel(256);
        let (frames, requests) = mpsc::channel(4);
        let (resizes, resize) = mpsc::channel(4);
        Self {
            fingerprint,
            audio: Default::default(),
            startup: Mutex::new(Some(Startup {
                pending: pending.map(Box::new),
                commands: input,
                requests,
                resizes: resize,
            })),
            cancel: CancellationToken::new(),
            gpu_disable: CancellationToken::new(),
            network_stats: watch::channel(stats).0,
            quality_mode: watch::channel(QUALITY_MODE_AUTO).0,
            finished: watch::channel(None).0,
            commands,
            frames,
            resizes,
            clipboard,
        }
    }

    async fn take_handshake(&self) -> Option<Box<Pending>> {
        self.startup.lock().await.as_mut()?.pending.take()
    }
}

const GRAPHICS_RESET: u8 = 1 << 0;
const GRAPHICS_CONTENT: u8 = 1 << 1;
const GRAPHICS_COMMITTED: u8 = 1 << 2;
const GRAPHICS_CLOSED: u8 = 1 << 3;

#[derive(Clone, Default)]
struct GraphicsEvents {
    state: Arc<AtomicU8>,
}

impl GraphicsEvents {
    fn take_transitions(&self) -> u8 {
        // The session drains callbacks only after a graphics job has returned.
        let clear = GRAPHICS_RESET | GRAPHICS_CLOSED;
        let state = self.state.load(Ordering::Relaxed);
        if state & clear != 0 {
            self.state.fetch_and(!clear, Ordering::Relaxed);
        }
        state
    }

    fn content(&self) {
        if self.state.load(Ordering::Relaxed) & GRAPHICS_CONTENT == 0 {
            self.state.fetch_or(GRAPHICS_CONTENT, Ordering::Relaxed);
        }
    }
}

impl GraphicsPipelineHandler for GraphicsEvents {
    fn small_bitmap_cache(&self) -> bool {
        false
    }

    fn on_reset_graphics(&mut self, _: u32, _: u32) {
        self.state.store(GRAPHICS_RESET, Ordering::Relaxed);
    }

    fn on_bitmap_updated(&mut self, update: &BitmapUpdate) {
        if !update.data.is_empty() {
            self.content();
        }
    }

    fn needs_bitmap_pixels(&self) -> bool {
        false
    }

    fn on_compositor_pixels_applied(&mut self) {
        self.content();
    }

    fn on_solid_fill(&mut self, fill: &SolidFillPdu) {
        if !fill.rectangles.is_empty() {
            self.content();
        }
    }

    fn on_surface_to_surface(&mut self, copy: &SurfaceToSurfacePdu) {
        if !copy.destination_points.is_empty() {
            self.content();
        }
    }

    fn on_cache_to_surface(&mut self, copy: &CacheToSurfacePdu) {
        if !copy.destination_points.is_empty() {
            self.content();
        }
    }

    fn on_frame_complete(&mut self, _: u32) {
        let state = self.state.load(Ordering::Relaxed);
        if state & GRAPHICS_CONTENT != 0 && state & GRAPHICS_COMMITTED == 0 {
            self.state.fetch_or(GRAPHICS_COMMITTED, Ordering::Relaxed);
        }
    }

    fn on_close(&mut self) {
        self.state.fetch_or(GRAPHICS_CLOSED, Ordering::Relaxed);
    }
}

#[derive(Default)]
struct FrameAvailability {
    ready: bool,
    awaiting_egfx_content: bool,
}

impl FrameAvailability {
    fn update(&mut self, transitions: u8, has_damage: bool) {
        if transitions & GRAPHICS_RESET != 0 {
            self.ready = false;
            self.awaiting_egfx_content = true;
        }
        if transitions & (GRAPHICS_COMMITTED | GRAPHICS_CLOSED) != 0 {
            self.awaiting_egfx_content = false;
        }
        // MapSurfaceToOutput can dirty a zero-filled surface on its own. Only
        // resume presenting after a pixel update is committed to the output.
        self.ready |= has_damage && !self.awaiting_egfx_content;
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum RedrawMethod {
    RefreshRect,
    OutputToggle,
}

impl RedrawMethod {
    fn select(refresh_rect: bool, suppress_output: bool) -> Option<Self> {
        if suppress_output {
            Some(Self::OutputToggle)
        } else if refresh_rect {
            Some(Self::RefreshRect)
        } else {
            None
        }
    }
}

struct RedrawRecovery {
    pending: bool,
    next_at: Instant,
    egfx_drops: u64,
    method: Option<RedrawMethod>,
}

impl RedrawRecovery {
    fn new(method: Option<RedrawMethod>) -> Self {
        Self {
            pending: false,
            next_at: Instant::now(),
            egfx_drops: 0,
            method,
        }
    }

    fn observe(&mut self, transitions: u8, bitmap_discarded: bool, egfx_drops: u64) {
        if transitions & (GRAPHICS_RESET | GRAPHICS_CLOSED) != 0 {
            // The new output has no dependency on pixels dropped on the old
            // one. Later drops can schedule a fresh request.
            self.pending = false;
        } else if bitmap_discarded || egfx_drops > self.egfx_drops {
            self.schedule();
        }
        self.egfx_drops = egfx_drops;
    }

    fn schedule(&mut self) {
        self.pending |= self.method.is_some();
    }

    fn sent(&mut self) {
        self.pending = false;
        self.next_at = Instant::now() + REDRAW_INTERVAL;
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum GpuDeliveryAction {
    PresentGpu,
    CursorOnly,
    RequestGpuRedraw,
    FallbackToCpu,
    Wait,
}

fn gpu_delivery_action(
    gpu_base_delivered: bool,
    has_pending_gpu_frame: bool,
    request_after: u32,
    request_native: bool,
    encoder_ready: bool,
) -> GpuDeliveryAction {
    if !request_native {
        return GpuDeliveryAction::FallbackToCpu;
    }
    if has_pending_gpu_frame {
        return GpuDeliveryAction::PresentGpu;
    }
    if gpu_base_delivered && encoder_ready {
        if request_after == 0 {
            GpuDeliveryAction::RequestGpuRedraw
        } else {
            GpuDeliveryAction::CursorOnly
        }
    } else {
        GpuDeliveryAction::Wait
    }
}

fn graphics_pipeline(
    graphics: GraphicsEvents,
    h264_hardware_decoding: bool,
) -> GraphicsPipelineClient {
    // A server may send independent H.264 streams on different surfaces.
    // The bundled decoder exposes YUV planes, allowing AVC444 and AVC444v2.
    let new_decoder = move || -> Option<Box<dyn H264Decoder>> {
        let software = OpenH264Decoder::new().ok()?;
        #[cfg(any(windows, target_os = "macos", target_os = "linux"))]
        if h264_hardware_decoding {
            return Some(Box::new(crate::desktop_h264::NativeFallback::new(
                software,
                crate::desktop_h264::open_native,
            )));
        }
        #[cfg(not(any(windows, target_os = "macos", target_os = "linux")))]
        let _ = h264_hardware_decoding;
        Some(Box::new(software))
    };
    GraphicsPipelineClient::new(Box::new(graphics), new_decoder())
        .with_h264_decoder_factory(Box::new(new_decoder))
}

fn attach_dynamic_channels(
    connector: &mut ClientConnector,
    display: &DisplayControl,
    channel: impl DvcClientProcessor + 'static,
    audio: &SessionAudio,
) {
    connector.config.support_dyn_vc_gfx_protocol = true;
    let channels = DrdynvcClient::new()
        .with_dynamic_channel(channel)
        .with_dynamic_channel(display.client());
    let channels = crate::desktop_audio::attach(connector, channels, audio);
    connector.attach_static_channel(channels);
}

#[cfg(test)]
fn configure_graphics(
    connector: &mut ClientConnector,
    display: &DisplayControl,
    graphics: &GraphicsEvents,
    h264_hardware_decoding: bool,
) {
    attach_dynamic_channels(
        connector,
        display,
        graphics_pipeline(graphics.clone(), h264_hardware_decoding)
            .with_deferred_frame_acks()
            .with_direct_output()
            .with_opaque_surface_base(),
        &SessionAudio::default(),
    );
}

pub(crate) async fn prepare(
    host: String,
    port: u16,
    ssh_gateway: Option<u32>,
) -> Result<DesktopHandshake> {
    prepare_with_page(host, port, ssh_gateway, None).await
}

pub(crate) async fn prepare_with_page(
    host: String,
    port: u16,
    ssh_gateway: Option<u32>,
    page_gateway: Option<crate::api::page::PageGateway>,
) -> Result<DesktopHandshake> {
    let deadline = tokio::time::Instant::now() + TIMEOUT;
    prepare_inner(deadline, async move {
        let stream = Transport::connect(
            &host,
            port,
            ssh_gateway,
            page_gateway,
            deadline,
            "RDP TCP 连接失败",
        )
        .await?;
        Ok((host, port, stream))
    })
    .await
}

pub(crate) async fn prepare_transport(
    host: String,
    port: u16,
    stream: Transport,
) -> Result<DesktopHandshake> {
    let deadline = tokio::time::Instant::now() + TIMEOUT;
    prepare_inner(deadline, async move { Ok((host, port, stream)) }).await
}

async fn prepare_inner(
    deadline: tokio::time::Instant,
    open_stream: impl std::future::Future<Output = Result<(String, u16, Transport)>>,
) -> Result<DesktopHandshake> {
    let (pending, fingerprint, certificate_error, clipboard) =
        tokio::time::timeout_at(deadline, async {
            let (host, port, stream) = open_stream.await?;
            let tcp_probe = stream.tcp_probe();
            let udp_peer = match &stream {
                Transport::Direct { stream: tcp, .. }
                    if std::env::var_os("PAGASHELL_RDP_UDP").as_deref() != Some("0".as_ref()) =>
                {
                    tcp.peer_addr().ok()
                }
                _ => None,
            };
            let mut config = crate::rdp::config();
            if udp_peer.is_some() {
                config.multitransport_flags = Some(crate::desktop_udp::advertised_flags());
            }
            config.desktop_size = connector::DesktopSize {
                width: 1280,
                height: 800,
            };
            config.bitmap = Some(crate::rdp::bitmap_config(
                std::env::var_os("PAGASHELL_RDP_GDI_CACHE").as_deref() != Some("0".as_ref()),
            )?);
            // Cursor shapes are sent separately and positioned locally by Flutter.
            // Moving the pointer must not trigger full framebuffer transfers.
            config.enable_server_pointer = true;
            config.pointer_software_rendering = false;
            let mut connector = ClientConnector::new(config, "0.0.0.0:0".parse()?);
            let clipboard = Clipboard::new();
            connector.attach_static_channel(clipboard.client());
            let mut framed = TokioFramed::new(stream);
            let negotiation_started = Instant::now();
            let upgrade = ironrdp_tokio::connect_begin(&mut framed, &mut connector)
                .await
                .context("RDP 安全协议协商失败")?;
            let handshake_rtt = Some(negotiation_started.elapsed());
            let provider = Arc::new(rustls::crypto::aws_lc_rs::default_provider());
            let verifier = Arc::new(crate::rdp::FingerprintVerifier::new(provider.clone()));
            let mut tls_config = rustls::ClientConfig::builder_with_provider(provider.clone())
                .with_safe_default_protocol_versions()?
                .dangerous()
                .with_custom_certificate_verifier(verifier.clone())
                .with_no_client_auth();
            tls_config.resumption = rustls::client::Resumption::disabled();
            let tls = TlsConnector::from(Arc::new(tls_config))
                .connect(
                    rustls::pki_types::ServerName::try_from(host.clone())?,
                    framed.into_inner_no_leftover(),
                )
                .await
                .context("RDP TLS 握手失败")?;
            let cert = tls
                .get_ref()
                .1
                .peer_certificates()
                .and_then(|c| c.first())
                .context("RDP 服务器未提供证书")?;
            let udp = match udp_peer {
                Some(peer) => Sideband::direct(peer, host.clone(), cert.clone())?,
                None => Sideband::default(),
            };
            let fingerprint = format!(
                "SHA256:{}",
                Sha256::digest(cert.as_ref())
                    .iter()
                    .map(|b| format!("{b:02X}"))
                    .collect::<Vec<_>>()
                    .join(":")
            );
            let cert =
                x509_cert::Certificate::from_der(cert.as_ref()).context("RDP 证书解析失败")?;
            let public_key = cert
                .tbs_certificate()
                .subject_public_key_info()
                .subject_public_key
                .as_bytes()
                .context("RDP 证书公钥无效")?
                .to_vec();
            let upgraded = ironrdp_tokio::mark_as_upgraded(upgrade, &mut connector);
            Ok::<_, anyhow::Error>((
                Pending {
                    connector,
                    upgraded,
                    framed: TokioFramed::new(tls),
                    public_key,
                    host,
                    port,
                    udp,
                    tracker: DesktopNetworkTracker::new(
                        if tcp_probe.is_some() {
                            TRANSPORT_TCP
                        } else {
                            TRANSPORT_TUNNEL
                        },
                        handshake_rtt,
                    ),
                    tcp_probe,
                },
                fingerprint,
                verifier.certificate_error(),
                clipboard,
            ))
        })
        .await
        .map_err(|_| anyhow!("RDP 服务连接超时"))?
        .map_err(|error| anyhow!("RDP 服务连接失败：{error:#}"))?;
    let id = reserve_session_id();
    let entry = Arc::new(Desktop::new(fingerprint.clone(), clipboard, Some(pending)));
    let weak = Arc::downgrade(&entry);
    SESSIONS.lock().await.insert(id, entry);
    tokio::spawn(async move {
        tokio::time::sleep(Duration::from_secs(180)).await;
        if let Some(entry) = weak.upgrade() {
            // Compete with authentication for the same one-shot handshake.
            if entry.take_handshake().await.is_some() {
                disconnect(id).await;
            }
        }
    });
    Ok(DesktopHandshake {
        session_id: id,
        fingerprint,
        certificate_error,
    })
}

async fn session(id: u32) -> Result<Arc<Desktop>> {
    SESSIONS
        .lock()
        .await
        .get(&id)
        .cloned()
        .context("RDP 会话已关闭")
}

#[cfg(test)]
pub(crate) async fn authenticate(
    id: u32,
    expected: String,
    username: String,
    password: String,
    domain: String,
    preferences: crate::rdp::ClientPreferences,
) -> Result<()> {
    authenticate_with_gpu(id, expected, username, password, domain, preferences, None).await
}

pub(crate) async fn authenticate_with_gpu(
    id: u32,
    expected: String,
    username: String,
    password: String,
    domain: String,
    preferences: crate::rdp::ClientPreferences,
    gpu_adapter_luid: Option<u64>,
) -> Result<()> {
    let entry = session(id).await?;
    if entry.fingerprint != expected {
        disconnect(id).await;
        bail!("RDP 证书未获信任，已拒绝认证");
    }
    let pending = entry
        .take_handshake()
        .await
        .context("RDP 会话已经认证或已关闭")?;
    let audio = SessionAudio::default();
    if preferences.audio_playback {
        audio.set_enabled(true);
        let _ = entry.audio.set(audio.clone());
    }
    let task = async {
        let Pending {
            mut connector,
            upgraded,
            mut framed,
            public_key,
            host,
            port,
            mut udp,
            tcp_probe,
            tracker,
        } = *pending;
        let display = DisplayControl::default();
        let graphics = GraphicsEvents::default();
        let cache = if let Some(config) = &preferences.bitmap_cache {
            crate::desktop_bitmap_cache::BitmapCache::open(
                config,
                &host,
                port,
                &entry.fingerprint,
                &domain,
                &username,
            )
            .await
        } else {
            None
        };
        connector.config.credentials = Credentials::UsernamePassword { username, password };
        connector.config.domain = (!domain.is_empty()).then_some(domain);
        preferences.apply_to(&mut connector.config);
        crate::desktop_drive::attach(&mut connector, &preferences.rdp_drive_mappings)?;
        let ingress = GraphicsChannel::default();
        let mut pipeline = graphics_pipeline(graphics.clone(), preferences.h264_hardware_decoding)
            .with_deferred_frame_acks()
            .with_direct_output()
            .with_opaque_surface_base();
        if let Some(cache) = cache {
            pipeline = pipeline.with_persistent_cache(Box::new(cache));
        }
        attach_gpu_compositor(
            &mut pipeline,
            gpu_adapter_luid,
            preferences.h264_hardware_decoding,
        );
        attach_dynamic_channels(&mut connector, &display, ingress.clone(), &audio);
        let decode = GraphicsDecode::new(
            ingress,
            pipeline,
            std::env::var_os("PAGASHELL_RDP_ASYNC_DECODE").as_deref() != Some("0".as_ref()),
        );
        let result = crate::rdp_connection::finalize(
            upgraded,
            connector,
            &mut framed,
            host,
            public_key,
            &mut udp,
        )
        .await?;
        Ok::<_, anyhow::Error>((
            framed,
            SessionChannels {
                result,
                display,
                audio,
                graphics,
                decode,
                udp,
                tcp_probe,
                tracker,
                quality_mode: entry.quality_mode.subscribe(),
            },
        ))
    };
    let result = tokio::select! { biased;
        _ = entry.cancel.cancelled() => Err(anyhow!("连接已取消")),
        result = task => result,
    };
    let (framed, channels) = match result {
        Ok(value) => value,
        Err(error) => {
            disconnect(id).await;
            return Err(error);
        }
    };
    let startup = entry
        .startup
        .lock()
        .await
        .take()
        .context("RDP 会话已关闭")?;
    start_session(entry.clone(), run(entry, framed, startup, channels));
    Ok(())
}

pub(crate) async fn network_stats(id: u32) -> Result<DesktopNetworkStats> {
    let entry = session(id).await?;
    let stats = *entry.network_stats.borrow();
    Ok(stats)
}

pub(crate) async fn set_audio_playback(id: u32, enabled: bool) -> Result<()> {
    let entry = session(id).await?;
    let audio = entry
        .audio
        .get()
        .context("更改 RDP 声音重定向需要重新连接")?;
    audio.set_enabled(enabled);
    Ok(())
}

pub(crate) async fn set_quality_mode(id: u32, mode: u8) -> Result<()> {
    if mode > QUALITY_MODE_LOW {
        bail!("无效的 RDP 画质模式");
    }
    let entry = session(id).await?;
    entry.quality_mode.send_replace(mode);
    Ok(())
}

pub(crate) async fn disable_gpu(id: u32) {
    if let Ok(entry) = session(id).await {
        entry.gpu_disable.cancel();
    }
}

fn start_session(
    entry: Arc<Desktop>,
    session: impl std::future::Future<Output = Result<()>> + Send + 'static,
) {
    tokio::spawn(async move {
        // The failed future is discarded. Never resume a panicking decoder.
        let reason = match std::panic::AssertUnwindSafe(session).catch_unwind().await {
            Ok(Err(error)) => format!("RDP 会话运行失败：{error:#}").replace('\n', " "),
            Ok(Ok(())) => "远程桌面已断开，请重新连接".into(),
            // Do not expose panic payloads, which may contain arbitrary data.
            Err(_) => "RDP 会话处理异常，请重新连接".into(),
        };
        if let Some(audio) = entry.audio.get() {
            audio.set_enabled(false);
        }
        entry.clipboard.cancel();
        entry.finished.send_replace(Some(reason));
    });
}

async fn session_end(entry: &Desktop) -> anyhow::Error {
    let mut finished = entry.finished.subscribe();
    tokio::select! {
        biased;
        _ = entry.cancel.cancelled() => anyhow!("RDP 会话已关闭"),
        result = finished.wait_for(Option::is_some) => match result {
            Ok(reason) => anyhow!(reason.as_ref().unwrap().clone()),
            Err(_) => anyhow!("远程桌面已断开，请重新连接"),
        }
    }
}

pub(crate) async fn frame_stream_end(id: u32) -> anyhow::Error {
    match session(id).await {
        Ok(entry) => session_end(&entry).await,
        Err(error) => error,
    }
}

async fn request<T, R>(
    entry: &Desktop,
    queue: &mpsc::Sender<T>,
    timeout: Duration,
    build: impl FnOnce(oneshot::Sender<R>) -> T,
) -> Result<Option<R>> {
    let (reply, receiver) = oneshot::channel();
    let wait = async {
        queue.send(build(reply)).await.ok()?;
        receiver.await.ok()
    };
    tokio::select! {
        biased;
        error = session_end(entry) => Err(error),
        result = tokio::time::timeout(timeout, wait) => match result {
            Ok(Some(value)) => Ok(Some(value)),
            // Channels can close just before their worker reports the reason.
            Ok(None) => Err(session_end(entry).await),
            Err(_) => Ok(None),
        },
    }
}

pub(crate) async fn frame_delivery(
    id: u32,
    after: u32,
    mode: SnapshotMode,
    destination: Option<Box<dyn crate::desktop_frame::FrameDestination>>,
) -> Result<Option<FrameDelivery>> {
    let entry = session(id).await?;
    request(&entry, &entry.frames, Duration::from_millis(500), |reply| {
        FrameRequest {
            after,
            mode,
            destination,
            reply,
        }
    })
    .await
}

#[cfg(test)]
pub(crate) async fn frame(id: u32, after: u32) -> Result<Option<DesktopFrame>> {
    Ok(frame_delivery(id, after, SnapshotMode::FlutterAtlas, None)
        .await?
        .map(|delivery| delivery.frame))
}

pub(crate) async fn resize(id: u32, width: u16, height: u16) -> Result<bool> {
    DisplayControl::validate_size(width, height)?;
    let entry = session(id).await?;
    request(&entry, &entry.resizes, Duration::from_secs(8), |reply| {
        ResizeRequest {
            width,
            height,
            reply,
        }
    })
    .await?
    .context("RDP 分辨率调整超时，请重试")?
}

pub(crate) async fn input(
    id: u32,
    kind: u8,
    code: u16,
    flags: u16,
    x: u16,
    y: u16,
    text: String,
) -> Result<()> {
    let events = input_events(kind, code, flags, x, y, text)?;
    send_inputs(id, events).await
}

pub(crate) async fn input_batch(id: u32, events: Vec<DesktopInputEvent>) -> Result<()> {
    if events.is_empty() || events.len() > 32 {
        bail!("无效的 RDP 输入");
    }
    let events = events
        .into_iter()
        .map(|event| input_event(event.pointer, event.code, event.flags, event.x, event.y))
        .collect::<Result<Vec<_>>>()?;
    send_inputs(id, events).await
}

async fn send_inputs(id: u32, events: Vec<FastPathInputEvent>) -> Result<()> {
    let entry = session(id).await?;
    // Never drop a key/button release. Backpressure is bounded by a timeout.
    tokio::select! {
        biased;
        error = session_end(&entry) => Err(error),
        result = tokio::time::timeout(Duration::from_secs(2), entry.commands.send(events)) => {
            match result.context("RDP 输入队列超时")? {
                Ok(()) => Ok(()),
                Err(_) => Err(session_end(&entry).await),
            }
        }
    }
}
fn input_events(
    kind: u8,
    code: u16,
    flags: u16,
    x: u16,
    y: u16,
    text: String,
) -> Result<Vec<FastPathInputEvent>> {
    Ok(match kind {
        0 | 1 => vec![input_event(kind == 1, code, flags, x, y)?],
        2 => {
            if text.len() > 8192 {
                bail!("RDP 文本过长");
            }
            let mut input = text.encode_utf16().peekable();
            let mut events = Vec::with_capacity(text.len() * 2);
            while let Some(c) = input.next() {
                if c == u16::from(b'\r') && input.peek() == Some(&u16::from(b'\n')) {
                    input.next();
                }
                match c {
                    0x09 | 0x0a | 0x0d => {
                        let scan = if c == 0x09 { 0x0f } else { 0x1c };
                        events.extend([
                            FastPathInputEvent::KeyboardEvent(KeyboardFlags::empty(), scan),
                            FastPathInputEvent::KeyboardEvent(KeyboardFlags::RELEASE, scan),
                        ]);
                    }
                    _ => events.extend([
                        FastPathInputEvent::UnicodeKeyboardEvent(KeyboardFlags::empty(), c),
                        FastPathInputEvent::UnicodeKeyboardEvent(KeyboardFlags::RELEASE, c),
                    ]),
                }
            }
            events
        }
        3 => vec![FastPathInputEvent::SyncEvent(
            u8::try_from(flags)
                .ok()
                .and_then(SynchronizeFlags::from_bits)
                .context("无效的 RDP 锁定键状态")?,
        )],
        _ => bail!("无效的 RDP 输入"),
    })
}

fn input_event(pointer: bool, code: u16, flags: u16, x: u16, y: u16) -> Result<FastPathInputEvent> {
    if !pointer {
        if code > 255 || flags & !7 != 0 {
            bail!("无效的 RDP 按键");
        }
        return Ok(FastPathInputEvent::KeyboardEvent(
            KeyboardFlags::from_bits_retain(flags as u8),
            code as u8,
        ));
    }
    let flags = PointerFlags::from_bits(flags).context("无效的 RDP 鼠标事件")?;
    let wheel = code.min(255) as i16;
    Ok(FastPathInputEvent::MouseEvent(MousePdu {
        x_position: x,
        y_position: y,
        flags,
        number_of_wheel_rotation_units: if flags.contains(PointerFlags::WHEEL_NEGATIVE) {
            -wheel
        } else {
            wheel
        },
    }))
}
pub(crate) async fn disconnect(id: u32) {
    let entry = SESSIONS.lock().await.remove(&id);
    if let Some(entry) = entry {
        entry.cancel.cancel();
        entry.clipboard.cancel();
        entry.startup.lock().await.take();
    }
}

pub(crate) async fn disconnect_worker(id: u32) {
    let Ok(entry) = session(id).await else {
        return;
    };
    let active = entry.startup.lock().await.is_none();
    let mut finished = entry.finished.subscribe();
    disconnect(id).await;
    if active {
        // Allow the active loop to send its held-key/button releases.
        let _ = tokio::time::timeout(
            Duration::from_millis(650),
            finished.wait_for(Option::is_some),
        )
        .await;
        crate::desktop_bitmap_cache::finish_writes().await;
    }
}

pub(crate) async fn probe(id: u32) -> Result<()> {
    let entry = session(id).await?;
    let barrier = entry.clipboard.barrier()?;
    tokio::select! {
        biased;
        error = session_end(&entry) => Err(error),
        result = barrier => result.context("RDP 会话已结束"),
    }
}

pub(crate) async fn clipboard_active(id: u32, active: bool, directory: String) -> Result<()> {
    session(id).await?.clipboard.active(active, directory).await
}

pub(crate) async fn clipboard_update(
    id: u32,
    text: Option<String>,
    files: Vec<String>,
) -> Result<()> {
    let entry = session(id).await?;
    tokio::select! {
        error = session_end(&entry) => Err(error),
        result = entry.clipboard.update(text, files) => result,
    }
}

pub(crate) async fn clipboard_event(
    id: u32,
    after: u32,
) -> Result<Option<crate::api::desktop::DesktopClipboardEvent>> {
    let entry = session(id).await?;
    tokio::select! {
        error = session_end(&entry) => Err(error),
        result = entry.clipboard.next(after) => Ok(result),
    }
}

pub(crate) async fn clipboard_cancel(id: u32) -> Result<()> {
    session(id).await?.clipboard.cancel();
    Ok(())
}

pub(crate) async fn clipboard_request(id: u32, offer_id: u32, file_list_only: bool) -> Result<()> {
    session(id)
        .await?
        .clipboard
        .request(offer_id, file_list_only)
}

async fn run(
    entry: Arc<Desktop>,
    framed: Framed,
    startup: Startup,
    channels: SessionChannels,
) -> Result<()> {
    #[cfg(windows)]
    let _timer = RdpTimerResolution::new();
    let (reader, writer) = split_tokio_framed(framed);
    let reader = PacketReader::spawn(reader);
    let writer = Arc::new(Mutex::new(writer));
    let input_stop = entry.cancel.child_token();
    let stop_input = input_stop.clone().drop_guard();
    let mut input = tokio::spawn(crate::desktop_input::write_to_peer(
        Arc::clone(&writer),
        startup.commands,
        input_stop,
        TIMEOUT,
    ));
    tokio::select! {
        result = run_stage(&entry, reader, &writer, startup.requests, startup.resizes, channels) => {
            drop(stop_input);
            if tokio::time::timeout(Duration::from_millis(750), &mut input).await.is_err() {
                input.abort();
            }
            result
        }
        result = &mut input => result.context("RDP 输入任务异常退出")?,
    }
}

fn attach_gpu_compositor(
    gfx: &mut GraphicsPipelineClient,
    gpu_adapter_luid: Option<u64>,
    h264_hardware_decoding: bool,
) {
    #[cfg(not(windows))]
    let _ = h264_hardware_decoding;
    let Some(luid) = gpu_adapter_luid else {
        return;
    };
    #[cfg(target_os = "macos")]
    {
        let _ = luid;
        if let Some(compositor) = ironrdp_egfx_native::MetalGpuCompositor::new() {
            gfx.set_gpu_compositor(Some(Box::new(compositor)));
            tracing::debug!("Enabled Metal GPU-direct EGFX compositor");
        }
    }
    #[cfg(windows)]
    {
        match ironrdp_egfx_native::D3D11GpuCompositor::new(Some(luid)) {
            Ok(compositor) => {
                let opener = compositor.decoder_opener();
                gfx.set_gpu_compositor(Some(Box::new(compositor)));
                if h264_hardware_decoding {
                    let shared = OpenH264Decoder::new().ok().map(|software| {
                        let opener = opener.clone();
                        Box::new(crate::desktop_h264::NativeFallback::new(
                            software,
                            move || opener.open(ironrdp_egfx_native::YuvMatrix::Bt709Full),
                        )) as Box<dyn H264Decoder>
                    });
                    let factory_opener = opener;
                    let factory: ironrdp_egfx::decode::DecoderFactory = Box::new(move || {
                        let software = OpenH264Decoder::new().ok()?;
                        let opener = factory_opener.clone();
                        Some(Box::new(crate::desktop_h264::NativeFallback::new(
                            software,
                            move || opener.open(ironrdp_egfx_native::YuvMatrix::Bt709Full),
                        )) as Box<dyn H264Decoder>)
                    });
                    gfx.set_h264_decoder(shared, Some(factory));
                }
                tracing::debug!(luid, "Enabled D3D11 GPU-direct EGFX compositor");
            }
            Err(error) => {
                tracing::debug!(%error, luid, "D3D11 GPU-direct EGFX compositor unavailable; using CPU path");
            }
        }
    }
    #[cfg(not(any(target_os = "macos", windows)))]
    {
        let _ = (luid, gfx);
    }
}

async fn flush_egfx_acks(
    stage: &mut ActiveStage,
    writer: &Mutex<Writer>,
    udp: &Sideband,
    flow: &mut FrameFlow,
) -> Result<()> {
    if let Some(batch) = flow.take_ready(Instant::now(), true)? {
        send_dvc(stage, writer, udp, batch, false)
            .await
            .context("RDP 帧确认发送失败")?;
    }
    Ok(())
}

#[allow(clippy::too_many_arguments)]
async fn request_gpu_fallback(
    stage: &mut ActiveStage,
    gfx: &mut GraphicsPipelineClient,
    writer: &Mutex<Writer>,
    udp: &Sideband,
    flow: &mut FrameFlow,
    encoder: &mut FrameEncoder,
    recovery: &mut RedrawRecovery,
    image: &ironrdp::session::image::DecodedImage,
) -> Result<bool> {
    // Client-initiated CAPS_ADVERTISE restarts the decoded frame count.
    flush_egfx_acks(stage, writer, udp, flow).await?;
    gfx.set_gpu_compositor(None);
    let reset_batch = if let Some(id) = graphics_channel_id(stage) {
        gfx.request_protocol_reset()
            .map(|pdu| graphics_batch(id, vec![Box::new(pdu)]))
            .transpose()?
    } else {
        None
    };
    let sent_reset = reset_batch.is_some();
    if let Some(batch) = reset_batch {
        send_dvc(stage, writer, udp, batch, false)
            .await
            .context("RDP GPU 回退重置发送失败")?;
    } else {
        recovery.schedule();
    }
    encoder.invalidate(image.width(), image.height());
    Ok(sent_reset)
}

fn graphics_channel_id(stage: &ActiveStage) -> Option<u32> {
    stage
        .get_dvc::<GraphicsChannel>()
        .map(|channel| channel.channel_id())
}

fn graphics_batch(channel: u32, replies: Vec<DvcMessage>) -> Result<DvcMessageBatch> {
    let messages =
        ironrdp::dvc::encode_dvc_messages(channel, replies, ironrdp::svc::ChannelFlags::empty())?;
    Ok(DvcMessageBatch::try_new(channel, messages)?)
}

#[cfg(windows)]
struct RdpTimerResolution(bool);

#[cfg(windows)]
impl RdpTimerResolution {
    fn new() -> Self {
        Self(unsafe { windows_sys::Win32::Media::timeBeginPeriod(1) } == 0)
    }
}

#[cfg(windows)]
impl Drop for RdpTimerResolution {
    fn drop(&mut self) {
        if self.0 {
            unsafe { windows_sys::Win32::Media::timeEndPeriod(1) };
        }
    }
}

/// Legacy non-EGFX servers such as xrdp v0.9 (`RdpVersion::V5_PLUS`, no MCS
/// message channel, no EGFX) may complete `DeactivateAll` without repainting
/// after resize. Modern Windows RDP servers (RDP 8+ message channel, RDP 10+,
/// or EGFX) manage their own post-reactivation redraws and can fail when sent
/// a legacy `RefreshRectangle` immediately after `DeactivateAll` before EGFX
/// finishes resetting.
fn should_request_reactivation_refresh(
    server_rdp_version: ironrdp::pdu::gcc::RdpVersion,
    has_message_channel: bool,
    egfx_active: bool,
    refresh_rect_support: bool,
) -> bool {
    refresh_rect_support
        && !egfx_active
        && !has_message_channel
        && server_rdp_version.0 <= ironrdp::pdu::gcc::RdpVersion::V5_PLUS.0
}

fn recent_display_change(sent: Option<Instant>, now: Instant) -> bool {
    sent.is_some_and(|sent| now.duration_since(sent) < DISPLAY_CHANGE_WINDOW)
}

fn display_layout_changing(pending: bool, sent: Option<Instant>, now: Instant) -> bool {
    pending || recent_display_change(sent, now)
}

#[derive(Default)]
struct GraphicsTimeline {
    caps: Option<CapabilityVersion>,
    codec_ids: u16,
    last_layout: Option<(u16, u16, Instant)>,
    server_reset_at: Option<Instant>,
    redraw: Option<(RedrawMethod, Instant)>,
    client_reset: Option<(&'static str, Instant)>,
}

impl GraphicsTimeline {
    fn layout_sent_at(&self) -> Option<Instant> {
        self.last_layout.map(|(_, _, sent)| sent)
    }

    fn observe_wire(&mut self, gfx: &GraphicsPipelineClient) {
        if let Some(caps) = gfx.negotiated_capabilities() {
            self.caps = Some(caps.version());
            self.codec_ids = gfx.observed_codec_ids();
        }
    }

    fn summary(&self, now: Instant, (width, height): (u16, u16), drops: u64, udp: bool) -> String {
        let age = |when| now.saturating_duration_since(when).as_millis();
        let caps = self
            .caps
            .map_or_else(|| "none".into(), |cap| format!("0x{:08X}", cap.0));
        let codecs = if self.codec_ids == 0 {
            "none".into()
        } else {
            [
                (0, "Raw"),
                (3, "RemoteFX"),
                (8, "Clear"),
                (9, "Progressive"),
                (10, "Planar"),
                (11, "AVC420"),
                (12, "Alpha"),
                (14, "AVC444"),
                (15, "AVC444v2"),
            ]
            .into_iter()
            .filter_map(|(id, name)| (self.codec_ids & (1 << id) != 0).then_some(name))
            .collect::<Vec<_>>()
            .join("+")
        };
        let layout = self.last_layout.map_or_else(
            || "none".into(),
            |(w, h, sent)| format!("{w}x{h}@{}ms", age(sent)),
        );
        let reset = self
            .server_reset_at
            .map_or_else(|| "none".into(), |at| format!("{}ms", age(at)));
        let redraw = self.redraw.map_or_else(
            || "none".into(),
            |(method, at)| format!("{method:?}@{}ms", age(at)),
        );
        let client_reset = self.client_reset.map_or_else(
            || "none".into(),
            |(kind, at)| format!("{kind}@{}ms", age(at)),
        );
        format!("mode=Standard; caps={caps}; codecs={codecs}; size={width}x{height}; layout={layout}; reset={reset}; redraw={redraw}; client-reset={client_reset}; drops={drops}; udp={udp}")
    }
}

fn display_change_error(
    error: anyhow::Error,
    timeline: &GraphicsTimeline,
    now: Instant,
    size: (u16, u16),
    drops: u64,
    udp: bool,
) -> anyhow::Error {
    let Some(code) = error
        .downcast_ref::<ServerDisconnect>()
        .and_then(|reason| reason.graphics_error_code())
    else {
        return error;
    };
    let context = timeline.summary(now, size, drops, udp);
    let error = anyhow!("{error:#} [RDP-GFX {context}]");
    if recent_display_change(timeline.layout_sent_at(), now) {
        error.context(format!("RDP 调整分辨率后远端图形异常 (0x{code:08X})"))
    } else {
        error
    }
}

// Only defer writes to the leased image. ACKs and other session control
// remain live. After one 120 Hz interval a slow callback keeps the old Arc
// and the next writer gets a private copy instead of stalling the protocol.
#[derive(Default)]
pub(crate) struct ImageLease(Option<(Instant, oneshot::Receiver<()>)>);

impl ImageLease {
    #[cfg(any(target_os = "macos", target_os = "linux"))]
    pub(crate) fn begin(&mut self) -> oneshot::Sender<()> {
        let (release, released) = oneshot::channel();
        self.0 = Some((Instant::now() + Duration::from_millis(8), released));
        release
    }

    pub(crate) fn active(&self) -> bool {
        self.0.is_some()
    }

    pub(crate) fn snapshot(
        &mut self,
        encoder: &mut FrameEncoder,
        image: &Arc<ironrdp::session::image::DecodedImage>,
        after: u32,
        mode: SnapshotMode,
        mut destination: Option<Box<dyn crate::desktop_frame::FrameDestination>>,
    ) -> FrameDelivery {
        #[cfg(any(target_os = "macos", target_os = "linux"))]
        if mode == SnapshotMode::NativeBorrow && image.is_opaque_rgba() {
            return FrameDelivery {
                frame: encoder.snapshot_source(image.width(), image.height(), after),
                gpu: None,
                source: Some(crate::desktop_texture::Source::Rdp {
                    image: Arc::clone(image),
                    _release: self.begin(),
                }),
                published: false,
                need_space: None,
            };
        }
        let native = mode != SnapshotMode::FlutterAtlas;
        match encoder.snapshot_into(image, after, native, destination.as_mut()) {
            Ok((frame, published)) => FrameDelivery {
                frame,
                gpu: None,
                #[cfg(any(target_os = "macos", target_os = "linux"))]
                source: None,
                published,
                need_space: None,
            },
            Err(required) => FrameDelivery {
                frame: DesktopFrame {
                    sequence: after,
                    width: image.width(),
                    height: image.height(),
                    bitmap_width: 0,
                    bitmap_height: 0,
                    rgba: Vec::new(),
                    tiles: Vec::new(),
                    cursor: None,
                    texture_id: None,
                },
                gpu: None,
                #[cfg(any(target_os = "macos", target_os = "linux"))]
                source: None,
                published: false,
                need_space: Some(required),
            },
        }
    }

    pub(crate) async fn released(&mut self) {
        if let Some((until, released)) = &mut self.0 {
            let _ = tokio::time::timeout_at(*until, released).await;
            self.0 = None;
        }
    }
}

async fn run_stage(
    entry: &Desktop,
    mut reader: PacketReader,
    writer: &Mutex<Writer>,
    mut requests: mpsc::Receiver<FrameRequest>,
    mut resizes: mpsc::Receiver<ResizeRequest>,
    channels: SessionChannels,
) -> Result<()> {
    let SessionChannels {
        result,
        display,
        audio,
        graphics,
        mut decode,
        mut udp,
        tcp_probe,
        mut tracker,
        mut quality_mode,
    } = channels;
    let Desktop {
        cancel,
        gpu_disable,
        network_stats,
        clipboard,
        ..
    } = entry;
    let mut clipboard_commands = clipboard.receiver();
    let mut clipboard_tick = tokio::time::interval(Duration::from_secs(5));
    clipboard_tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
    let mut network_tick = tokio::time::interval_at(
        Instant::now() + Duration::from_secs(1),
        Duration::from_secs(1),
    );
    network_tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
    let mut published_first_frame = false;
    let soft_sync = result.multitransport_soft_sync();
    let server_rdp_version = result.server_rdp_version;
    let has_message_channel = result.message_channel_id.is_some();
    let mut egfx_used = false;
    let initial_network = result.network_characteristics;
    let activation_factory = result.activation_factory;
    let mut image = Arc::new(crate::rdp::new_image(result.desktop_size)?);
    let mut lease = ImageLease::default();
    let mut recovery = RedrawRecovery::new(RedrawMethod::select(
        result.refresh_rect_support,
        result.suppress_output_support,
    ));
    let mut stage = ActiveStageBuilder {
        static_channels: result.static_channels,
        user_channel_id: result.user_channel_id,
        io_channel_id: result.io_channel_id,
        message_channel_id: result.message_channel_id,
        share_id: result.share_id,
        compression_type: result.compression_type,
        enable_server_pointer: true,
        pointer_software_rendering: false,
    }
    .build();
    stage.set_drawing_orders(
        result
            .drawing_orders_color_depth
            .map(|color_depth| DrawingOrdersConfig { color_depth }),
    );
    if udp.transport.is_some() {
        stage.enable_reliable_udp_dvc_tunnel()?;
    }
    let transport_kind = if tcp_probe.is_some() {
        TRANSPORT_TCP
    } else {
        TRANSPORT_TUNNEL
    };
    if stage.reliable_udp_dvc_tunnel_in_use() {
        tracker.set_transport_kind(TRANSPORT_UDP);
    }
    if let Some(nc) = initial_network {
        tracker.observe_auto_detect(nc.base_rtt_ms, nc.average_rtt_ms, nc.bandwidth_kbps);
    }
    if let Some(sample) = tcp_probe.as_deref().and_then(TcpInfoSampler::latest) {
        tracker.observe_tcp_sample(sample);
    }
    network_stats.send_replace(tracker.snapshot());
    let mut encoder = FrameEncoder::new(image.width(), image.height());
    let mut availability = FrameAvailability::default();
    let mut waiting: VecDeque<FrameRequest> = VecDeque::new();
    let mut flow = FrameFlow::default();
    let diagnostics = crate::desktop_diagnostics::GraphicsDiagnostics::new();
    let mut pending_resize: Option<ResizeRequest> = None;
    let mut resize_deadline = Instant::now();
    let mut graphics_timeline = GraphicsTimeline::default();
    let mut pending_gpu_frame: Option<Box<dyn ironrdp_egfx::gpu::GpuPresentedFrame>> = None;
    let mut gpu_disabled = false;
    // A local GPU does not mean the server will negotiate EGFX. Legacy
    // bitmap updates must still be deliverable before/without that channel.
    let mut gpu_compositing = false;
    let mut gpu_base_delivered = false;
    let mut gpu_redraw_requested = false;
    let mut reactivation_pending = false;
    let mut graphics_resetting = false;
    let mut flow_channel = None;
    let mut udp_attempt: Option<(u32, UdpAttempt)> = None;
    let mut frame_decode_time = Duration::ZERO;
    loop {
        if cancel.is_cancelled() {
            break;
        }
        let now = Instant::now();
        let wire_channel = graphics_channel_id(&stage);
        if flow_channel != wire_channel {
            flow = FrameFlow::default();
            flow_channel = wire_channel;
        }
        // ACK promptly while the server applies a new layout.
        let immediate_ack = recent_display_change(graphics_timeline.layout_sent_at(), now);
        if let Some(batch) = flow.take_ready(now, immediate_ack)? {
            send_dvc(&mut stage, writer, &udp, batch, false)
                .await
                .context("RDP 帧确认发送失败")?;
        }
        let mut resize_ready_at = None;
        if let Some(request) = pending_resize.as_ref() {
            if request.reply.is_closed() {
                pending_resize = None;
            } else if !graphics_resetting && !reactivation_pending {
                match display.prepare_resize(&mut stage, request.width, request.height, now) {
                    PreparedResize::WaitingForCaps => {}
                    PreparedResize::WaitUntil(ready_at) => resize_ready_at = Some(ready_at),
                    PreparedResize::Ready(encoded) => {
                        let request = pending_resize.take().unwrap();
                        match encoded {
                            Ok(batch) => {
                                // Send ACKs already queued for the current layout
                                // before sending the new monitor layout.
                                flush_egfx_acks(&mut stage, writer, &udp, &mut flow).await?;
                                send_dvc(&mut stage, writer, &udp, batch, false)
                                    .await
                                    .context("RDP 分辨率请求发送失败")?;
                                graphics_timeline.last_layout =
                                    Some((request.width, request.height, Instant::now()));
                                let _ = request.reply.send(Ok(true));
                            }
                            Err(error) => {
                                let _ = request.reply.send(Err(error));
                            }
                        }
                    }
                }
            }
        }
        waiting.retain(|request| !request.reply.is_closed());
        let gpu_action = gpu_compositing.then(|| {
            waiting.front().map_or(GpuDeliveryAction::Wait, |request| {
                gpu_delivery_action(
                    gpu_base_delivered,
                    pending_gpu_frame.is_some(),
                    request.after,
                    request.mode != SnapshotMode::FlutterAtlas,
                    encoder.ready(request.after),
                )
            })
        });
        let need_cpu_fallback = matches!(gpu_action, Some(GpuDeliveryAction::FallbackToCpu));
        let waiting_for_gpu_fallback =
            !gpu_disabled && (gpu_disable.is_cancelled() || need_cpu_fallback);
        let leased = lease.active();
        let can_render = !leased
            && availability.ready
            && !graphics_resetting
            && !reactivation_pending
            && !waiting_for_gpu_fallback
            && waiting.front().is_some_and(|request| match gpu_action {
                Some(GpuDeliveryAction::PresentGpu | GpuDeliveryAction::CursorOnly) => true,
                Some(
                    GpuDeliveryAction::RequestGpuRedraw
                    | GpuDeliveryAction::FallbackToCpu
                    | GpuDeliveryAction::Wait,
                ) => false,
                None => encoder.ready(request.after),
            });
        let mut transitions = 0;
        let mut gpu_failed = false;
        let mut decoded_gpu_frame = None;
        let mut decoded_damage = Vec::new();
        let ack_deadline = flow.deadline();
        // Defer recovery redraws while the server applies a new layout.
        let layout_changing = display_layout_changing(
            pending_resize.is_some(),
            graphics_timeline.layout_sent_at(),
            Instant::now(),
        );
        let decoding = decode.start_next();
        let decoder_idle = !decoding && decode.idle();
        if matches!(gpu_action, Some(GpuDeliveryAction::RequestGpuRedraw))
            && !gpu_redraw_requested
            && !graphics_resetting
            && !reactivation_pending
        {
            if recovery.method.is_some() {
                recovery.schedule();
                gpu_redraw_requested = true;
            } else if decoder_idle {
                if let Some(id) = graphics_channel_id(&stage) {
                    flush_egfx_acks(&mut stage, writer, &udp, &mut flow).await?;
                    if let Some(pdu) = decode.client_mut().request_protocol_reset() {
                        let batch = graphics_batch(id, vec![Box::new(pdu)])?;
                        send_dvc(&mut stage, writer, &udp, batch, false)
                            .await
                            .context("RDP GPU 画面重绘重置发送失败")?;
                        graphics_timeline.client_reset = Some(("gpu_redraw", Instant::now()));
                        graphics_resetting = true;
                        pending_gpu_frame = None;
                        gpu_base_delivered = false;
                        availability.ready = false;
                        encoder.invalidate(image.width(), image.height());
                    }
                }
                gpu_redraw_requested = true;
            }
        }
        let can_read =
            !leased && !reactivation_pending && !waiting_for_gpu_fallback && decode.can_read();
        let outputs = tokio::select! {
                _ = cancel.cancelled() => break,
                _ = lease.released(), if leased => continue,
                transport = async { udp_attempt.as_mut().unwrap().1.as_mut().await }, if udp_attempt.is_some() => {
                    let (id, _) = udp_attempt.take().unwrap();
                    udp.transport = transport;
                    let outcome = if udp.transport.is_some() {
                        connector::MultitransportResult::Success
                    } else {
                        crate::desktop_udp::refused()
                    };
                    reply_multitransport(&mut stage, writer, id, soft_sync, outcome).await?;
                    if udp.transport.is_some() {
                        stage.enable_reliable_udp_dvc_tunnel()?;
                    }
                    continue;
                }
                _ = async {
                    if !need_cpu_fallback { gpu_disable.cancelled().await; }
                }, if !gpu_disabled && decoder_idle => {
                    gpu_disabled = true;
                    gpu_compositing = false;
                    pending_gpu_frame = None;
                    availability.ready = false;
                    gpu_redraw_requested = false;
                    if request_gpu_fallback(&mut stage, decode.client_mut(), writer, &udp, &mut flow, &mut encoder, &mut recovery, &image).await? {
                        graphics_timeline.client_reset = Some(("gpu", Instant::now()));
                        graphics_resetting = true;
                    }
                    continue;
                }
                command = clipboard_commands.recv() => {
                    match command {
                        Some(ClipboardCommand::Protocol(message)) => clipboard.process(&mut stage, message),
                        Some(ClipboardCommand::Publish(local)) => clipboard.publish(&mut stage, local),
                        Some(ClipboardCommand::DescribeFiles(offer_id)) => clipboard.describe_files(&mut stage, offer_id),
                        Some(ClipboardCommand::Request(offer_id)) => clipboard.request_paste(&mut stage, offer_id),
                        Some(ClipboardCommand::Barrier(reply)) => { let _ = reply.send(()); continue; }
                        None => break,
                    }
                }
                _ = clipboard_tick.tick() => clipboard.timeouts(&mut stage),
                _ = quality_mode.changed() => {
                    let mode = *quality_mode.borrow_and_update();
                    let outcome = tracker.set_quality_mode(mode);
                    flow.set_config(outcome.flow_config);
                    network_stats.send_replace(outcome.stats);
                    continue;
                }
                _ = network_tick.tick() => {
                    let now = Instant::now();
                    tracker.set_transport_kind(if stage.reliable_udp_dvc_tunnel_in_use() {
                        TRANSPORT_UDP
                    } else {
                        transport_kind
                    });
                    if let Some(sample) = tcp_probe.as_deref().and_then(TcpInfoSampler::latest) {
                        tracker.observe_tcp_sample(sample);
                    }
                    if let Some(udp_stats) = udp.stats() {
                        if udp.stalled(udp_stats, now, decode.can_read()) {
                            if stage.reliable_udp_dvc_tunnel_in_use() {
                                bail!("RDP UDP 通道已断开，请重新连接");
                            }
                            udp.transport = None;
                            stage.disable_reliable_udp_dvc_tunnel()?;
                        }
                        tracker.observe_udp_stats(udp_stats);
                    }
                    tracker.observe_egfx_drops(recovery.egfx_drops);
                    // Link changes affect pacing. Restarting EGFX for a quality
                    // change can make some servers disconnect with 0x112E/0x112F.
                    let outcome = tracker.tick(now, flow.pending_count());
                    flow.set_config(outcome.flow_config);
                    network_stats.send_replace(outcome.stats);
                    continue;
                }
                request = resizes.recv(), if pending_resize.is_none() => {
                    let Some(request) = request else { break; };
                    pending_resize = Some(request);
                    resize_deadline = Instant::now() + Duration::from_secs(3);
                    continue;
                }
                _ = async { tokio::time::sleep_until(resize_ready_at.unwrap()).await }, if resize_ready_at.is_some() => continue,
                _ = tokio::time::sleep_until(resize_deadline), if pending_resize.is_some() && resize_ready_at.is_none() => {
                    let request = pending_resize.take().unwrap();
                    let _ = request.reply.send(Ok(false));
                    continue;
                }
                _ = std::future::ready(()), if can_render => {
                    let request = waiting.pop_front().unwrap();
                    if !request.reply.is_closed() {
                        let delivery = if let Some(gpu_frame) = pending_gpu_frame.take() {
                            let frame = encoder.snapshot_gpu(
                                gpu_frame.width(),
                                gpu_frame.height(),
                                request.after,
                            );
                            FrameDelivery {
                                frame,
                                gpu: Some(gpu_frame),
                                #[cfg(any(target_os = "macos", target_os = "linux"))]
                                source: None,
                                published: false,
                                need_space: None,
                            }
                        } else if gpu_compositing {
                            // A cursor-only frame can still use the already-populated
                            // native texture. Restarted (`after == 0`) or non-native
                            // requests are routed through redraw or CPU fallback above.
                            FrameDelivery {
                                frame: encoder.snapshot_gpu(image.width(), image.height(), request.after),
                                gpu: None,
                                #[cfg(any(target_os = "macos", target_os = "linux"))]
                                source: None,
                                published: false,
                                need_space: None,
                            }
                        } else {
                            lease.snapshot(
                                &mut encoder,
                                &image,
                                request.after,
                                request.mode,
                                request.destination,
                            )
                        };
                        let sequence = delivery.frame.sequence;
                        let delivered_gpu = delivery.gpu.is_some();
                        let need_space = delivery.need_space.is_some();
                        if request.reply.send(delivery).is_ok() && !need_space {
                            gpu_base_delivered |= delivered_gpu;
                            if delivered_gpu {
                                gpu_redraw_requested = false;
                            }
                            flow.delivered(sequence);
                            tracker.record_frame_delivered();
                            if !published_first_frame {
                                published_first_frame = true;
                                network_stats.send_replace(tracker.snapshot());
                            }
                        }
                    }
                    continue;
                }
                request = requests.recv(), if waiting.len() < 4 => {
                    let Some(request) = request else { return Ok(()); };
                    flow.consume(request.after);
                    waiting.push_back(request);
                    continue;
                }
                _ = async { tokio::time::sleep_until(ack_deadline.unwrap()).await }, if ack_deadline.is_some() => continue,
                _ = async { waiting.front_mut().unwrap().reply.closed().await }, if !waiting.is_empty() => continue,
                _ = tokio::time::sleep_until(recovery.next_at), if recovery.pending && !layout_changing => {
                    let method = recovery.method.expect("pending recovery has a supported method");
                    let redraw = stage.request_full_redraw(
                        image.width(), image.height(), method == RedrawMethod::RefreshRect,
                        method == RedrawMethod::OutputToggle,
                    ).context("RDP 无法请求重绘")?;
                    tokio::time::timeout(TIMEOUT, async {
                        let mut writer = writer.lock().await;
                        for frame in redraw {
                            writer.write_all(&frame).await?;
                        }
                        Ok::<_, std::io::Error>(())
                    }).await.context("RDP 重绘请求发送超时")?.context("RDP 重绘请求发送失败")?;
                    graphics_timeline.redraw = Some((method, Instant::now()));
                    recovery.sent();
                    continue;
                }
                _ = std::future::ready(()), if reactivation_pending && decoder_idle => {
                    vec![ActiveStageOutput::DeactivateAll]
                }
                result = decode.complete(), if decoding && !leased => {
                    let decoded = result?;
                    let gfx = decode.client_mut();
                    let was_gpu = gpu_compositing;
                    let composited = ironrdp::session::composite_graphics_pipeline(gfx, Arc::make_mut(&mut image))?;
                    transitions = graphics.take_transitions();
                    let current_channel = graphics_channel_id(&stage) == Some(decoded.channel);
                    gpu_compositing = current_channel && gfx.is_active() && gfx.has_gpu_compositor();
                    if transitions & GRAPHICS_CLOSED != 0 {
                        flow = FrameFlow::default();
                        frame_decode_time = Duration::ZERO;
                        pending_gpu_frame = None;
                        gpu_base_delivered = false;
                        gpu_redraw_requested = false;
                        if was_gpu {
                            availability.ready = false;
                            encoder.invalidate(image.width(), image.height());
                        }
                    }
                    let acks = gfx.take_frame_acks();
                    if current_channel {
                        frame_decode_time += decoded.elapsed;
                        if !acks.is_empty() {
                            crate::desktop_diagnostics::frame_timing(
                                "decode_ms",
                                std::mem::take(&mut frame_decode_time) / (acks.len() as u32),
                            );
                        }
                        if !decoded.replies.is_empty() {
                            let batch = graphics_batch(decoded.channel, decoded.replies)?;
                            send_dvc(&mut stage, writer, &udp, batch, false).await?;
                        }
                        flow.enqueue(decoded.channel, acks, decoded.started);
                        egfx_used = true;
                    }
                    graphics_timeline.observe_wire(gfx);
                    graphics_resetting = current_channel && gfx.negotiated_capabilities().is_some() && !gfx.is_active();
                    recovery.observe(transitions, false, gfx.dropped_updates());
                    if gfx.take_decoder_recovery_request() {
                        recovery.schedule();
                    }
                    gpu_failed = gfx.take_gpu_failed();
                    decoded_gpu_frame = gfx.take_gpu_frame().filter(|_| current_channel);
                    decoded_damage = composited.regions;
                    Vec::new()
                }
                packet = reader.read(), if can_read => {
                    let Packet { action, bytes, received_at } = packet.context("RDP 数据接收失败")?;
                    tracker.record_rx_bytes(bytes.len());
                    let outputs = diagnostics.process(|| stage.process(Arc::make_mut(&mut image), action, &bytes, received_at))?;
                    if stage.take_bitmap_recovery_request() {
                        recovery.schedule();
                    }
                    outputs
                }
                packet = udp.recv(), if can_read => {
                    let Some(message) = packet else {
                        if stage.reliable_udp_dvc_tunnel_in_use() {
                            bail!("RDP UDP 通道已断开，请重新连接");
                        }
                        udp.transport = None;
                        stage.disable_reliable_udp_dvc_tunnel()?;
                        tracker.set_transport_kind(transport_kind);
                        continue;
                    };
                    tracker.record_rx_bytes(message.data.len());
                    for (base_rtt, avg_rtt, bw) in message.sub_headers.iter()
                        .filter_map(crate::desktop_udp::network_characteristics)
                    {
                        tracker.observe_auto_detect(base_rtt, avg_rtt, bw);
                        network_stats.send_replace(tracker.snapshot());
                    }
                    // An RDPEMT datagram can carry only tunnel metadata.
                    if message.data.is_empty() {
                        continue;
                    }
                    let (batch, outputs) = diagnostics.process(|| {
                        stage.process_dvc_tunnel(Arc::make_mut(&mut image), SoftSyncTunnelType::RELIABLE_UDP, &message.data)
                    })?;
                    send_dvc(&mut stage, writer, &udp, batch, true).await?;
                    outputs
                }
        };
        // EGFX may resize independently of connection reactivation. Enforce the
        // same pixel budget as the initial framebuffer and Flutter consumer.
        crate::rdp::validate_desktop_size(image.width(), image.height())?;
        if transitions & GRAPHICS_RESET != 0 {
            graphics_timeline.server_reset_at = Some(Instant::now());
            pending_gpu_frame = None;
            gpu_base_delivered = false;
            gpu_redraw_requested = false;
            encoder.invalidate(image.width(), image.height());
        }
        if let Some(frame) = decoded_gpu_frame {
            pending_gpu_frame = Some(frame);
            gpu_redraw_requested = false;
        }
        if gpu_failed {
            gpu_disabled = true;
            gpu_compositing = false;
            pending_gpu_frame = None;
            gpu_redraw_requested = false;
            if request_gpu_fallback(
                &mut stage,
                decode.client_mut(),
                writer,
                &udp,
                &mut flow,
                &mut encoder,
                &mut recovery,
                &image,
            )
            .await?
            {
                graphics_timeline.client_reset = Some(("gpu", Instant::now()));
                graphics_resetting = true;
            }
            availability.ready = false;
            decoded_damage.clear();
        }
        // EGFX reports a bounding rectangle in GraphicsUpdate and preserves the
        // exact regions separately. Keep those regions separate through to Dart.
        let mut damage = stage.take_damage_regions();
        damage.append(&mut decoded_damage);
        let exact_damage = !damage.is_empty();
        let has_damage = pending_gpu_frame.is_some()
            || exact_damage
            || outputs
                .iter()
                .any(|output| matches!(output, ActiveStageOutput::GraphicsUpdate(_)));
        availability.update(transitions, has_damage);
        for rect in damage {
            encoder.damage(rect);
        }
        for output in outputs {
            match output {
                ActiveStageOutput::ResponseFrame(bytes) => tokio::time::timeout(TIMEOUT, async {
                    writer.lock().await.write_all(&bytes).await
                })
                .await
                .context("RDP 响应发送超时")?
                .context("RDP 响应发送失败")?,
                ActiveStageOutput::GraphicsUpdate(rect) if !exact_damage => encoder.damage(rect),
                ActiveStageOutput::PointerDefault | ActiveStageOutput::PointerHidden => {
                    encoder.cursor(DesktopCursor {
                        kind: if matches!(output, ActiveStageOutput::PointerHidden) {
                            1
                        } else {
                            0
                        },
                        width: 0,
                        height: 0,
                        hotspot_x: 0,
                        hotspot_y: 0,
                        rgba: Vec::new(),
                    });
                }
                ActiveStageOutput::PointerBitmap(pointer) => {
                    let mut rgba = pointer.bitmap_data.clone();
                    // Flutter's rgba8888 images use premultiplied alpha.
                    for pixel in rgba.as_chunks_mut::<4>().0 {
                        let alpha = u16::from(pixel[3]);
                        for channel in &mut pixel[..3] {
                            *channel = ((u16::from(*channel) * alpha + 127) / 255) as u8;
                        }
                    }
                    encoder.cursor(DesktopCursor {
                        kind: if pointer.width == 0 || pointer.height == 0 {
                            1
                        } else {
                            2
                        },
                        width: pointer.width,
                        height: pointer.height,
                        hotspot_x: pointer.hotspot_x,
                        hotspot_y: pointer.hotspot_y,
                        rgba,
                    });
                }
                ActiveStageOutput::Terminate(reason) => {
                    let Some(info) = stage.take_server_error_info() else {
                        bail!("RDP 服务器结束了会话：{reason}");
                    };
                    return Err(display_change_error(
                        ServerDisconnect(info).into(),
                        &graphics_timeline,
                        Instant::now(),
                        (image.width(), image.height()),
                        recovery.egfx_drops,
                        stage.reliable_udp_dvc_tunnel_in_use(),
                    ));
                }
                ActiveStageOutput::DeactivateAll => {
                    if !decode.idle() {
                        reactivation_pending = true;
                        continue;
                    }
                    reactivation_pending = false;
                    flush_egfx_acks(&mut stage, writer, &udp, &mut flow).await?;
                    let mut activation = activation_factory.create();
                    let io_channel_id = activation.io_channel_id();
                    let mut buf = WriteBuf::new();
                    tokio::time::timeout(TIMEOUT, async {
                        // Keep input out of the reactivation exchange.
                        let mut writer = writer.lock().await;
                        loop {
                            use connector::connection_activation::ConnectionActivationState;
                            let after_demand_active = matches!(
                                activation.connection_activation_state(),
                                ConnectionActivationState::ConnectionFinalization { .. }
                            );
                            let written = reader
                                .activation_step(
                                    &mut activation,
                                    &mut stage,
                                    io_channel_id,
                                    after_demand_active,
                                    &mut buf,
                                )
                                .await?;
                            if written.size().is_some() {
                                writer.write_all(buf.filled()).await?;
                            }
                            if let ConnectionActivationState::Finalized {
                                desktop_size,
                                drawing_orders_color_depth,
                                share_id,
                                enable_server_pointer,
                                static_channel_chunk_size,
                                refresh_rect_support,
                                suppress_output_support,
                                ..
                            } = activation.connection_activation_state()
                            {
                                image = Arc::new(crate::rdp::new_image(desktop_size)?);
                                if !stage.reactivate(
                                    activation.io_channel_id(),
                                    activation.user_channel_id(),
                                    share_id,
                                    enable_server_pointer,
                                    false, // Flutter draws the cursor independently.
                                    static_channel_chunk_size,
                                ) {
                                    bail!("RDP 通道重新激活失败");
                                }
                                stage.set_drawing_orders(
                                    drawing_orders_color_depth
                                        .map(|color_depth| DrawingOrdersConfig { color_depth }),
                                );
                                // Legacy non-EGFX servers such as xrdp v0.9 may need an explicit
                                // RefreshRectangle repaint once the resized framebuffer is active.
                                // Avoid SuppressOutput here because xrdp blocks DisplayControl
                                // resizes while client-requested output suppression is active, and
                                // skip RefreshRectangle on Windows RDP 8+/10+/EGFX sessions.
                                let egfx_active =
                                    egfx_used || graphics_channel_id(&stage).is_some();
                                if should_request_reactivation_refresh(
                                    server_rdp_version,
                                    has_message_channel,
                                    egfx_active,
                                    refresh_rect_support,
                                ) {
                                    for frame in stage
                                        .request_full_redraw(
                                            image.width(),
                                            image.height(),
                                            refresh_rect_support,
                                            false,
                                        )
                                        .context("RDP 重新激活后无法请求重绘")?
                                    {
                                        writer.write_all(&frame).await?;
                                    }
                                }
                                encoder.invalidate(image.width(), image.height());
                                pending_gpu_frame = None;
                                gpu_base_delivered = false;
                                gpu_redraw_requested = false;
                                availability = FrameAvailability::default();
                                recovery.method = RedrawMethod::select(
                                    refresh_rect_support,
                                    suppress_output_support,
                                );
                                recovery.pending = false;
                                break;
                            }
                        }
                        Ok::<_, anyhow::Error>(())
                    })
                    .await?
                    .map_err(|error| {
                        display_change_error(
                            error,
                            &graphics_timeline,
                            Instant::now(),
                            (image.width(), image.height()),
                            recovery.egfx_drops,
                            stage.reliable_udp_dvc_tunnel_in_use(),
                        )
                    })?;
                }
                ActiveStageOutput::PlaySound(_) => audio.bell(),
                ActiveStageOutput::MultitransportRequest(request) => {
                    let id = request.request_id;
                    if let Some(attempt) = udp.begin_connect(request, soft_sync) {
                        udp_attempt = Some((id, Box::pin(attempt)));
                    } else {
                        reply_multitransport(
                            &mut stage,
                            writer,
                            id,
                            soft_sync,
                            crate::desktop_udp::refused(),
                        )
                        .await?;
                    }
                }
                ActiveStageOutput::AutoDetect(
                    AutoDetectRequest::NetworkCharacteristicsResult {
                        base_rtt_ms,
                        bandwidth_kbps,
                        average_rtt_ms,
                        ..
                    },
                ) => {
                    tracker.observe_auto_detect(base_rtt_ms, average_rtt_ms, bandwidth_kbps);
                    network_stats.send_replace(tracker.snapshot());
                }
                _ => {}
            }
        }
    }
    Ok(())
}

async fn reply_multitransport(
    stage: &mut ActiveStage,
    writer: &Mutex<Writer>,
    id: u32,
    soft_sync: bool,
    outcome: connector::MultitransportResult,
) -> Result<()> {
    if let Some(response) = outcome.response_pdu(id, soft_sync) {
        let frame = stage.encode_multitransport_response(&response)?;
        tokio::time::timeout(TIMEOUT, async {
            writer.lock().await.write_all(&frame).await
        })
        .await
        .context("RDP 多通道应答超时")?
        .context("RDP 多通道应答失败")?;
    }
    Ok(())
}

async fn send_dvc(
    stage: &mut ActiveStage,
    writer: &Mutex<Writer>,
    udp: &Sideband,
    batch: DvcMessageBatch,
    from_udp: bool,
) -> Result<()> {
    if batch.messages().is_empty() {
        return Ok(());
    }
    let over_udp = from_udp
        || stage.dvc_tunnel_for_channel(batch.channel_id())
            == Some(SoftSyncTunnelType::RELIABLE_UDP);
    let messages = batch.into_messages();
    tokio::time::timeout(TIMEOUT, async {
        if over_udp {
            let transport = udp
                .transport
                .as_ref()
                .context("RDP UDP 通道已断开，请重新连接")?;
            for message in messages {
                transport
                    .send(message.encode_unframed_pdu()?)
                    .await
                    .context("RDP UDP 通道已断开，请重新连接")?;
            }
        } else {
            let bytes = stage.encode_dvc_messages(messages)?;
            writer.lock().await.write_all(&bytes).await?;
        }
        Ok::<_, anyhow::Error>(())
    })
    .await
    .context("RDP 虚拟通道发送超时")?
}

#[cfg(test)]
mod tests {
    use super::*;
    use ironrdp::core::{decode, encode_vec};
    use ironrdp::pdu::nego::{
        ConnectionConfirm, ConnectionRequest, ResponseFlags, SecurityProtocol,
    };
    use ironrdp::pdu::x224::X224;
    use tokio::io::AsyncReadExt;
    use tokio::net::TcpListener;

    #[test]
    fn egfx_advertises_supported_codecs_and_decodes_h264_to_output() {
        use ironrdp::dvc::DvcProcessor;
        use ironrdp::graphics::zgfx::wrap_uncompressed;
        use ironrdp::pdu::geometry::ExclusiveRectangle;
        use ironrdp_egfx::pdu::{
            encode_avc420_bitmap_stream, Avc420BitmapStream, Avc420Region, Avc444BitmapStream,
            CapabilitiesConfirmPdu, CapabilityVersion, Codec1Type, CreateSurfacePdu, Encoding,
            EndFramePdu, GfxPdu, MapSurfaceToOutputPdu, PixelFormat, ResetGraphicsPdu,
            WireToSurface1Pdu,
        };
        use openh264::encoder::Encoder;
        use openh264::formats::YUVBuffer;

        let graphics = GraphicsEvents::default();
        let mut client = graphics_pipeline(graphics.clone(), false);
        let mut availability = FrameAvailability::default();
        assert!(!availability.ready);
        let advertised = client.start(1).unwrap();
        let GfxPdu::CapabilitiesAdvertise(advertised) =
            decode::<GfxPdu>(&encode_vec(advertised[0].as_ref()).unwrap()).unwrap()
        else {
            panic!("expected graphics capabilities");
        };
        assert!(advertised
            .0
            .iter()
            .any(|caps| caps.version == CapabilityVersion::V10_7));
        let avc420 = advertised
            .0
            .iter()
            .find(|caps| caps.version == CapabilityVersion::V8_1)
            .expect("the server can still negotiate AVC420");

        // Exercise the actual bundled decoder with a locally generated IDR
        // frame, through the public ZGFX/DVC wire interface and compositor.
        // EGFX interprets the picture as full-range BT.709. Supply those
        // planes directly, independent of the encoder helper's RGB matrix.
        let mut planes = vec![119; 64 * 64];
        planes.extend([167; 32 * 32]);
        planes.extend([93; 32 * 32]);
        let yuv = YUVBuffer::from_vec(planes, 64, 64);
        let mut encoder = Encoder::new().unwrap();
        let h264 = encoder.encode(&yuv).unwrap().to_vec();
        let headers = [
            GfxPdu::CapabilitiesConfirm(CapabilitiesConfirmPdu(avc420.clone())),
            GfxPdu::ResetGraphics(ResetGraphicsPdu {
                width: 64,
                height: 64,
                monitors: vec![],
            }),
            GfxPdu::CreateSurface(CreateSurfacePdu {
                surface_id: 1,
                width: 64,
                height: 64,
                pixel_format: PixelFormat::XRgb,
            }),
            GfxPdu::MapSurfaceToOutput(MapSurfaceToOutputPdu {
                surface_id: 1,
                output_origin_x: 0,
                output_origin_y: 0,
            }),
            GfxPdu::EndFrame(EndFramePdu { frame_id: 6 }),
        ];
        let bytes: Vec<_> = headers
            .iter()
            .flat_map(|pdu| encode_vec(pdu).unwrap())
            .collect();
        client.process(1, &wrap_uncompressed(&bytes)).unwrap();
        assert_eq!(client.take_output_reset(), Some((64, 64)));
        let mapped = client.drain_output();
        assert!(!mapped.is_empty(), "mapping can dirty a blank surface");
        availability.update(graphics.take_transitions(), !mapped.is_empty());
        assert!(
            !availability.ready,
            "a mapped but empty surface must stay hidden"
        );

        let pdus = [
            GfxPdu::WireToSurface1(WireToSurface1Pdu {
                surface_id: 1,
                codec_id: Codec1Type::Avc420,
                pixel_format: PixelFormat::XRgb,
                destination_rectangle: ExclusiveRectangle {
                    left: 0,
                    top: 0,
                    right: 64,
                    bottom: 64,
                },
                bitmap_data: encode_avc420_bitmap_stream(
                    &[Avc420Region::full_frame(64, 64, 20)],
                    &h264,
                ),
            }),
            GfxPdu::EndFrame(EndFramePdu { frame_id: 7 }),
        ];
        let bytes: Vec<_> = pdus
            .iter()
            .flat_map(|pdu| encode_vec(pdu).unwrap())
            .collect();
        let responses = client.process(1, &wrap_uncompressed(&bytes)).unwrap();
        assert!(client.codec_capabilities().avc420);
        assert!(!client.codec_capabilities().avc444);
        assert_eq!(
            client.observed_codec_ids(),
            1 << u16::from(Codec1Type::Avc420)
        );
        let updates = client.drain_output();
        assert_eq!(updates.len(), 1);
        availability.update(graphics.take_transitions(), true);
        assert!(availability.ready);
        assert_eq!(updates[0].data.len(), 64 * 64 * 4);
        for pixel in updates[0].data.as_chunks::<4>().0 {
            for (actual, expected) in pixel.iter().zip([64, 128, 192, 255]) {
                assert!(actual.abs_diff(expected) <= 8, "unexpected pixel {pixel:?}");
            }
        }
        assert!(responses.iter().any(|response| matches!(
            decode::<GfxPdu>(&encode_vec(response.as_ref()).unwrap()).unwrap(),
            GfxPdu::FrameAcknowledge(ack) if ack.frame_id == 7
        )));

        // The updated block is in the bright right half. An origin crop would
        // instead paint the dark left half at the same destination.
        let mut planes = vec![24; 64 * 64];
        for row in planes.as_chunks_mut::<64>().0 {
            row[32..].fill(189);
        }
        planes.extend([128; 2 * 32 * 32]);
        let next = encoder
            .encode(&YUVBuffer::from_vec(planes, 64, 64))
            .unwrap()
            .to_vec();
        let region = Avc420Region::new(32, 16, 48, 32, 20, 100);
        send_egfx(
            &mut client,
            [
                GfxPdu::WireToSurface1(WireToSurface1Pdu {
                    surface_id: 1,
                    codec_id: Codec1Type::Avc420,
                    pixel_format: PixelFormat::XRgb,
                    destination_rectangle: region.to_rectangle(),
                    bitmap_data: encode_avc420_bitmap_stream(&[region], &next),
                }),
                GfxPdu::EndFrame(EndFramePdu { frame_id: 8 }),
            ],
        );
        let updates = client.drain_output();
        assert_eq!(updates.len(), 1);
        assert_eq!(
            updates[0].region,
            ExclusiveRectangle {
                left: 32,
                top: 16,
                right: 48,
                bottom: 32,
            }
        );
        assert_eq!(updates[0].data.len(), 16 * 16 * 4);
        assert!(updates[0].data.as_chunks::<4>().0.iter().all(|pixel| {
            pixel[..3].iter().all(|channel| channel.abs_diff(189) <= 8) && pixel[3] == 255
        }));

        client
            .process(1, &wrap_uncompressed(&encode_vec(&headers[1]).unwrap()))
            .unwrap();
        assert_eq!(client.take_output_reset(), Some((64, 64)));
        assert_eq!(client.observed_codec_ids(), 0);
        availability.update(graphics.take_transitions(), false);
        assert!(
            !availability.ready,
            "a same-size reset must hide the new base until painted"
        );

        // A server changes the output extent and starts a new H.264 stream
        // without renegotiating EGFX capabilities or its frame count.
        let resized = Encoder::new()
            .unwrap()
            .encode(&YUVBuffer::from_vec(vec![128; 96 * 64 * 3 / 2], 96, 64))
            .unwrap()
            .to_vec();
        let before_resize = client.total_frames_decoded();
        let responses = send_egfx(
            &mut client,
            [
                GfxPdu::ResetGraphics(ResetGraphicsPdu {
                    width: 96,
                    height: 64,
                    monitors: vec![],
                }),
                GfxPdu::CreateSurface(CreateSurfacePdu {
                    surface_id: 1,
                    width: 96,
                    height: 64,
                    pixel_format: PixelFormat::XRgb,
                }),
                headers[3].clone(),
                GfxPdu::WireToSurface1(WireToSurface1Pdu {
                    surface_id: 1,
                    codec_id: Codec1Type::Avc420,
                    pixel_format: PixelFormat::XRgb,
                    destination_rectangle: ExclusiveRectangle {
                        left: 0,
                        top: 0,
                        right: 96,
                        bottom: 64,
                    },
                    bitmap_data: encode_avc420_bitmap_stream(
                        &[Avc420Region::full_frame(96, 64, 20)],
                        &resized,
                    ),
                }),
                GfxPdu::EndFrame(EndFramePdu { frame_id: 9 }),
            ],
        );
        assert_eq!(client.take_output_reset(), Some((96, 64)));
        assert_eq!(
            client.observed_codec_ids(),
            1 << u16::from(Codec1Type::Avc420)
        );
        assert_eq!(client.drain_output()[0].data.len(), 96 * 64 * 4);
        assert_eq!(client.dropped_updates(), 0);
        assert!(responses.iter().any(|response| matches!(
            decode::<GfxPdu>(&encode_vec(response.as_ref()).unwrap()).unwrap(),
            GfxPdu::FrameAcknowledge(ack)
                if ack.frame_id == 9 && ack.total_frames_decoded == before_resize + 1
        )));

        // Negotiate V10.7 and exercise the actual decoder for both views of an
        // AVC444v2 update, rather than just testing the advertised flags.
        let mut avc444 = graphics_pipeline(GraphicsEvents::default(), false);
        let advertised = avc444.start(1).unwrap();
        let GfxPdu::CapabilitiesAdvertise(advertised) =
            decode::<GfxPdu>(&encode_vec(advertised[0].as_ref()).unwrap()).unwrap()
        else {
            panic!("expected standard graphics capabilities");
        };
        assert_eq!(advertised.0[0].version, CapabilityVersion::V10_7);
        send_egfx(
            &mut avc444,
            [
                GfxPdu::CapabilitiesConfirm(CapabilitiesConfirmPdu(advertised.0[0].clone())),
                headers[1].clone(),
                headers[2].clone(),
                headers[3].clone(),
                headers[4].clone(),
            ],
        );
        let _ = avc444.drain_output();
        let view = encode_avc420_bitmap_stream(&[Avc420Region::full_frame(64, 64, 20)], &h264);
        let stream1 = decode::<Avc420BitmapStream<'_>>(&view).unwrap();
        let bitmap_data = encode_vec(&Avc444BitmapStream {
            encoding: Encoding::LUMA_AND_CHROMA,
            stream1: stream1.clone(),
            stream2: Some(stream1),
        })
        .unwrap();
        send_egfx(
            &mut avc444,
            [
                GfxPdu::WireToSurface1(WireToSurface1Pdu {
                    surface_id: 1,
                    codec_id: Codec1Type::Avc444v2,
                    pixel_format: PixelFormat::XRgb,
                    destination_rectangle: ExclusiveRectangle {
                        left: 0,
                        top: 0,
                        right: 64,
                        bottom: 64,
                    },
                    bitmap_data,
                }),
                GfxPdu::EndFrame(EndFramePdu { frame_id: 7 }),
            ],
        );
        assert!(avc444.codec_capabilities().avc444);
        assert_eq!(avc444.dropped_updates(), 0);
        assert_eq!(avc444.drain_output()[0].data.len(), 64 * 64 * 4);

        let mut fallback = GraphicsPipelineClient::new(Box::<GraphicsEvents>::default(), None);
        let advertised = fallback.start(1).unwrap();
        let GfxPdu::CapabilitiesAdvertise(advertised) =
            decode::<GfxPdu>(&encode_vec(advertised[0].as_ref()).unwrap()).unwrap()
        else {
            panic!("expected fallback capabilities");
        };
        assert_eq!(advertised.0.len(), 1);
        assert_eq!(advertised.0[0].version, CapabilityVersion::V8);
    }

    fn send_egfx(
        client: &mut GraphicsPipelineClient,
        pdus: impl IntoIterator<Item = ironrdp_egfx::pdu::GfxPdu>,
    ) -> Vec<ironrdp::dvc::DvcMessage> {
        use ironrdp::dvc::DvcProcessor;
        use ironrdp::graphics::zgfx::wrap_uncompressed;
        let bytes: Vec<_> = pdus
            .into_iter()
            .flat_map(|pdu| encode_vec(&pdu).unwrap())
            .collect();
        client.process(1, &wrap_uncompressed(&bytes)).unwrap()
    }

    #[test]
    fn egfx_ack_reports_only_unprocessed_graphics_bytes() {
        use ironrdp_egfx::pdu::{EndFramePdu, GfxPdu, QueueDepth};
        let mut client = graphics_pipeline(GraphicsEvents::default(), false);
        let last = GfxPdu::EndFrame(EndFramePdu { frame_id: 2 });
        let pending = encode_vec(&last).unwrap().len() as u32;
        let replies = send_egfx(
            &mut client,
            [GfxPdu::EndFrame(EndFramePdu { frame_id: 1 }), last],
        );
        let acks: Vec<_> = replies
            .iter()
            .map(|pdu| {
                let GfxPdu::FrameAcknowledge(ack) =
                    decode::<GfxPdu>(&encode_vec(pdu.as_ref()).unwrap()).unwrap()
                else {
                    panic!("expected frame acknowledgement");
                };
                (ack.frame_id, ack.queue_depth)
            })
            .collect();
        assert_eq!(
            acks,
            [
                (1, QueueDepth::AvailableBytes(pending)),
                (2, QueueDepth::Unavailable)
            ]
        );
    }

    #[test]
    fn direct_egfx_commit_matches_buffered_output_for_scaled_and_clipped_surfaces() {
        use ironrdp::pdu::geometry::ExclusiveRectangle;
        use ironrdp::session::composite_graphics_pipeline;
        use ironrdp_egfx::pdu::{
            Codec1Type, CreateSurfacePdu, EndFramePdu, GfxPdu, MapSurfaceToOutputPdu,
            MapSurfaceToScaledOutputPdu, PixelFormat, ResetGraphicsPdu, WireToSurface1Pdu,
        };
        for mapped in [
            GfxPdu::MapSurfaceToOutput(MapSurfaceToOutputPdu {
                surface_id: 1,
                output_origin_x: 5,
                output_origin_y: 1,
            }),
            GfxPdu::MapSurfaceToScaledOutput(MapSurfaceToScaledOutputPdu {
                surface_id: 1,
                output_origin_x: 2,
                output_origin_y: 1,
                target_width: 6,
                target_height: 3,
            }),
        ] {
            let play = |mut client: GraphicsPipelineClient| {
                let mut image = crate::rdp::new_image(connector::DesktopSize {
                    width: 1,
                    height: 1,
                })
                .unwrap();
                send_egfx(
                    &mut client,
                    [
                        GfxPdu::ResetGraphics(ResetGraphicsPdu {
                            width: 6,
                            height: 3,
                            monitors: vec![],
                        }),
                        GfxPdu::CreateSurface(CreateSurfacePdu {
                            surface_id: 1,
                            width: 2,
                            height: 2,
                            pixel_format: PixelFormat::XRgb,
                        }),
                        mapped.clone(),
                        GfxPdu::WireToSurface1(WireToSurface1Pdu {
                            surface_id: 1,
                            codec_id: Codec1Type::Uncompressed,
                            pixel_format: PixelFormat::XRgb,
                            destination_rectangle: ExclusiveRectangle {
                                left: 0,
                                top: 0,
                                right: 2,
                                bottom: 2,
                            },
                            bitmap_data: [4, 8, 16, 0, 1, 2, 3, 0, 0, 32, 0, 0, 42, 2, 7, 0]
                                .to_vec(),
                        }),
                        GfxPdu::EndFrame(EndFramePdu { frame_id: 1 }),
                    ],
                );
                let update = composite_graphics_pipeline(&mut client, &mut image).unwrap();
                assert!(update.reset);
                assert_eq!((image.width(), image.height()), (6, 3));
                assert!(!update.regions.is_empty());
                assert!(image.data().contains(&16));
                (update.regions, image.data().to_vec())
            };
            assert_eq!(
                play(graphics_pipeline(GraphicsEvents::default(), false)),
                play(graphics_pipeline(GraphicsEvents::default(), false).with_direct_output())
            );
        }
    }

    #[test]
    fn desktop_output_stays_opaque_when_alpha_is_copied_from_a_cache_slot() {
        use ironrdp::pdu::geometry::ExclusiveRectangle;
        use ironrdp::session::composite_graphics_pipeline;
        use ironrdp_egfx::pdu::{
            Codec1Type, CreateSurfacePdu, EndFramePdu, GfxPdu, MapSurfaceToOutputPdu, PixelFormat,
            Point, ResetGraphicsPdu, SurfaceToCachePdu, WireToSurface1Pdu,
        };
        let mut client = graphics_pipeline(GraphicsEvents::default(), false)
            .with_direct_output()
            .with_opaque_surface_base();
        let rect = ExclusiveRectangle {
            left: 0,
            top: 0,
            right: 1,
            bottom: 1,
        };
        let create = |surface_id| {
            GfxPdu::CreateSurface(CreateSurfacePdu {
                surface_id,
                width: 2,
                height: 1,
                pixel_format: PixelFormat::ARgb,
            })
        };
        let wire = |codec_id, bitmap_data| {
            GfxPdu::WireToSurface1(WireToSurface1Pdu {
                surface_id: 1,
                codec_id,
                pixel_format: PixelFormat::ARgb,
                destination_rectangle: rect.clone(),
                bitmap_data,
            })
        };
        send_egfx(
            &mut client,
            [
                GfxPdu::ResetGraphics(ResetGraphicsPdu {
                    width: 2,
                    height: 1,
                    monitors: vec![],
                }),
                create(1),
                create(2),
                GfxPdu::MapSurfaceToOutput(MapSurfaceToOutputPdu {
                    surface_id: 2,
                    output_origin_x: 0,
                    output_origin_y: 0,
                }),
                wire(Codec1Type::Uncompressed, vec![7, 8, 9, 0]),
                wire(Codec1Type::Alpha, vec![0x4c, 0x41, 0, 0, 0x80]),
                GfxPdu::SurfaceToCache(SurfaceToCachePdu {
                    surface_id: 1,
                    cache_key: 1,
                    cache_slot: 1,
                    source_rectangle: rect.clone(),
                }),
                GfxPdu::CacheToSurface(CacheToSurfacePdu {
                    cache_slot: 1,
                    surface_id: 2,
                    destination_points: vec![Point { x: 1, y: 0 }],
                }),
                GfxPdu::EndFrame(EndFramePdu { frame_id: 1 }),
            ],
        );
        assert!(client.drain_buffered_output().is_empty());
        let mut image = crate::rdp::new_image(connector::DesktopSize {
            width: 2,
            height: 1,
        })
        .unwrap();
        composite_graphics_pipeline(&mut client, &mut image).unwrap();
        assert_eq!(image.data(), &[0, 0, 0, 255, 9, 8, 7, 255]);
        assert_eq!(
            FrameEncoder::new(2, 1).snapshot(&image, 0).rgba,
            image.data()
        );
    }

    #[test]
    fn keyboard_lock_sync_encodes_toggle_bits_without_simulated_keys() {
        let events = input_events(3, 0, 0x05, 0, 0, String::new()).unwrap();
        let frames = ironrdp::session::encode_fastpath_input(&events).unwrap();
        let packet = decode::<ironrdp::pdu::input::fast_path::FastPathInput>(&frames[0]).unwrap();
        assert_eq!(
            packet.input_events(),
            [FastPathInputEvent::SyncEvent(
                SynchronizeFlags::SCROLL_LOCK | SynchronizeFlags::CAPS_LOCK
            )]
        );
        assert!(input_events(3, 0, 0x80, 0, 0, String::new()).is_err());
    }

    #[test]
    fn egfx_clearcodec_and_glyph_hits_preserve_unpainted_pixels() {
        use ironrdp::pdu::codecs::clearcodec::{FLAG_GLYPH_HIT, FLAG_GLYPH_INDEX};
        use ironrdp::pdu::geometry::ExclusiveRectangle;
        use ironrdp_egfx::pdu::{
            Codec1Type, CreateSurfacePdu, EndFramePdu, GfxPdu, MapSurfaceToOutputPdu, PixelFormat,
            ResetGraphicsPdu, WireToSurface1Pdu,
        };
        let mut client = graphics_pipeline(GraphicsEvents::default(), false);
        let rect = ExclusiveRectangle {
            left: 1,
            top: 1,
            right: 3,
            bottom: 2,
        };
        let bitmap = |codec_id, bitmap_data| {
            GfxPdu::WireToSurface1(WireToSurface1Pdu {
                surface_id: 1,
                codec_id,
                pixel_format: PixelFormat::XRgb,
                destination_rectangle: rect.clone(),
                bitmap_data,
            })
        };
        let end = |frame_id| GfxPdu::EndFrame(EndFramePdu { frame_id });
        send_egfx(
            &mut client,
            [
                GfxPdu::ResetGraphics(ResetGraphicsPdu {
                    width: 4,
                    height: 2,
                    monitors: vec![],
                }),
                GfxPdu::CreateSurface(CreateSurfacePdu {
                    surface_id: 1,
                    width: 4,
                    height: 2,
                    pixel_format: PixelFormat::XRgb,
                }),
                GfxPdu::MapSurfaceToOutput(MapSurfaceToOutputPdu {
                    surface_id: 1,
                    output_origin_x: 0,
                    output_origin_y: 0,
                }),
                bitmap(Codec1Type::Uncompressed, [0, 192, 0, 0].repeat(2)),
                end(1),
            ],
        );
        let _ = client.drain_output();

        // No residual or bands. Raw subcodec paints only the second pixel black.
        let mut glyph = vec![FLAG_GLYPH_INDEX, 0, 1, 0];
        glyph.extend_from_slice(&[
            0, 0, 0, 0, 0, 0, 0, 0, 16, 0, 0, 0, 1, 0, 0, 0, 1, 0, 1, 0, 3, 0, 0, 0, 0, 0, 0, 0,
        ]);
        send_egfx(&mut client, [bitmap(Codec1Type::ClearCodec, glyph), end(2)]);
        let output = client.drain_output();
        assert_eq!(output.len(), 1);
        assert_eq!(output[0].data, [0, 192, 0, 255, 0, 0, 0, 255]);

        // The cache describes encoded colors, not the green background on the
        // first draw. A hit against blue should leave that blue intact.
        send_egfx(
            &mut client,
            [
                bitmap(Codec1Type::Uncompressed, [192, 0, 0, 0].repeat(2)),
                end(3),
            ],
        );
        let _ = client.drain_output();
        send_egfx(
            &mut client,
            [
                bitmap(
                    Codec1Type::ClearCodec,
                    vec![FLAG_GLYPH_INDEX | FLAG_GLYPH_HIT, 1, 1, 0],
                ),
                end(4),
            ],
        );
        assert_eq!(client.dropped_updates(), 0);
        assert_eq!(
            client.drain_output()[0].data,
            [0, 0, 192, 255, 0, 0, 0, 255]
        );
    }

    #[test]
    fn egfx_missing_cache_entry_is_counted_for_redraw() {
        use ironrdp_egfx::pdu::{CreateSurfacePdu, EndFramePdu, GfxPdu, PixelFormat, Point};
        let mut client = graphics_pipeline(GraphicsEvents::default(), false);
        send_egfx(
            &mut client,
            [
                GfxPdu::CreateSurface(CreateSurfacePdu {
                    surface_id: 1,
                    width: 1,
                    height: 1,
                    pixel_format: PixelFormat::XRgb,
                }),
                GfxPdu::CacheToSurface(CacheToSurfacePdu {
                    surface_id: 1,
                    cache_slot: 42,
                    destination_points: vec![Point { x: 0, y: 0 }],
                }),
                GfxPdu::EndFrame(EndFramePdu { frame_id: 1 }),
            ],
        );
        assert_eq!(client.dropped_updates(), 1);
        assert!(client.drain_output().is_empty());
        let mut recovery = RedrawRecovery::new(Some(RedrawMethod::RefreshRect));
        recovery.observe(0, false, client.dropped_updates());
        assert!(recovery.pending);
    }

    #[tokio::test(start_paused = true)]
    async fn redraw_recovery_coalesces_graphics_failures_and_respects_capabilities() {
        let mut unsupported = RedrawRecovery::new(None);
        unsupported.observe(0, true, 1);
        assert!(!unsupported.pending);

        let mut recovery = RedrawRecovery::new(Some(RedrawMethod::RefreshRect));
        recovery.observe(0, false, 1);
        assert!(recovery.pending && recovery.next_at <= Instant::now());
        recovery.sent();
        recovery.observe(0, false, 1);
        assert!(
            !recovery.pending,
            "an old drop must not cause repeated redraws"
        );
        recovery.observe(0, false, 2);
        recovery.observe(0, true, 3);
        assert!(recovery.pending && recovery.next_at > Instant::now());
        tokio::time::advance(REDRAW_INTERVAL).await;
        assert!(recovery.pending && recovery.next_at <= Instant::now());
        recovery.sent();
        assert!(!recovery.pending);
    }

    #[test]
    fn resized_egfx_drops_stale_redraws() {
        let mut recovery = RedrawRecovery::new(RedrawMethod::select(true, true));
        recovery.observe(0, false, 1);
        assert!(recovery.pending);
        recovery.observe(GRAPHICS_RESET, false, 1);
        recovery.observe(0, false, 1);
        assert!(!recovery.pending, "the old viewport's drop stays retired");
        recovery.observe(0, false, 2);
        assert!(recovery.pending, "new viewport drops can still be repaired");
    }

    #[test]
    fn windows_srl_streams_decode_without_trailing_zeros() {
        use ironrdp::graphics::srl::{decode_srl, SrlError};

        // Windows may omit both the terminator byte and trailing zero bits.
        assert_eq!(decode_srl(&[0x84], 5, 4).unwrap(), [3, 0, 0, 0, 0]);
        assert_eq!(decode_srl(&[], 4096, 4).unwrap(), vec![0; 4096]);
        assert_eq!(
            decode_srl(&[0x90], 1, 16),
            Err(SrlError::InvalidBitCount(16)),
        );
    }

    #[test]
    fn progressive_upgrade_applies_windows_srl_without_a_terminator() {
        use ironrdp::graphics::progressive::{decode_upgrade_pass, SIGN_POSITIVE, SIGN_ZERO};
        use ironrdp::pdu::codecs::rfx::progressive::ComponentCodecQuant;

        let mut coefficients = [0i16; 4096];
        let mut sign = [SIGN_POSITIVE; 4096];
        sign[0] = SIGN_ZERO;
        let mut previous = ComponentCodecQuant::LOSSLESS;
        previous.hl1 = 4;
        let mut current = ComponentCodecQuant::LOSSLESS;
        current.hl1 = 2;

        // A positive +1 SRL refinement shifted by the current bit position.
        decode_upgrade_pass(
            &[0x90],
            &[],
            &previous,
            &current,
            false,
            &mut coefficients,
            &mut sign,
        )
        .unwrap();

        assert_eq!(coefficients[0], 4);
        assert_eq!(sign[0], SIGN_POSITIVE);
        assert!(coefficients[1..]
            .iter()
            .all(|coefficient| *coefficient == 0));
    }

    #[test]
    fn egfx_and_initial_desktop_use_the_same_pixel_limit() {
        assert!(crate::rdp::validate_desktop_size(4096, 4096).is_ok());
        for (width, height) in [(0, 100), (100, 0), (4097, 4096)] {
            assert!(crate::rdp::validate_desktop_size(width, height).is_err());
        }
    }

    #[test]
    fn standard_handshake_advertises_graphics_and_virtual_channels() {
        use ironrdp::connector::{ClientConnectorState, Sequence};
        use ironrdp::pdu::gcc::ClientEarlyCapabilityFlags;
        use ironrdp::pdu::mcs::ConnectInitial;
        use ironrdp::pdu::x224::X224Data;

        let mut config = crate::rdp::config();
        config.multitransport_flags = Some(crate::desktop_udp::advertised_flags());
        config.bitmap = Some(crate::rdp::bitmap_config(true).unwrap());
        let mut connector = ClientConnector::new(config, "127.0.0.1:0".parse().unwrap());
        connector.attach_static_channel(Clipboard::new().client());
        connector.state = ClientConnectorState::BasicSettingsExchangeSendInitial {
            selected_protocol: SecurityProtocol::SSL,
        };
        configure_graphics(
            &mut connector,
            &DisplayControl::default(),
            &GraphicsEvents::default(),
            false,
        );
        let mut output = WriteBuf::new();
        connector.step_no_input(&mut output).unwrap();
        let packet = decode::<X224<X224Data<'_>>>(output.filled()).unwrap().0;
        let initial = decode::<ConnectInitial>(packet.data.as_ref()).unwrap();
        let gcc = initial.conference_create_request.gcc_blocks();
        let flags = gcc.core.optional_data.early_capability_flags.unwrap();
        assert!(flags.contains(ClientEarlyCapabilityFlags::SUPPORT_DYN_VC_GFX_PROTOCOL));
        assert!(flags.contains(ClientEarlyCapabilityFlags::SUPPORT_ERR_INFO_PDU));
        let channels = &gcc.network.as_ref().unwrap().channels;
        for name in ["cliprdr", "drdynvc"] {
            assert!(channels
                .iter()
                .any(|channel| channel.name.as_str() == Some(name)));
        }
        assert!(connector.config.multitransport_flags.is_some());
        assert!(connector.config.bitmap.as_ref().unwrap().drawing_orders);
        assert!(connector.config.enable_tls && connector.config.enable_credssp);
    }

    #[test]
    fn only_graphics_disconnects_near_a_sent_layout_are_reported_as_display_change_errors() {
        use ironrdp::pdu::rdp::server_error_info::{
            ErrorInfo, ProtocolIndependentCode, RdpSpecificCode,
        };

        let sent = Instant::now();
        let error = || {
            ServerDisconnect(ErrorInfo::RdpSpecificCode(
                RdpSpecificCode::GraphicsSubsystemFailed,
            ))
            .into()
        };
        let timeline = GraphicsTimeline {
            caps: Some(CapabilityVersion::V8_1),
            codec_ids: 1 << u16::from(ironrdp_egfx::pdu::Codec1Type::Avc420),
            last_layout: Some((1366, 768, sent)),
            server_reset_at: Some(sent + Duration::from_millis(250)),
            ..Default::default()
        };
        let failure = display_change_error(
            error(),
            &timeline,
            sent + Duration::from_secs(1),
            (1366, 768),
            0,
            false,
        );
        assert!(format!("{failure:#}").starts_with("RDP 调整分辨率后远端图形异常 (0x0000112F): "));
        let no_layout = GraphicsTimeline::default();
        for (trace, now) in [
            (&no_layout, sent),
            (&timeline, sent + DISPLAY_CHANGE_WINDOW),
        ] {
            let outside_resize = display_change_error(error(), trace, now, (1366, 768), 0, false);
            assert!(outside_resize
                .to_string()
                .starts_with("RDP 服务器结束了会话："));
            assert!(outside_resize
                .to_string()
                .contains("(0x0000112F) [RDP-GFX "));
        }
        let late = display_change_error(
            error(),
            &timeline,
            sent + Duration::from_secs(5),
            (1366, 768),
            1,
            false,
        )
        .to_string();
        assert!(late.contains("mode=Standard; caps=0x00080105; codecs=AVC420; size=1366x768"));
        assert!(late.contains(
            "layout=1366x768@5000ms; reset=4750ms; redraw=none; client-reset=none; drops=1"
        ));
        let other = ServerDisconnect(ErrorInfo::ProtocolIndependentCode(
            ProtocolIndependentCode::LogoffByUser,
        ));
        assert_eq!(
            display_change_error(other.into(), &timeline, sent, (1280, 800), 0, false).to_string(),
            other.to_string()
        );
    }

    #[tokio::test]
    async fn incompatible_security_reports_the_stage_without_falling_back_to_plain_rdp() {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = listener.local_addr().unwrap().port();
        let peer = tokio::spawn(async move {
            let (tcp, _) = listener.accept().await.unwrap();
            let mut framed = TokioFramed::new(tcp);
            framed.read_pdu().await.unwrap();
            framed
                .write_all(
                    &encode_vec(&X224(ConnectionConfirm::Response {
                        flags: ResponseFlags::empty(),
                        protocol: SecurityProtocol::empty(),
                    }))
                    .unwrap(),
                )
                .await
                .unwrap();
        });
        let error = prepare("127.0.0.1".into(), port, None).await.err().unwrap();
        assert!(error.to_string().contains("RDP 安全协议协商失败"));
        assert!(error.to_string().contains("STANDARD_RDP_SECURITY"));
        peer.await.unwrap();
    }

    async fn local_handshake(
        protocol: SecurityProtocol,
    ) -> (DesktopHandshake, tokio::task::JoinHandle<()>) {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = listener.local_addr().unwrap().port();
        let key = rcgen::KeyPair::generate().unwrap();
        let cert = rcgen::CertificateParams::new(vec!["127.0.0.1".into()])
            .unwrap()
            .self_signed(&key)
            .unwrap();
        let server = rustls::ServerConfig::builder_with_provider(Arc::new(
            rustls::crypto::aws_lc_rs::default_provider(),
        ))
        .with_safe_default_protocol_versions()
        .unwrap()
        .with_no_client_auth()
        .with_single_cert(
            vec![cert.der().clone()],
            rustls::pki_types::PrivatePkcs8KeyDer::from(key.serialize_der()).into(),
        )
        .unwrap();
        let peer = tokio::spawn(async move {
            let (tcp, _) = listener.accept().await.unwrap();
            let mut framed = TokioFramed::new(tcp);
            let (_, request) = framed.read_pdu().await.unwrap();
            let request = decode::<X224<ConnectionRequest>>(&request).unwrap().0;
            assert!(request.protocol.contains(SecurityProtocol::SSL));
            assert!(request.protocol.contains(SecurityProtocol::HYBRID));
            let response = encode_vec(&X224(ConnectionConfirm::Response {
                flags: ResponseFlags::empty(),
                protocol,
            }))
            .unwrap();
            framed.write_all(&response).await.unwrap();
            let mut tls = tokio_rustls::TlsAcceptor::from(Arc::new(server))
                .accept(framed.into_inner_no_leftover())
                .await
                .unwrap();
            // The client must stop at certificate review for both modes;
            // neither CredSSP nor the TLS Client Info packet may be sent.
            assert!(
                tokio::time::timeout(Duration::from_millis(50), tls.read_u8())
                    .await
                    .is_err()
            );
        });
        let handshake = prepare("127.0.0.1".into(), port, None).await.unwrap();
        (handshake, peer)
    }

    #[tokio::test]
    async fn tls_and_nla_servers_reach_certificate_review_before_any_credentials() {
        for protocol in [SecurityProtocol::SSL, SecurityProtocol::HYBRID] {
            tokio::time::timeout(Duration::from_secs(5), async {
                let (handshake, peer) = local_handshake(protocol).await;
                assert!(handshake.certificate_error.is_some());
                let entry = session(handshake.session_id).await.unwrap();
                assert_eq!(
                    entry
                        .startup
                        .lock()
                        .await
                        .as_ref()
                        .unwrap()
                        .pending
                        .as_ref()
                        .unwrap()
                        .connector
                        .should_perform_credssp(),
                    protocol == SecurityProtocol::HYBRID
                );
                peer.await.unwrap();
                disconnect(handshake.session_id).await;
            })
            .await
            .unwrap();
        }
    }

    #[tokio::test]
    async fn expiry_drops_only_unclaimed_handshakes_and_their_queues() {
        let (idle, peer) = local_handshake(SecurityProtocol::SSL).await;
        peer.await.unwrap();
        let (claimed, peer) = local_handshake(SecurityProtocol::SSL).await;
        peer.await.unwrap();
        let waiting = session(idle.session_id).await.unwrap();
        let authenticating = session(claimed.session_id).await.unwrap();
        tokio::time::pause();
        tokio::time::advance(Duration::from_secs(170)).await;
        tokio::task::yield_now().await;
        assert!(!waiting.cancel.is_cancelled());
        let pending = authenticating.take_handshake().await.unwrap();
        assert!(authenticating.take_handshake().await.is_none());
        tokio::time::advance(Duration::from_secs(11)).await;
        tokio::task::yield_now().await;
        assert!(session(idle.session_id).await.is_err());
        assert!(waiting.commands.is_closed());
        assert!(waiting.frames.is_closed());
        assert!(waiting.resizes.is_closed());
        assert!(!authenticating.cancel.is_cancelled());
        assert!(session(claimed.session_id).await.is_ok());
        drop(pending);
        disconnect(claimed.session_id).await;
    }

    #[tokio::test(start_paused = true)]
    async fn frame_and_resize_have_independent_deadlines_and_timeout_results() {
        let (id, entry) = test_session().await;
        let mut queues = entry.startup.lock().await.take().unwrap();
        let still = tokio::spawn(frame(id, 0));
        let changing = tokio::spawn(resize(id, 1920, 1080));
        let frame = queues.requests.recv().await.unwrap();
        let resize = queues.resizes.recv().await.unwrap();
        tokio::time::advance(Duration::from_millis(510)).await;
        assert!(still.await.unwrap().unwrap().is_none());
        assert!(frame.reply.is_closed());
        assert!(!changing.is_finished());
        assert!(!resize.reply.is_closed());
        tokio::time::advance(Duration::from_millis(7500)).await;
        assert_eq!(
            changing.await.unwrap().unwrap_err().to_string(),
            "RDP 分辨率调整超时，请重试"
        );
        assert!(resize.reply.is_closed());
        assert!(!entry.cancel.is_cancelled());
        disconnect(id).await;
    }

    #[tokio::test]
    #[ignore = "requires PAGAGATEWAY_BIN; uses real Go relay on loopback"]
    async fn page_go_relay_reaches_rdp_certificate_review_before_credentials() {
        for (use_tls, protocol) in [
            (true, SecurityProtocol::SSL),
            (true, SecurityProtocol::HYBRID),
            (false, SecurityProtocol::SSL),
            (false, SecurityProtocol::HYBRID),
        ] {
            let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
            let port = listener.local_addr().unwrap().port();
            let key = rcgen::KeyPair::generate().unwrap();
            let cert = rcgen::CertificateParams::new(vec!["127.0.0.1".into()])
                .unwrap()
                .self_signed(&key)
                .unwrap();
            let server = rustls::ServerConfig::builder_with_provider(Arc::new(
                rustls::crypto::aws_lc_rs::default_provider(),
            ))
            .with_safe_default_protocol_versions()
            .unwrap()
            .with_no_client_auth()
            .with_single_cert(
                vec![cert.der().clone()],
                rustls::pki_types::PrivatePkcs8KeyDer::from(key.serialize_der()).into(),
            )
            .unwrap();
            let peer = tokio::spawn(async move {
                let (tcp, _) = listener.accept().await.unwrap();
                let mut framed = TokioFramed::new(tcp);
                framed.read_pdu().await.unwrap();
                framed
                    .write_all(
                        &encode_vec(&X224(ConnectionConfirm::Response {
                            flags: ResponseFlags::empty(),
                            protocol,
                        }))
                        .unwrap(),
                    )
                    .await
                    .unwrap();
                let mut tls = tokio_rustls::TlsAcceptor::from(Arc::new(server))
                    .accept(framed.into_inner_no_leftover())
                    .await
                    .unwrap();
                assert!(
                    tokio::time::timeout(Duration::from_millis(75), tls.read_u8())
                        .await
                        .is_err()
                );
            });
            let relay = crate::page::GoRelay::start(&[port], use_tls).await;
            let handshake =
                prepare_with_page("127.0.0.1".into(), port, None, Some(relay.gateway.clone()))
                    .await
                    .unwrap();
            assert!(handshake.certificate_error.is_some());
            peer.await.unwrap();
            disconnect(handshake.session_id).await;
            assert!(!SESSIONS.lock().await.contains_key(&handshake.session_id));
        }
    }

    /// Explicit opt-in diagnostic: negotiates RDP/TLS only, never authenticates.
    #[tokio::test]
    #[ignore = "requires PAGASHELL_RDP_PROBE_HOST; does not send login credentials"]
    async fn desktop_handshake_probe() {
        let host = std::env::var("PAGASHELL_RDP_PROBE_HOST").expect("set PAGASHELL_RDP_PROBE_HOST");
        let port = std::env::var("PAGASHELL_RDP_PROBE_PORT")
            .map(|s| s.parse().unwrap())
            .unwrap_or(3389);
        match prepare(host, port, None).await {
            Ok(handshake) => {
                println!(
                    "RDP/TLS handshake succeeded; certificate validation: {:?}",
                    handshake.certificate_error
                );
                let entry = session(handshake.session_id).await.unwrap();
                println!(
                    "CredSSP selected: {}",
                    entry
                        .startup
                        .lock()
                        .await
                        .as_ref()
                        .unwrap()
                        .pending
                        .as_ref()
                        .unwrap()
                        .connector
                        .should_perform_credssp()
                );
                disconnect(handshake.session_id).await;
            }
            Err(error) => panic!("{error:#}"),
        }
    }

    async fn test_session() -> (u32, Arc<Desktop>) {
        let entry = Arc::new(Desktop::new("trusted-cert".into(), Clipboard::new(), None));
        let id = reserve_session_id();
        SESSIONS.lock().await.insert(id, entry.clone());
        (id, entry)
    }

    #[tokio::test]
    async fn wrong_certificate_rejects_before_authentication_and_removes_session() {
        let (id, entry) = test_session().await;
        let error = authenticate(
            id,
            "untrusted-cert".into(),
            "user".into(),
            "secret-password".into(),
            String::new(),
            crate::rdp::ClientPreferences::default(),
        )
        .await
        .unwrap_err();
        assert_eq!(error.to_string(), "RDP 证书未获信任，已拒绝认证");
        assert!(!error.to_string().contains("secret-password"));
        assert!(session(id).await.is_err());
        assert!(entry.cancel.is_cancelled());
        assert!(entry.startup.lock().await.is_none());
    }

    #[tokio::test]
    async fn batched_keyboard_and_pointer_edges_share_one_ordered_fast_path_pdu() {
        use ironrdp::pdu::input::fast_path::FastPathInput;

        let (id, entry) = test_session().await;
        let receiver = entry.startup.lock().await.take().unwrap().commands;
        let (ours, peer) = tokio::io::duplex(1024);
        let mut peer = TokioFramed::new(peer);
        let input_task = tokio::spawn(crate::desktop_input::write_to_peer(
            Arc::new(Mutex::new(TokioFramed::new(ours))),
            receiver,
            entry.cancel.clone(),
            Duration::from_secs(1),
        ));
        let key = |flags| DesktopInputEvent {
            pointer: false,
            code: 0x1d,
            flags,
            x: 0,
            y: 0,
        };
        let click = |flags| DesktopInputEvent {
            pointer: true,
            code: 0,
            flags,
            x: 9,
            y: 10,
        };
        input_batch(id, vec![key(2), click(0x9000), click(0x1000), key(3)])
            .await
            .unwrap();
        // The transport sends the ordered PDU without an ActiveStage or image.
        let (action, bytes) = tokio::time::timeout(Duration::from_secs(1), peer.read_pdu())
            .await
            .unwrap()
            .unwrap();
        assert_eq!(action, ironrdp::pdu::Action::FastPath);
        let input = decode::<FastPathInput>(&bytes).unwrap();
        assert!(matches!(input.input_events(), [
            FastPathInputEvent::KeyboardEvent(KeyboardFlags::EXTENDED, 0x1d),
            FastPathInputEvent::MouseEvent(down),
            FastPathInputEvent::MouseEvent(up),
            FastPathInputEvent::KeyboardEvent(release, 0x1d),
        ] if down.flags == PointerFlags::LEFT_BUTTON | PointerFlags::DOWN
            && up.flags == PointerFlags::LEFT_BUTTON
            && (down.x_position, down.y_position) == (9, 10)
            && *release == KeyboardFlags::EXTENDED | KeyboardFlags::RELEASE
        ));
        // Disconnect while a key is held; the same writer supplies the release.
        input_batch(id, vec![key(2)]).await.unwrap();
        let (_, bytes) = tokio::time::timeout(Duration::from_secs(1), peer.read_pdu())
            .await
            .unwrap()
            .unwrap();
        assert!(matches!(
            decode::<FastPathInput>(&bytes).unwrap().input_events(),
            [FastPathInputEvent::KeyboardEvent(
                KeyboardFlags::EXTENDED,
                0x1d
            )]
        ));
        disconnect(id).await;
        let (_, bytes) = tokio::time::timeout(Duration::from_secs(1), peer.read_pdu())
            .await
            .unwrap()
            .unwrap();
        assert!(
            matches!(decode::<FastPathInput>(&bytes).unwrap().input_events(),
            [FastPathInputEvent::KeyboardEvent(flags, 0x1d)] if *flags == KeyboardFlags::EXTENDED | KeyboardFlags::RELEASE)
        );
        input_task.await.unwrap().unwrap();
    }

    #[tokio::test]
    async fn worker_probe_requires_the_active_loop_to_ack_even_on_a_static_desktop() {
        let (id, entry) = test_session().await;
        let mut commands = entry.clipboard.receiver();
        let awaiting = tokio::spawn(probe(id));
        let Some(ClipboardCommand::Barrier(reply)) = commands.recv().await else {
            panic!("the active loop must receive the probe");
        };
        assert!(!awaiting.is_finished());
        reply.send(()).unwrap();
        assert!(awaiting.await.unwrap().is_ok());
        disconnect(id).await;
    }

    #[tokio::test]
    async fn worker_failure_reaches_inflight_and_later_polls_and_input() {
        let (id, entry) = test_session().await;
        let Startup {
            mut requests,
            commands,
            ..
        } = entry.startup.lock().await.take().unwrap();
        let (fail, failed) = oneshot::channel();
        start_session(entry.clone(), async move {
            let request = requests.recv().await.unwrap();
            failed.await.unwrap();
            drop(request);
            drop(commands);
            bail!("RDP 图形或会话处理失败：EGFX test decode failure");
        });
        let polling = tokio::spawn(frame(id, 0));
        fail.send(()).unwrap();
        let error = tokio::time::timeout(Duration::from_secs(1), polling)
            .await
            .unwrap()
            .unwrap()
            .err()
            .unwrap()
            .to_string();
        assert!(error.contains("EGFX test decode failure"));
        assert_eq!(frame(id, 0).await.err().unwrap().to_string(), error);
        assert_eq!(
            input(id, 0, 30, 0, 0, 0, String::new())
                .await
                .unwrap_err()
                .to_string(),
            error
        );
        disconnect(id).await;
    }

    #[tokio::test]
    async fn worker_panic_wakes_polls_without_exposing_the_payload() {
        let (id, entry) = test_session().await;
        start_session(entry, async { panic!("private test panic payload") });
        let error = tokio::time::timeout(Duration::from_secs(1), frame(id, 0))
            .await
            .unwrap()
            .err()
            .unwrap()
            .to_string();
        assert_eq!(error, "RDP 会话处理异常，请重新连接");
        disconnect(id).await;
    }

    #[tokio::test]
    async fn frame_poll_requests_pixels_on_demand_and_disconnect_wakes_waiter() {
        let (id, entry) = test_session().await;
        let mut requests = entry.startup.lock().await.take().unwrap().requests;
        assert!(requests.try_recv().is_err());
        let polling = tokio::spawn(frame(id, 0));
        let request = requests.recv().await.unwrap();
        assert_eq!(request.after, 0);
        assert!(request
            .reply
            .send(FrameDelivery {
                frame: DesktopFrame {
                    sequence: 10,
                    width: 1,
                    height: 1,
                    bitmap_width: 1,
                    bitmap_height: 1,
                    rgba: vec![10; 4],
                    tiles: vec![],
                    cursor: None,
                    texture_id: None,
                },
                gpu: None,
                #[cfg(any(target_os = "macos", target_os = "linux"))]
                source: None,
                published: false,
                need_space: None,
            })
            .is_ok());
        let latest = polling.await.unwrap().unwrap().unwrap();
        assert_eq!(latest.sequence, 10);
        assert_eq!(latest.rgba, vec![10; 4]);
        let waiting = tokio::spawn(frame(id, 10));
        let request = requests.recv().await.unwrap();
        assert_eq!(request.after, 10);
        disconnect(id).await;
        assert!(tokio::time::timeout(Duration::from_secs(1), waiting)
            .await
            .unwrap()
            .unwrap()
            .is_err());
    }

    #[tokio::test]
    async fn resize_waits_independently_of_input_and_disconnect_wakes_it() {
        let (id, entry) = test_session().await;
        let Startup {
            mut resizes,
            mut commands,
            ..
        } = entry.startup.lock().await.take().unwrap();
        let resizing = tokio::spawn(resize(id, 1920, 1080));
        let request = resizes.recv().await.unwrap();
        assert_eq!((request.width, request.height), (1920, 1080));
        input(id, 0, 30, 0, 0, 0, String::new()).await.unwrap();
        assert!(!commands.recv().await.unwrap().is_empty());
        assert!(!resizing.is_finished());
        disconnect(id).await;
        let error = tokio::time::timeout(Duration::from_secs(1), resizing)
            .await
            .unwrap()
            .unwrap()
            .unwrap_err();
        assert_eq!(error.to_string(), "RDP 会话已关闭");
        assert!(request.reply.is_closed());
        assert!(entry.startup.lock().await.is_none());
    }

    #[tokio::test]
    async fn unsupported_resize_keeps_session_usable_and_failure_reaches_resize() {
        let (id, entry) = test_session().await;
        let mut resizes = entry.startup.lock().await.take().unwrap().resizes;
        let resizing = tokio::spawn(resize(id, 3840, 2160));
        resizes.recv().await.unwrap().reply.send(Ok(false)).unwrap();
        assert!(!resizing.await.unwrap().unwrap());
        assert!(session(id).await.is_ok());
        start_session(entry, async move {
            let request = resizes.recv().await.unwrap();
            drop(request);
            bail!("RDP 数据接收失败");
        });
        let error = tokio::time::timeout(Duration::from_secs(1), resize(id, 1920, 1080))
            .await
            .unwrap()
            .unwrap_err()
            .to_string();
        assert_eq!(error, "RDP 会话运行失败：RDP 数据接收失败");
        assert_eq!(resize(id, 1280, 800).await.unwrap_err().to_string(), error);
        disconnect(id).await;
    }

    #[test]
    fn pointer_wheel_preserves_both_directions() {
        for (flags, wheel) in [(0x0200, 120), (0x0300, -120), (0x0500, -120)] {
            let event = input_events(1, 120, flags, 640, 400, String::new()).unwrap();
            let FastPathInputEvent::MouseEvent(mouse) = &event[0] else {
                panic!("expected mouse event");
            };
            assert_eq!(mouse.number_of_wheel_rotation_units, wheel);
        }
    }
    #[test]
    fn validates_keyboard_and_preserves_unicode_surrogate_pairs() {
        assert!(input_events(0, 256, 0, 0, 0, String::new()).is_err());
        assert!(input_events(0, 30, 8, 0, 0, String::new()).is_err());
        let events = input_events(2, 0, 0, 0, 0, "中😀".into()).unwrap();
        assert_eq!(events.len(), 6);
        assert!(matches!(
            events[0],
            FastPathInputEvent::UnicodeKeyboardEvent(_, 0x4e2d)
        ));
        assert!(matches!(
            events[1],
            FastPathInputEvent::UnicodeKeyboardEvent(KeyboardFlags::RELEASE, 0x4e2d)
        ));
    }

    #[test]
    fn clipboard_text_uses_one_enter_for_crlf_and_tab_scan_codes() {
        let events = input_events(2, 0, 0, 0, 0, "\r\n\t\n".into()).unwrap();
        assert_eq!(events.len(), 6);
        for (i, scan) in [0x1c, 0x0f, 0x1c].into_iter().enumerate() {
            assert!(matches!(events[2 * i],
                FastPathInputEvent::KeyboardEvent(flags, code)
                if flags.is_empty() && code == scan));
            assert!(matches!(events[2 * i + 1],
                FastPathInputEvent::KeyboardEvent(KeyboardFlags::RELEASE, code)
                if code == scan));
        }
    }

    #[test]
    fn classic_gdi_bitmap_glyph_and_offscreen_orders_render_and_reset() {
        use ironrdp::pdu::Action;
        use ironrdp::session::image::DecodedImage;
        use ironrdp::svc::StaticChannelSet;

        fn wrap_fastpath_orders(number_orders: u16, body: &[u8]) -> Vec<u8> {
            let mut payload = Vec::with_capacity(2 + body.len());
            payload.extend_from_slice(&number_orders.to_le_bytes());
            payload.extend_from_slice(body);
            // Fast-Path update header: code=0 (Orders), frag=0 (Single), compression=0
            let mut update = Vec::with_capacity(3 + payload.len());
            update.push(0x00);
            update.extend_from_slice(&(payload.len() as u16).to_le_bytes());
            update.extend_from_slice(&payload);
            // Fast-Path output header: action=0 (FastPath), length (2 bytes with 0x80 high bit)
            let total = 3 + update.len();
            let mut pdu = Vec::with_capacity(total);
            pdu.push(0x00);
            pdu.push(((total >> 8) as u8) | 0x80);
            pdu.push((total & 0xFF) as u8);
            pdu.extend_from_slice(&update);
            pdu
        }

        fn push_secondary(buf: &mut Vec<u8>, extra_flags: u16, order_type: u8, body: &[u8]) {
            buf.push(0x03); // TS_STANDARD | TS_SECONDARY
            let order_length = (body.len() as i16) - 7;
            buf.extend_from_slice(&order_length.to_le_bytes());
            buf.extend_from_slice(&extra_flags.to_le_bytes());
            buf.push(order_type);
            buf.extend_from_slice(body);
        }

        let mut stage = ActiveStageBuilder {
            static_channels: StaticChannelSet::new(),
            user_channel_id: 1001,
            io_channel_id: 1003,
            message_channel_id: None,
            share_id: 1,
            compression_type: None,
            enable_server_pointer: false,
            pointer_software_rendering: false,
        }
        .build();
        stage.set_drawing_orders(Some(DrawingOrdersConfig { color_depth: 32 }));
        let mut image = DecodedImage::new_opaque_rgba(64, 64);

        let pixel = |img: &DecodedImage, x: usize, y: usize| -> [u8; 4] {
            let off = (y * usize::from(img.width()) + x) * 4;
            img.data()[off..off + 4].try_into().unwrap()
        };

        // 1) CacheBitmapUncompressedRev2 (cache_id=1, 32bpp => bpp_id=6, 2x2 BGRX bottom-up) + MemBlt to (4, 4)
        let mut orders = Vec::new();
        let mut bm_body = vec![
            2,  // width
            2,  // height
            16, // bitmap_size (1 byte compressed u32)
            3,  // cache_index = 3
        ];
        // Bottom row (y=1): blue (B=200,G=0,R=0,X=0), green (B=0,G=180,R=0,X=0)
        // Top row (y=0): red (B=0,G=0,R=220,X=0), yellow (B=0,G=210,R=210,X=0)
        bm_body.extend_from_slice(&[
            200, 0, 0, 0, 0, 180, 0, 0, // bottom row
            0, 0, 220, 0, 0, 210, 210, 0, // top row
        ]);
        let extra = 1u16 | (6u16 << 3); // cache_id=1, bpp_id=6 (32bpp)
        push_secondary(&mut orders, extra, 0x04, &bm_body);

        // Primary MemBlt (0x0D): TS_STANDARD | TS_TYPE_CHANGE, all 9 fields (0x01FF)
        orders.push(0x01 | 0x08);
        orders.push(0x0D);
        orders.extend_from_slice(&0x01FFu16.to_le_bytes());
        orders.extend_from_slice(&1u16.to_le_bytes()); // cache_id = 1
        orders.extend_from_slice(&4i16.to_le_bytes()); // left
        orders.extend_from_slice(&4i16.to_le_bytes()); // top
        orders.extend_from_slice(&2i16.to_le_bytes()); // width
        orders.extend_from_slice(&2i16.to_le_bytes()); // height
        orders.push(0xCC); // SRCCOPY
        orders.extend_from_slice(&0i16.to_le_bytes()); // src_x
        orders.extend_from_slice(&0i16.to_le_bytes()); // src_y
        orders.extend_from_slice(&3u16.to_le_bytes()); // cache_index = 3

        let packet = wrap_fastpath_orders(2, &orders);
        let outputs = stage
            .process(&mut image, Action::FastPath, &packet, None)
            .unwrap();
        assert!(outputs
            .iter()
            .any(|o| matches!(o, ActiveStageOutput::GraphicsUpdate(_))));
        assert_eq!(pixel(&image, 4, 4), [220, 0, 0, 255]);
        assert_eq!(pixel(&image, 5, 4), [210, 210, 0, 255]);
        assert_eq!(pixel(&image, 4, 5), [0, 0, 200, 255]);
        assert_eq!(pixel(&image, 5, 5), [0, 180, 0, 255]);

        // 2) Overlapping ScrBlt scroll from (4,4) size 2x2 -> (5,4)
        let mut scr = Vec::new();
        scr.push(0x01 | 0x08);
        scr.push(0x02); // ScrBlt
        scr.push(0x7F); // all 7 fields
        scr.extend_from_slice(&5i16.to_le_bytes());
        scr.extend_from_slice(&4i16.to_le_bytes());
        scr.extend_from_slice(&2i16.to_le_bytes());
        scr.extend_from_slice(&2i16.to_le_bytes());
        scr.push(0xCC);
        scr.extend_from_slice(&4i16.to_le_bytes());
        scr.extend_from_slice(&4i16.to_le_bytes());
        stage
            .process(
                &mut image,
                Action::FastPath,
                &wrap_fastpath_orders(1, &scr),
                None,
            )
            .unwrap();
        assert_eq!(pixel(&image, 5, 4), [220, 0, 0, 255]);
        assert_eq!(pixel(&image, 6, 4), [210, 210, 0, 255]);

        // 3) OffscreenBitmapCache: Create(id=7, 4x4) -> SwitchSurface(7) -> OpaqueRect(fill 12,34,56) -> SwitchSurface(0xFFFF)
        let mut off_draw = Vec::new();
        // Alternate secondary orders carry TS_SECONDARY plus the order type.
        const TS_SECONDARY: u8 = 0x02;
        off_draw.push(TS_SECONDARY | (0x01 << 2));
        off_draw.extend_from_slice(&7u16.to_le_bytes());
        off_draw.extend_from_slice(&4u16.to_le_bytes());
        off_draw.extend_from_slice(&4u16.to_le_bytes());
        // AltSec SwitchSurface(7), order type 0.
        off_draw.push(TS_SECONDARY);
        off_draw.extend_from_slice(&7u16.to_le_bytes());
        // OpaqueRect (0x0A) filling offscreen (0,0,4,4) with RGB(12,34,56)
        off_draw.push(0x01 | 0x08);
        off_draw.push(0x0A);
        off_draw.push(0x7F);
        off_draw.extend_from_slice(&0i16.to_le_bytes());
        off_draw.extend_from_slice(&0i16.to_le_bytes());
        off_draw.extend_from_slice(&4i16.to_le_bytes());
        off_draw.extend_from_slice(&4i16.to_le_bytes());
        off_draw.extend_from_slice(&[12, 34, 56]);
        // AltSec SwitchSurface(0xFFFF) back to primary
        off_draw.push(TS_SECONDARY);
        off_draw.extend_from_slice(&0xFFFFu16.to_le_bytes());
        let off_out = stage
            .process(
                &mut image,
                Action::FastPath,
                &wrap_fastpath_orders(4, &off_draw),
                None,
            )
            .unwrap();
        // Drawing purely to offscreen surface must NOT dirty the primary framebuffer.
        assert!(!off_out
            .iter()
            .any(|o| matches!(o, ActiveStageOutput::GraphicsUpdate(_))));

        // Now MemBlt from offscreen (cache_id=0xFF, cache_index=7) to primary (20, 20)
        let mut blit_off = Vec::new();
        blit_off.push(0x01 | 0x08);
        blit_off.push(0x0D);
        blit_off.extend_from_slice(&0x01FFu16.to_le_bytes());
        blit_off.extend_from_slice(&0x00FFu16.to_le_bytes()); // offscreen cache_id
        blit_off.extend_from_slice(&20i16.to_le_bytes());
        blit_off.extend_from_slice(&20i16.to_le_bytes());
        blit_off.extend_from_slice(&4i16.to_le_bytes());
        blit_off.extend_from_slice(&4i16.to_le_bytes());
        blit_off.push(0xCC);
        blit_off.extend_from_slice(&0i16.to_le_bytes());
        blit_off.extend_from_slice(&0i16.to_le_bytes());
        blit_off.extend_from_slice(&7u16.to_le_bytes());
        stage
            .process(
                &mut image,
                Action::FastPath,
                &wrap_fastpath_orders(1, &blit_off),
                None,
            )
            .unwrap();
        assert_eq!(pixel(&image, 20, 20), [12, 34, 56, 255]);
        assert_eq!(pixel(&image, 23, 23), [12, 34, 56, 255]);

        // 4) CacheGlyphV2 (cache_id=2, 1 glyph at idx=5: 2x2 diagonal 0x80, 0x40) + FastIndex with fragment store & reuse
        let mut glyph_orders = Vec::new();
        let glyph_body = [
            5u8, // cache_index = 5
            0, 0, // x=0, y=0
            2, 2,    // cx=2, cy=2
            0x80, // row 0: bit 0 set => (0, 0)
            0x40, // row 1: bit 1 set => (1, 1)
            0, 0, // glyph bitmaps are padded to a multiple of four bytes
        ];
        // Cache Glyph (0x03), cache_id=2, GLYPH_ORDER_REV2, one glyph.
        push_secondary(&mut glyph_orders, 2 | 0x20 | (1 << 8), 0x03, &glyph_body);

        // FastIndex (0x13): draw glyph 5 twice (x=30 and x=34) in RGB(250, 10, 20) on bg RGB(5, 6, 7)
        glyph_orders.push(0x01 | 0x08);
        glyph_orders.push(0x13);
        glyph_orders.extend_from_slice(&0x7FFFu16.to_le_bytes());
        glyph_orders.push(2); // cache_id = 2
        glyph_orders.extend_from_slice(&0x0004u16.to_le_bytes()); // ulCharInc=4, flAccel=0
        glyph_orders.extend_from_slice(&[250, 10, 20]); // backColor = glyph foreground
        glyph_orders.extend_from_slice(&[5, 6, 7]); // foreColor = opRect background
        glyph_orders.extend_from_slice(&30i16.to_le_bytes()); // bk_left
        glyph_orders.extend_from_slice(&30i16.to_le_bytes()); // bk_top
        glyph_orders.extend_from_slice(&38i16.to_le_bytes()); // bk_right
        glyph_orders.extend_from_slice(&34i16.to_le_bytes()); // bk_bottom
        glyph_orders.extend_from_slice(&30i16.to_le_bytes()); // op_left
        glyph_orders.extend_from_slice(&30i16.to_le_bytes()); // op_top
        glyph_orders.extend_from_slice(&38i16.to_le_bytes()); // op_right
        glyph_orders.extend_from_slice(&34i16.to_le_bytes()); // op_bottom
        glyph_orders.extend_from_slice(&30i16.to_le_bytes()); // x
        glyph_orders.extend_from_slice(&30i16.to_le_bytes()); // y
        let stream = [5u8, 0xFF, 0, 1, 0xFE, 0]; // glyph 5, store frag 0 (len 1), replay frag 0
        glyph_orders.push(stream.len() as u8);
        glyph_orders.extend_from_slice(&stream);
        stage
            .process(
                &mut image,
                Action::FastPath,
                &wrap_fastpath_orders(2, &glyph_orders),
                None,
            )
            .unwrap();
        assert_eq!(pixel(&image, 30, 30), [250, 10, 20, 255]); // glyph #1 (0,0)
        assert_eq!(pixel(&image, 31, 30), [5, 6, 7, 255]); // opRect background
        assert_eq!(pixel(&image, 31, 31), [250, 10, 20, 255]); // glyph #1 (1,1)
        assert_eq!(pixel(&image, 34, 30), [250, 10, 20, 255]); // replayed frag glyph #2 (0,0)
        assert_eq!(pixel(&image, 35, 31), [250, 10, 20, 255]); // replayed frag glyph #2 (1,1)

        // 5) Reactivation clears caches so old cached bitmap is gone.
        assert!(stage.reactivate(1003, 1001, 2, false, false, 1600));
        stage.set_drawing_orders(Some(DrawingOrdersConfig { color_depth: 32 }));
        let post_reset = stage
            .process(
                &mut image,
                Action::FastPath,
                &wrap_fastpath_orders(1, &blit_off),
                None,
            )
            .unwrap();
        assert!(!post_reset
            .iter()
            .any(|o| matches!(o, ActiveStageOutput::GraphicsUpdate(_))));
    }

    #[test]
    fn xrdp_bounded_rects_lineto_polyline_patblt_and_glyph_deltas_render_accurately() {
        use ironrdp::pdu::Action;
        use ironrdp::session::image::DecodedImage;
        use ironrdp::svc::StaticChannelSet;

        fn wrap_fastpath_orders(number_orders: u16, body: &[u8]) -> Vec<u8> {
            let mut payload = Vec::with_capacity(2 + body.len());
            payload.extend_from_slice(&number_orders.to_le_bytes());
            payload.extend_from_slice(body);
            let mut update = Vec::with_capacity(3 + payload.len());
            update.push(0x00);
            update.extend_from_slice(&(payload.len() as u16).to_le_bytes());
            update.extend_from_slice(&payload);
            let total = 3 + update.len();
            let mut pdu = Vec::with_capacity(total);
            pdu.push(0x00);
            pdu.push(((total >> 8) as u8) | 0x80);
            pdu.push((total & 0xFF) as u8);
            pdu.extend_from_slice(&update);
            pdu
        }

        fn push_secondary(buf: &mut Vec<u8>, extra_flags: u16, order_type: u8, body: &[u8]) {
            buf.push(0x03);
            let order_length = (body.len() as i16) - 7;
            buf.extend_from_slice(&order_length.to_le_bytes());
            buf.extend_from_slice(&extra_flags.to_le_bytes());
            buf.push(order_type);
            buf.extend_from_slice(body);
        }

        let mut stage = ActiveStageBuilder {
            static_channels: StaticChannelSet::new(),
            user_channel_id: 1001,
            io_channel_id: 1003,
            message_channel_id: None,
            share_id: 1,
            compression_type: None,
            enable_server_pointer: false,
            pointer_software_rendering: false,
        }
        .build();
        stage.set_drawing_orders(Some(DrawingOrdersConfig { color_depth: 32 }));
        let mut image = DecodedImage::new_opaque_rgba(64, 64);
        let pixel = |img: &DecodedImage, x: usize, y: usize| -> [u8; 4] {
            let off = (y * usize::from(img.width()) + x) * 4;
            img.data()[off..off + 4].try_into().unwrap()
        };

        // 1) Bounded OpaqueRect with wide aspect (left=20 > top=4, right=50 > bottom=12):
        //    Previously swapped top/right caused left(20) > right(4) and dropped the entire fill.
        //    Followed in the same PDU by LineTo (0x09), Polyline (0x16), and a trailing OpaqueRect
        //    to confirm LineTo/Polyline do NOT abort subsequent orders.
        // Order 1: OpaqueRect (0x0A) with TS_BOUNDS (0x04), bounds flags = 0x0F (left, top, right, bottom)
        let mut batch = vec![0x01 | 0x04 | 0x08, 0x0A, 0x7F, 0x0F];
        batch.extend_from_slice(&20i16.to_le_bytes()); // left = 20
        batch.extend_from_slice(&4i16.to_le_bytes()); // top = 4
        batch.extend_from_slice(&50i16.to_le_bytes()); // right = 50 (inclusive)
        batch.extend_from_slice(&12i16.to_le_bytes()); // bottom = 12 (inclusive)
        batch.extend_from_slice(&0i16.to_le_bytes()); // x = 0
        batch.extend_from_slice(&0i16.to_le_bytes()); // y = 0
        batch.extend_from_slice(&64i16.to_le_bytes()); // w = 64
        batch.extend_from_slice(&64i16.to_le_bytes()); // h = 64
        batch.extend_from_slice(&[0, 146, 173]); // xrdp teal

        // Order 2: LineTo (0x09) drawing horizontal line from (2, 20) to (8, 20) in white (R2_COPYPEN = 0x0D)
        batch.push(0x01 | 0x08);
        batch.push(0x09);
        batch.extend_from_slice(&0x03FFu16.to_le_bytes());
        batch.extend_from_slice(&1u16.to_le_bytes()); // back_mode = TRANSPARENT
        batch.extend_from_slice(&2i16.to_le_bytes()); // start_x
        batch.extend_from_slice(&20i16.to_le_bytes()); // start_y
        batch.extend_from_slice(&8i16.to_le_bytes()); // end_x (exclusive)
        batch.extend_from_slice(&20i16.to_le_bytes()); // end_y
        batch.extend_from_slice(&[0, 0, 0]); // back_color
        batch.push(0x0D); // R2_COPYPEN
        batch.push(0); // pen_style = PS_SOLID
        batch.push(1); // pen_width = 1
        batch.extend_from_slice(&[255, 255, 255]); // pen_color

        // Order 3: Polyline (0x16) from (2, 24) by (+4, 0) then (0, +3) in RGB(10, 200, 30)
        batch.push(0x01 | 0x08);
        batch.push(0x16);
        batch.push(0x7F);
        batch.extend_from_slice(&2i16.to_le_bytes()); // x_start
        batch.extend_from_slice(&24i16.to_le_bytes()); // y_start
        batch.push(0x0D); // R2_COPYPEN
        batch.extend_from_slice(&0u16.to_le_bytes()); // brush_cache_entry
        batch.extend_from_slice(&[10, 200, 30]); // pen_color
        batch.push(2); // num_delta_entries = 2
                       // zero bits byte: pt0=(dx!=0, dy==0 => 0b01), pt1=(dx==0, dy!=0 => 0b10) => 0b01_10_00_00 = 0x60
        let poly_deltas = [0x60u8, 4, 3];
        batch.push(poly_deltas.len() as u8);
        batch.extend_from_slice(&poly_deltas);

        // Order 4: Trailing OpaqueRect (0x0A) at (55, 55, 2, 2) proving stream did not abort.
        batch.push(0x01 | 0x08);
        batch.push(0x0A);
        batch.push(0x7F);
        batch.extend_from_slice(&55i16.to_le_bytes());
        batch.extend_from_slice(&55i16.to_le_bytes());
        batch.extend_from_slice(&2i16.to_le_bytes());
        batch.extend_from_slice(&2i16.to_le_bytes());
        batch.extend_from_slice(&[220, 40, 50]);

        stage
            .process(
                &mut image,
                Action::FastPath,
                &wrap_fastpath_orders(4, &batch),
                None,
            )
            .unwrap();
        assert_eq!(pixel(&image, 19, 6), [0, 0, 0, 255]);
        assert_eq!(pixel(&image, 20, 4), [0, 146, 173, 255]);
        assert_eq!(pixel(&image, 50, 12), [0, 146, 173, 255]);
        assert_eq!(pixel(&image, 51, 12), [0, 0, 0, 255]);
        assert_eq!(pixel(&image, 2, 20), [255, 255, 255, 255]);
        assert_eq!(pixel(&image, 7, 20), [255, 255, 255, 255]);
        assert_eq!(pixel(&image, 8, 20), [0, 0, 0, 255]); // LineTo excludes endpoint
        assert_eq!(pixel(&image, 2, 24), [10, 200, 30, 255]);
        assert_eq!(pixel(&image, 6, 24), [10, 200, 30, 255]);
        assert_eq!(pixel(&image, 6, 26), [10, 200, 30, 255]);
        assert_eq!(pixel(&image, 55, 55), [220, 40, 50, 255]);

        // 2) xrdp CacheGlyph (Rev1, orderType=0x03) + GlyphIndex (0x1B) with pre-draw deltas:
        //    xrdp encodes "OK" as [glyph_O, 0, glyph_K, 7]. Delta MUST be applied BEFORE drawing
        //    so 'O' lands at x=10 and 'K' lands at x=17 (never overlapped at x=10).
        //    Also set TS_DELTA_COORDINATES (0x10) to prove GlyphIndex still reads 2-byte i16 coords.
        let mut text_orders = Vec::new();
        // Glyph 1 ('O' proxy): 2x2 solid 0xC0, 0xC0 (4-byte padded)
        let mut g1 = vec![0u8, 1]; // cache_id=0, count=1
        g1.extend_from_slice(&1u16.to_le_bytes()); // cache_index=1
        g1.extend_from_slice(&0i16.to_le_bytes()); // x=0
        g1.extend_from_slice(&0i16.to_le_bytes()); // y=0
        g1.extend_from_slice(&2u16.to_le_bytes()); // cx=2
        g1.extend_from_slice(&2u16.to_le_bytes()); // cy=2
        g1.extend_from_slice(&[0xC0, 0xC0, 0, 0]);
        push_secondary(&mut text_orders, 8, 0x03, &g1);

        // Glyph 2 ('K' proxy): 2x2 diagonal 0x80, 0x40 via CacheGlyph Rev2 over orderType=0x03 (extraFlags bits 4..7 = 0x2)
        let g2 = [
            2u8, // cache_index = 2
            0, 0, // x=0, y=0
            2, 2, // cx=2, cy=2
            0x80, 0x40, 0, 0, // 4-byte aligned
        ];
        push_secondary(&mut text_orders, (0x2 << 4) | (1 << 8), 0x03, &g2);

        // GlyphIndex (0x1B) with TS_DELTA_COORDINATES set, ulCharInc=0, flAccel=0x03, fOpRedundant=0, opRect=(0,0,0,0)
        text_orders.push(0x01 | 0x08 | 0x10);
        text_orders.push(0x1B);
        // field flags (3 bytes): cacheId|flAccel|ulCharInc|fOpRedundant|backColor|foreColor|bk(4)|op(4)|x|y|data
        let ff: u32 = 0x0000_3FFF | 0x0008_0000 | 0x0010_0000 | 0x0020_0000;
        text_orders.extend_from_slice(&ff.to_le_bytes()[..3]);
        text_orders.push(0); // cache_id
        text_orders.push(0x03); // fl_accel = SO_FLAG_DEFAULT_PLACEMENT | SO_HORIZONTAL
        text_orders.push(0); // ul_char_inc = 0 (deltas present)
        text_orders.push(0); // f_op_redundant = 0
        text_orders.extend_from_slice(&[240, 240, 0]); // backColor = glyph foreground
        text_orders.extend_from_slice(&[99, 99, 99]); // foreColor = op background (unused since opRect empty)
        for v in [9i16, 29, 25, 35, 0, 0, 0, 0, 10, 30] {
            text_orders.extend_from_slice(&v.to_le_bytes());
        }
        let xrdp_stream = [1u8, 0, 2, 7];
        text_orders.push(xrdp_stream.len() as u8);
        text_orders.extend_from_slice(&xrdp_stream);

        stage
            .process(
                &mut image,
                Action::FastPath,
                &wrap_fastpath_orders(3, &text_orders),
                None,
            )
            .unwrap();
        // Glyph 1 at (10, 30) 2x2 solid
        assert_eq!(pixel(&image, 10, 30), [240, 240, 0, 255]);
        assert_eq!(pixel(&image, 11, 30), [240, 240, 0, 255]);
        // Glyph 2 at (17, 30) 2x2 diagonal (NOT overlapped at 10!)
        assert_eq!(pixel(&image, 17, 30), [240, 240, 0, 255]);
        assert_eq!(pixel(&image, 18, 30), [0, 0, 0, 255]);
        assert_eq!(pixel(&image, 18, 31), [240, 240, 0, 255]);

        // 3) SO_CHAR_INC_EQUAL_BM_BASE (flAccel = 0x20): advances by glyph.cx without delta bytes,
        //    and MultiOpaqueRect (0x12) with 2-byte field flags + absolute/inherited w/h.
        let mut more = vec![0x01 | 0x08, 0x13]; // FastIndex with -32768 x/y sentinels
        more.extend_from_slice(&0x7FFFu16.to_le_bytes());
        more.push(0); // cache_id
        more.extend_from_slice(&0x2000u16.to_le_bytes()); // ulCharInc=0, flAccel=0x20 (SO_CHAR_INC_EQUAL_BM_BASE)
        more.extend_from_slice(&[0, 255, 255]); // glyph color
        more.extend_from_slice(&[0, 0, 0]);
        more.extend_from_slice(&10i16.to_le_bytes()); // bk_left
        more.extend_from_slice(&40i16.to_le_bytes()); // bk_top
        more.extend_from_slice(&20i16.to_le_bytes()); // bk_right
        more.extend_from_slice(&44i16.to_le_bytes()); // bk_bottom
        more.extend_from_slice(&0i16.to_le_bytes()); // op_left
        more.extend_from_slice(&0i16.to_le_bytes()); // op_top
        more.extend_from_slice(&0i16.to_le_bytes()); // op_right
        more.extend_from_slice(&0i16.to_le_bytes()); // op_bottom
        more.extend_from_slice(&i16::MIN.to_le_bytes()); // x = -32768 -> bk_left (10)
        more.extend_from_slice(&i16::MIN.to_le_bytes()); // y = -32768 -> bk_top (40)
        let bm_stream = [1u8, 2]; // glyph 1 (cx=2) at x=10, then glyph 2 at x=12
        more.push(bm_stream.len() as u8);
        more.extend_from_slice(&bm_stream);

        // MultiOpaqueRect (0x12): 2-byte field flags (0x01F0 = color + numRects + codedDeltas)
        // Rect 0: (30, 40, w=3, h=2); Rect 1: dx=+5, dy=0 (zero), inherit w=3 (zero), h=4 (absolute, NOT 2+4!)
        more.push(0x01 | 0x08);
        more.push(0x12);
        more.extend_from_slice(&0x01F0u16.to_le_bytes());
        more.extend_from_slice(&[180, 120, 60]);
        more.push(2); // delta_entries = 2
                      // zeroBits[0]: rect0 nibble = 0x0 (all present), rect1 nibble = 0x6 (dy=0, w=inherit) => 0x06
        let mor_data = [0x06u8, 30, 40, 3, 2, 5, 4];
        more.extend_from_slice(&(mor_data.len() as u16).to_le_bytes());
        more.extend_from_slice(&mor_data);

        // PatBlt (0x01) with BS_PATTERN (0x03) 8x8 checkerboard at (40, 40, 4, 2)
        more.push(0x01 | 0x08);
        more.push(0x01);
        more.extend_from_slice(&0x0FFFu16.to_le_bytes());
        more.extend_from_slice(&40i16.to_le_bytes());
        more.extend_from_slice(&40i16.to_le_bytes());
        more.extend_from_slice(&4i16.to_le_bytes());
        more.extend_from_slice(&2i16.to_le_bytes());
        more.push(0xF0); // PATCOPY
        more.extend_from_slice(&[10, 20, 30]); // back_color (bit 0)
        more.extend_from_slice(&[200, 210, 220]); // fore_color (bit 1)
        more.push(0); // org_x
        more.push(0); // org_y
        more.push(0x03); // BS_PATTERN
        more.push(0xAA); // row 0 = 1010_1010
        more.extend_from_slice(&[0x55, 0xAA, 0x55, 0xAA, 0x55, 0xAA, 0x55]); // rows 7..1

        stage
            .process(
                &mut image,
                Action::FastPath,
                &wrap_fastpath_orders(3, &more),
                None,
            )
            .unwrap();
        assert_eq!(pixel(&image, 10, 40), [0, 255, 255, 255]); // glyph 1 at (10, 40)
        assert_eq!(pixel(&image, 12, 40), [0, 255, 255, 255]); // glyph 2 at (12, 40)
        assert_eq!(pixel(&image, 13, 41), [0, 255, 255, 255]); // glyph 2 (1,1)
                                                               // MultiOpaqueRect rect 0 (30..33, 40..42) and rect 1 (35..38, 40..44, h=4 not 6!)
        assert_eq!(pixel(&image, 30, 40), [180, 120, 60, 255]);
        assert_eq!(pixel(&image, 35, 43), [180, 120, 60, 255]);
        assert_eq!(pixel(&image, 35, 44), [0, 0, 0, 255]);
        // PatBlt checkerboard at (40, 40): row 0 = 0xAA (col 0 bit 1 = fore, col 1 bit 0 = back), row 1 = 0x55 (swapped)
        assert_eq!(pixel(&image, 40, 40), [200, 210, 220, 255]);
        assert_eq!(pixel(&image, 41, 40), [10, 20, 30, 255]);
        assert_eq!(pixel(&image, 40, 41), [10, 20, 30, 255]);
        assert_eq!(pixel(&image, 41, 41), [200, 210, 220, 255]);
    }

    #[test]
    fn post_reactivation_redraw_uses_refresh_rectangle_with_new_share_id() {
        use ironrdp::pdu::geometry::InclusiveRectangle;
        use ironrdp::pdu::mcs::McsMessage;
        use ironrdp::pdu::rdp::headers::{ShareControlHeader, ShareControlPdu, ShareDataPdu};
        use ironrdp::svc::StaticChannelSet;

        let mut stage = ActiveStageBuilder {
            static_channels: StaticChannelSet::new(),
            user_channel_id: 1005,
            io_channel_id: 1003,
            message_channel_id: None,
            share_id: 0x10001,
            compression_type: None,
            enable_server_pointer: false,
            pointer_software_rendering: false,
        }
        .build();

        assert!(stage.reactivate(1003, 1005, 0x10002, false, false, 1600));
        let frames = stage.request_full_redraw(1920, 1080, true, false).unwrap();
        assert_eq!(frames.len(), 1);
        let McsMessage::SendDataRequest(sdr) =
            decode::<X224<McsMessage<'_>>>(&frames[0]).unwrap().0
        else {
            panic!("expected SendDataRequest");
        };
        assert_eq!(sdr.channel_id, 1003);
        let header: ShareControlHeader = decode(&sdr.user_data).unwrap();
        assert_eq!(header.share_id, 0x10002);
        let ShareControlPdu::Data(data) = header.share_control_pdu else {
            panic!("expected ShareDataHeader");
        };
        let ShareDataPdu::RefreshRectangle(refresh) = data.share_data_pdu else {
            panic!("expected RefreshRectangle, not SuppressOutput");
        };
        assert_eq!(
            refresh.areas_to_refresh,
            vec![InclusiveRectangle {
                left: 0,
                top: 0,
                right: 1919,
                bottom: 1079,
            }]
        );
        assert!(stage
            .request_full_redraw(1920, 1080, false, false)
            .unwrap()
            .is_empty());
    }

    #[test]
    fn reactivation_refresh_targets_only_legacy_non_egfx_v5_servers() {
        use ironrdp::pdu::gcc::RdpVersion;

        // xrdp v0.9 / legacy V5 server without message channel or EGFX needs RefreshRectangle.
        assert!(should_request_reactivation_refresh(
            RdpVersion::V5_PLUS,
            false,
            false,
            true,
        ));
        assert!(!should_request_reactivation_refresh(
            RdpVersion::V5_PLUS,
            false,
            false,
            false,
        ));
        // Windows 8 / Server 2012+ (message channel and/or EGFX) and Windows 10+ (V10+) must not.
        assert!(!should_request_reactivation_refresh(
            RdpVersion::V5_PLUS,
            true,
            false,
            true,
        ));
        assert!(!should_request_reactivation_refresh(
            RdpVersion::V5_PLUS,
            false,
            true,
            true,
        ));
        assert!(!should_request_reactivation_refresh(
            RdpVersion::V10,
            false,
            false,
            true,
        ));
        assert!(!should_request_reactivation_refresh(
            RdpVersion::V10_12,
            true,
            true,
            true,
        ));
    }

    #[test]
    fn gpu_delivery_never_emits_empty_snapshot_for_restarted_or_cpu_fallback_requests() {
        let mut encoder = FrameEncoder::new(1280, 800);
        let initial = encoder.snapshot_gpu(1280, 800, 0);
        assert_eq!((initial.bitmap_width, initial.bitmap_height), (0, 0));

        // 1) Restarted native viewer (after == 0) with no pending GPU frame must request redraw,
        //    never deliver a 0x0 snapshot_gpu with gpu: None.
        assert_eq!(
            gpu_delivery_action(true, false, 0, true, encoder.ready(0)),
            GpuDeliveryAction::RequestGpuRedraw
        );
        // Once a fresh GPU frame arrives, even after == 0 presents it.
        assert_eq!(
            gpu_delivery_action(true, true, 0, true, encoder.ready(0)),
            GpuDeliveryAction::PresentGpu
        );

        // 2) Non-native / CPU fallback (!native) must always switch to CPU compositing,
        //    never deliver a 0x0 snapshot_gpu or a GPU surface handle.
        for (base_delivered, has_gpu, after) in [
            (false, false, 0),
            (true, false, 0),
            (true, false, initial.sequence),
            (true, true, 0),
            (true, true, initial.sequence),
        ] {
            assert_eq!(
                gpu_delivery_action(base_delivered, has_gpu, after, false, encoder.ready(after)),
                GpuDeliveryAction::FallbackToCpu
            );
        }

        // 3) Live native viewer (after != 0) with cursor-only damage gets CursorOnly;
        //    with no damage at all waits for the next GPU frame.
        assert_eq!(
            gpu_delivery_action(
                true,
                false,
                initial.sequence,
                true,
                encoder.ready(initial.sequence),
            ),
            GpuDeliveryAction::Wait
        );
        encoder.cursor(DesktopCursor {
            kind: 1,
            width: 0,
            height: 0,
            hotspot_x: 0,
            hotspot_y: 0,
            rgba: Vec::new(),
        });
        assert_eq!(
            gpu_delivery_action(
                true,
                false,
                initial.sequence,
                true,
                encoder.ready(initial.sequence),
            ),
            GpuDeliveryAction::CursorOnly
        );
    }
}
