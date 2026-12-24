use std::{
    collections::HashMap,
    sync::{
        atomic::{AtomicBool, Ordering},
        Arc, LazyLock,
    },
    time::Duration,
};

use anyhow::{anyhow, Context, Result};
use tokio::{
    sync::{watch, Mutex},
    time,
};

use super::{
    handles::{FrameReader, PendingTunnel, TunnelPipe},
    rpc::{Client, Messages, RDP_MESSAGES, VNC_MESSAGES},
    wire::{Reply, Request, MAX_FRAME_BYTES, VERSION},
};
use crate::api::desktop::{
    DesktopClipboardEvent, DesktopFrame, DesktopHandshake, DesktopInputEvent, DesktopNetworkStats,
    DesktopWorkerStarted,
};
use crate::api::page::PageGateway;
use crate::api::vnc::VncInputEvent;
use crate::worker_process::{WorkerJob, WorkerProcess};

const HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(35);
// RDP authentication and activation can each take up to 30s.
const AUTH_TIMEOUT: Duration = Duration::from_secs(65);
const POLL_TIMEOUT: Duration = Duration::from_secs(3);
const COMMAND_TIMEOUT: Duration = Duration::from_secs(10);
const CLOSE_GRACE: Duration = Duration::from_millis(1200);
const CLOSE_WAIT: Duration = Duration::from_millis(350);
const INITIAL_FRAME_BYTES: usize = 4 * 1024 * 1024;

static WORKERS: LazyLock<Mutex<HashMap<u32, Arc<Worker>>>> = LazyLock::new(Default::default);
static VNC_WORKERS: LazyLock<Mutex<HashMap<u32, Arc<Worker>>>> = LazyLock::new(Default::default);

pub(crate) struct Worker {
    client: Client,
    messages: Messages,
    job: Arc<WorkerJob>,
    exited: watch::Receiver<bool>,
    session_started: AtomicBool,
    closing: AtomicBool,
    frame: Mutex<Option<FrameReader>>,
    tunnel_bridge: Mutex<Option<tokio::task::JoinHandle<()>>>,
}

async fn spawn_worker(
    messages: Messages,
    session_id: u32,
    registry: &'static LazyLock<Mutex<HashMap<u32, Arc<Worker>>>>,
) -> Result<DesktopWorkerStarted> {
    let WorkerProcess {
        process_id,
        input,
        output,
        job,
        monitor,
    } = WorkerProcess::spawn(
        "--pagashell-rdp-worker",
        crate::desktop_diagnostics::frame_metrics_enabled(),
    )?;
    let client = Client::start_with_messages(output, input, messages);
    let observer = client.clone();
    let exited = monitor.start(async move { observer.stopped().await });
    let worker = Arc::new(Worker {
        client,
        messages,
        job,
        exited,
        session_started: AtomicBool::new(false),
        closing: AtomicBool::new(false),
        frame: Mutex::new(None),
        tunnel_bridge: Mutex::new(None),
    });
    let weak = Arc::downgrade(&worker);
    registry.lock().await.insert(session_id, worker);
    tokio::spawn(async move {
        time::sleep(Duration::from_secs(180)).await;
        if let Some(worker) = weak.upgrade() {
            if !worker.session_started.load(Ordering::Acquire) {
                let removed = registry.lock().await.remove(&session_id);
                if let Some(worker) = removed {
                    worker.close().await;
                }
            }
        }
    });
    Ok(DesktopWorkerStarted {
        session_id,
        process_id,
    })
}

pub(crate) async fn open() -> Result<DesktopWorkerStarted> {
    spawn_worker(RDP_MESSAGES, crate::desktop::reserve_session_id(), &WORKERS).await
}

pub(crate) async fn open_vnc() -> Result<DesktopWorkerStarted> {
    spawn_worker(VNC_MESSAGES, crate::vnc::reserve_session_id(), &VNC_WORKERS).await
}

pub(crate) async fn get(id: u32) -> Option<Arc<Worker>> {
    WORKERS.lock().await.get(&id).cloned()
}

pub(crate) async fn remove(id: u32) -> Option<Arc<Worker>> {
    WORKERS.lock().await.remove(&id)
}

pub(crate) async fn get_vnc(id: u32) -> Option<Arc<Worker>> {
    VNC_WORKERS.lock().await.get(&id).cloned()
}

pub(crate) async fn remove_vnc(id: u32) -> Option<Arc<Worker>> {
    VNC_WORKERS.lock().await.remove(&id)
}

impl Worker {
    async fn call(&self, request: Request, timeout: Duration) -> Result<Reply> {
        if self.closing.load(Ordering::Acquire) {
            return Err(anyhow!(self.messages.closed));
        }
        self.client.call(request, timeout).await
    }

    async fn call_prepared(
        &self,
        request: Request,
        prepare: impl FnOnce(&mut Request) -> Result<()> + Send + 'static,
        timeout: Duration,
    ) -> Result<Reply> {
        if self.closing.load(Ordering::Acquire) {
            return Err(anyhow!(self.messages.closed));
        }
        self.client.call_prepared(request, prepare, timeout).await
    }

    fn protocol_error(&self) -> anyhow::Error {
        self.client.stop(self.messages.invalid_reply);
        anyhow!(self.messages.invalid_reply)
    }

    fn start_watchdog(&self) {
        let client = self.client.clone();
        let invalid_reply = self.messages.invalid_reply;
        tokio::spawn(async move {
            loop {
                tokio::select! {
                    _ = client.stopped() => break,
                    _ = time::sleep(Duration::from_secs(2)) => {}
                }
                match client.call(Request::Probe, Duration::from_secs(8)).await {
                    Ok(Reply::Done) => {}
                    Ok(_) => {
                        client.stop(invalid_reply);
                        break;
                    }
                    // Ordinary session disconnects retain their native reason
                    // for polls. An IPC timeout already stops the process.
                    Err(_) => break,
                }
            }
        });
    }

    async fn open_ssh_tunnel(
        &self,
        ssh_gateway_id: u32,
        host: String,
        port: u16,
    ) -> Result<PendingTunnel> {
        let upstream = crate::api::ssh::desktop_tunnel(ssh_gateway_id, host, port).await?;
        let pipe = TunnelPipe::create().context("无法创建网关隧道管道")?;
        let (tunnel, task) = pipe.bridge(&self.job, upstream).await?;
        let mut bridge = self.tunnel_bridge.lock().await;
        if let Some(previous) = bridge.replace(task) {
            previous.abort();
        }
        Ok(tunnel)
    }

    async fn finish_handshake(&self, id: u32, request: Request) -> Result<DesktopHandshake> {
        match self.call(request, HANDSHAKE_TIMEOUT).await? {
            Reply::Handshake(mut handshake) => {
                handshake.session_id = id;
                Ok(handshake)
            }
            _ => Err(self.protocol_error()),
        }
    }

    async fn finish_handshake_prepared(
        &self,
        id: u32,
        request: Request,
        prepare: impl FnOnce(&mut Request) -> Result<()> + Send + 'static,
    ) -> Result<DesktopHandshake> {
        match self
            .call_prepared(request, prepare, HANDSHAKE_TIMEOUT)
            .await?
        {
            Reply::Handshake(mut handshake) => {
                handshake.session_id = id;
                Ok(handshake)
            }
            _ => Err(self.protocol_error()),
        }
    }

    pub(crate) async fn handshake(
        &self,
        id: u32,
        host: String,
        port: u16,
    ) -> Result<DesktopHandshake> {
        self.finish_handshake(
            id,
            Request::Prepare {
                version: VERSION,
                host,
                port,
            },
        )
        .await
    }

    pub(crate) async fn handshake_via_page(
        &self,
        id: u32,
        host: String,
        port: u16,
        gateway: PageGateway,
    ) -> Result<DesktopHandshake> {
        self.finish_handshake(
            id,
            Request::PreparePage {
                version: VERSION,
                host,
                port,
                gateway,
            },
        )
        .await
    }

    pub(crate) async fn handshake_via_ssh(
        &self,
        id: u32,
        host: String,
        port: u16,
        ssh_gateway_id: u32,
    ) -> Result<DesktopHandshake> {
        let tunnel = self
            .open_ssh_tunnel(ssh_gateway_id, host.clone(), port)
            .await?;
        self.finish_handshake_prepared(
            id,
            Request::PrepareTunnel {
                version: VERSION,
                host,
                port,
                tunnel_handle: 0,
            },
            move |request| {
                let Request::PrepareTunnel { tunnel_handle, .. } = request else {
                    unreachable!();
                };
                *tunnel_handle = tunnel.share()?;
                Ok(())
            },
        )
        .await
    }

    #[allow(clippy::too_many_arguments)]
    pub(crate) async fn vnc_connect(
        &self,
        host: String,
        port: u16,
        username: String,
        password: String,
        audio_playback: bool,
        ssh_gateway_id: Option<u32>,
        page_gateway: Option<PageGateway>,
    ) -> Result<()> {
        let reply = if let Some(gateway_id) = ssh_gateway_id {
            let tunnel = self.open_ssh_tunnel(gateway_id, host, port).await?;
            let start_watchdog = !self.session_started.swap(true, Ordering::AcqRel);
            let reply = self
                .call_prepared(
                    Request::VncConnectTunnel {
                        version: VERSION,
                        username,
                        password,
                        audio_playback,
                        tunnel_handle: 0,
                    },
                    move |request| {
                        let Request::VncConnectTunnel { tunnel_handle, .. } = request else {
                            unreachable!();
                        };
                        *tunnel_handle = tunnel.share()?;
                        Ok(())
                    },
                    HANDSHAKE_TIMEOUT,
                )
                .await?;
            (reply, start_watchdog)
        } else {
            let request = Request::VncConnect {
                version: VERSION,
                host,
                port,
                username,
                password,
                audio_playback,
                page_gateway,
            };
            let start_watchdog = !self.session_started.swap(true, Ordering::AcqRel);
            (self.call(request, HANDSHAKE_TIMEOUT).await?, start_watchdog)
        };
        let (reply, start_watchdog) = reply;
        match reply {
            Reply::Done => {}
            _ => return Err(self.protocol_error()),
        }
        if start_watchdog {
            self.start_watchdog();
        }
        Ok(())
    }

    pub(crate) async fn authenticate(
        &self,
        fingerprint: String,
        username: String,
        password: String,
        domain: String,
        preferences: crate::rdp::ClientPreferences,
        gpu_adapter_luid: Option<u64>,
    ) -> Result<()> {
        let start_watchdog = !self.session_started.swap(true, Ordering::AcqRel);
        match self
            .call(
                Request::Authenticate {
                    fingerprint,
                    username,
                    password,
                    domain,
                    preferences,
                    gpu_adapter_luid,
                },
                AUTH_TIMEOUT,
            )
            .await?
        {
            Reply::Done => {}
            _ => return Err(self.protocol_error()),
        }
        if start_watchdog {
            self.start_watchdog();
        }
        Ok(())
    }

    pub(crate) async fn vnc_frame(&self, session: u32, after: u32) -> Result<Option<DesktopFrame>> {
        self.frame_inner(session, true, after).await
    }

    pub(crate) fn forward_vnc_visibility(&self, session: u32) {
        let mut visibility = crate::desktop_frame_stream::watch_producer_visibility(session);
        let client = self.client.clone();
        let invalid_reply = self.messages.invalid_reply;
        tokio::spawn(async move {
            loop {
                let next = *visibility.receiver.borrow_and_update();
                if let Some(visible) = next {
                    match client
                        .call(Request::VncFramesVisible(visible), COMMAND_TIMEOUT)
                        .await
                    {
                        Ok(Reply::Done) => {}
                        Ok(_) => {
                            client.stop(invalid_reply);
                            break;
                        }
                        Err(_) => break,
                    }
                }
                tokio::select! {
                    _ = client.stopped() => break,
                    changed = visibility.receiver.changed() => {
                        if changed.is_err() { break; }
                    }
                }
            }
        });
    }

    pub(crate) async fn frame(&self, session: u32, after: u32) -> Result<Option<DesktopFrame>> {
        self.frame_inner(session, false, after).await
    }

    pub(crate) async fn frame_stream_end(&self) -> anyhow::Error {
        let mut exited = self.exited.clone();
        let _ = exited.wait_for(|exited| *exited).await;
        anyhow!(self.messages.closed)
    }

    async fn frame_inner(
        &self,
        texture_session: u32,
        is_vnc: bool,
        mut after: u32,
    ) -> Result<Option<DesktopFrame>> {
        let mut slot = self.frame.lock().await;
        // If this call is cancelled, retire its slot. A later call offers a
        // new mapping instead of reading bytes an in-flight request still owns.
        let mut buffer = slot.take();
        let mut desired = INITIAL_FRAME_BYTES;
        for _ in 0..5 {
            let (current, pending_offer) = match buffer.take() {
                Some(current) => (current, None),
                None => {
                    let current = FrameReader::new(desired)?;
                    let pending = current.pending_offer(&self.job);
                    (current, Some(pending))
                }
            };
            let native = crate::desktop_texture::Presenter::for_session(texture_session).is_some();
            let request = Request::Frame {
                after,
                native,
                mapping: None,
            };
            let reply = if let Some(pending) = pending_offer {
                self.call_prepared(
                    request,
                    move |request| {
                        let Request::Frame { mapping, .. } = request else {
                            unreachable!();
                        };
                        *mapping = Some(pending.share()?);
                        Ok(())
                    },
                    POLL_TIMEOUT,
                )
                .await?
            } else {
                self.call(request, POLL_TIMEOUT).await?
            };
            match reply {
                reply @ (Reply::Frame(Some(_)) | Reply::BgraFrame(_)) => {
                    let is_bgra = matches!(reply, Reply::BgraFrame(_));
                    let (Reply::Frame(Some(mut frame)) | Reply::BgraFrame(mut frame)) = reply
                    else {
                        unreachable!();
                    };
                    if is_vnc {
                        crate::vnc::validate_desktop_size(frame.width, frame.height)
                    } else {
                        crate::rdp::validate_desktop_size(frame.width, frame.height)
                    }
                    .map_err(|_| self.protocol_error())?;
                    let len = usize::from(frame.bitmap_width)
                        .checked_mul(usize::from(frame.bitmap_height))
                        .and_then(|pixels| pixels.checked_mul(4))
                        .ok_or_else(|| self.protocol_error())?;
                    let pixels = current
                        .pixels(len, frame.sequence)
                        .map_err(|_| self.protocol_error())?;
                    if let Some(presenter) =
                        crate::desktop_texture::Presenter::for_session(texture_session)
                    {
                        desired = current.capacity();
                        let result = crate::desktop_texture::run_upload(
                            texture_session,
                            presenter,
                            is_vnc,
                            move |presenter| {
                                // Keep this mapping alive until the upload returns.
                                // A failed/abandoned upload will never recycle it.
                                let pixels = current.pixels(len, frame.sequence).map_err(|_| ())?;
                                if is_bgra {
                                    presenter.submit_bgra(&mut frame, pixels)?;
                                } else {
                                    presenter.submit(&mut frame, pixels)?;
                                }
                                Ok((frame, current))
                            },
                        )
                        .await;
                        match result {
                            Ok((frame, current)) => {
                                *slot = Some(current);
                                return Ok(Some(frame));
                            }
                            Err(()) => {
                                // Dart skipped the GPU updates; its CPU atlas
                                // needs a full base from a different mapping.
                                after = 0;
                                continue;
                            }
                        }
                    }
                    if native {
                        // The presenter vanished during the poll. Recover a
                        // full image before returning to the Flutter atlas.
                        after = 0;
                        buffer = Some(current);
                        continue;
                    }
                    frame.rgba = if is_bgra {
                        pixels
                            .as_chunks::<4>()
                            .0
                            .iter()
                            .copied()
                            .map(|[b, g, r, a]| [r, g, b, a])
                            .collect::<Vec<_>>()
                            .into_flattened()
                    } else {
                        pixels.to_vec()
                    };
                    *slot = Some(current);
                    return Ok(Some(frame));
                }
                Reply::Frame(None) => {
                    *slot = Some(current);
                    return Ok(None);
                }
                #[cfg(windows)]
                Reply::GpuFrame { mut frame, surface } => {
                    crate::rdp::validate_desktop_size(frame.width, frame.height)
                        .map_err(|_| self.protocol_error())?;
                    let submitted = if let Some(presenter) =
                        crate::desktop_texture::Presenter::for_session(texture_session)
                    {
                        crate::desktop_texture::run_gpu_upload(
                            texture_session,
                            presenter,
                            move |presenter| {
                                presenter.submit_gpu(
                                    &mut frame,
                                    crate::desktop_texture::GPU_SURFACE_DXGI_SHARED_HANDLE,
                                    surface.handle,
                                    surface.generation,
                                )?;
                                Ok(frame)
                            },
                        )
                        .await
                    } else {
                        Err(())
                    };
                    match submitted {
                        Ok(frame) => {
                            *slot = Some(current);
                            return Ok(Some(frame));
                        }
                        Err(()) => {
                            let _ = self.done(Request::DisableGpu).await;
                            desired = current.capacity();
                            after = 0;
                            continue;
                        }
                    }
                }
                Reply::NeedFrameSpace(required)
                    if (required as usize) > current.capacity()
                        && required as usize <= MAX_FRAME_BYTES =>
                {
                    desired = (required as usize).next_power_of_two();
                    // The next request reuses the caller's base sequence, so
                    // abandoning an oversized snapshot cannot lose damage.
                }
                _ => return Err(self.protocol_error()),
            }
        }
        Err(self.protocol_error())
    }

    async fn done(&self, request: Request) -> Result<()> {
        match self.call(request, COMMAND_TIMEOUT).await? {
            Reply::Done => Ok(()),
            _ => Err(self.protocol_error()),
        }
    }

    #[allow(clippy::too_many_arguments)]
    pub(crate) async fn vnc_input(
        &self,
        kind: u8,
        code: u32,
        flags: u16,
        x: u16,
        y: u16,
        text: String,
    ) -> Result<()> {
        self.done(Request::VncInput {
            kind,
            code,
            flags,
            x,
            y,
            text,
        })
        .await
    }

    pub(crate) async fn vnc_input_batch(&self, events: Vec<VncInputEvent>) -> Result<()> {
        self.done(Request::VncInputBatch(events)).await
    }

    pub(crate) async fn input(
        &self,
        kind: u8,
        code: u16,
        flags: u16,
        x: u16,
        y: u16,
        text: String,
    ) -> Result<()> {
        self.done(Request::Input {
            kind,
            code,
            flags,
            x,
            y,
            text,
        })
        .await
    }

    pub(crate) async fn input_batch(&self, events: Vec<DesktopInputEvent>) -> Result<()> {
        self.done(Request::InputBatch(events)).await
    }

    pub(crate) async fn resize(&self, width: u16, height: u16) -> Result<bool> {
        match self
            .call(Request::Resize { width, height }, COMMAND_TIMEOUT)
            .await?
        {
            Reply::Resize(sent) => Ok(sent),
            _ => Err(self.protocol_error()),
        }
    }

    pub(crate) async fn network_stats(&self) -> Result<DesktopNetworkStats> {
        match self.call(Request::NetworkStats, COMMAND_TIMEOUT).await? {
            Reply::NetworkStats(stats) => Ok(stats),
            _ => Err(self.protocol_error()),
        }
    }

    pub(crate) async fn set_audio_playback(&self, enabled: bool) -> Result<()> {
        self.done(Request::SetAudioPlayback(enabled)).await
    }

    pub(crate) async fn set_quality_mode(&self, mode: u8) -> Result<()> {
        self.done(Request::SetQualityMode { mode }).await
    }

    pub(crate) async fn clipboard_active(&self, active: bool, directory: String) -> Result<()> {
        self.done(Request::ClipboardActive { active, directory })
            .await
    }

    pub(crate) async fn clipboard_update(
        &self,
        text: Option<String>,
        files: Vec<String>,
    ) -> Result<()> {
        self.done(Request::ClipboardUpdate { text, files }).await
    }

    pub(crate) async fn clipboard_event(
        &self,
        after: u32,
    ) -> Result<Option<DesktopClipboardEvent>> {
        match self
            .call(Request::ClipboardEvent { after }, POLL_TIMEOUT)
            .await?
        {
            Reply::Clipboard(event) => Ok(event),
            _ => Err(self.protocol_error()),
        }
    }

    pub(crate) async fn clipboard_cancel(&self) -> Result<()> {
        self.done(Request::ClipboardCancel).await
    }

    pub(crate) async fn clipboard_request(
        &self,
        offer_id: u32,
        file_list_only: bool,
    ) -> Result<()> {
        self.done(Request::ClipboardReadOffer {
            offer_id,
            file_list_only,
        })
        .await
    }

    pub(crate) async fn clipboard_prepare_paste(&self) -> Result<()> {
        self.done(Request::ClipboardPreparePaste).await
    }

    pub(crate) async fn close(&self) {
        if !self.closing.swap(true, Ordering::AcqRel) {
            let _ = self.client.call(Request::Close, CLOSE_GRACE).await;
            self.client.stop(self.messages.closed);
        }
        if let Some(bridge) = self.tunnel_bridge.lock().await.take() {
            bridge.abort();
        }
        let mut exited = self.exited.clone();
        let _ = time::timeout(CLOSE_WAIT, exited.wait_for(|value| *value)).await;
    }
}
