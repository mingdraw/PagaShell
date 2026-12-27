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
    rpc::{Client, Outgoing, Protocol},
    wire::{Reply, Request, MAX_FRAME_BYTES, VERSION},
};
use crate::api::desktop::{
    DesktopClipboardEvent, DesktopFrame, DesktopHandshake, DesktopNetworkStats,
    DesktopWorkerStarted,
};
use crate::api::page::PageGateway;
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

pub(crate) struct Worker {
    client: Client,
    job: Arc<WorkerJob>,
    exited: watch::Receiver<bool>,
    session_started: AtomicBool,
    closing: AtomicBool,
    frame: Mutex<Option<FrameReader>>,
    tunnel_bridge: Mutex<Option<tokio::task::JoinHandle<()>>>,
}

pub(crate) async fn get(id: u32) -> Option<Arc<Worker>> {
    WORKERS.lock().await.get(&id).cloned()
}

async fn take_worker(id: u32, matches: impl FnOnce(&Arc<Worker>) -> bool) -> Option<Arc<Worker>> {
    match WORKERS.lock().await.entry(id) {
        std::collections::hash_map::Entry::Occupied(entry) if matches(entry.get()) => {
            Some(entry.remove())
        }
        _ => None,
    }
}

impl Protocol {
    pub(crate) async fn get(self, id: u32) -> Option<Arc<Worker>> {
        get(id)
            .await
            .filter(|worker| worker.client.protocol == self)
    }

    pub(crate) async fn disconnect(self, id: u32) {
        crate::desktop_frame_stream::stop(id, None);
        #[cfg(any(windows, target_os = "macos", target_os = "linux"))]
        crate::desktop_texture::pagashell_rdp_texture_detach(id);
        match take_worker(id, |w| w.client.protocol == self).await {
            Some(worker) => worker.close().await,
            None if self == Self::Vnc => crate::vnc::disconnect(id).await,
            None => crate::desktop::disconnect(id).await,
        }
    }

    pub(crate) async fn open(self) -> Result<DesktopWorkerStarted> {
        let session_id = crate::desktop_frame::reserve_desktop_session_id();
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
        let client = Client::start(output, input, self);
        let observer = client.clone();
        let exited = monitor.start(async move { observer.stopped().await });
        let worker = Arc::new(Worker {
            client,
            job,
            exited,
            session_started: AtomicBool::new(false),
            closing: AtomicBool::new(false),
            frame: Mutex::new(None),
            tunnel_bridge: Mutex::new(None),
        });
        let weak = Arc::downgrade(&worker);
        WORKERS.lock().await.insert(session_id, worker);
        tokio::spawn(async move {
            time::sleep(Duration::from_secs(180)).await;
            if let Some(worker) = take_worker(session_id, |w| {
                weak.as_ptr() == Arc::as_ptr(w) && !w.session_started.load(Ordering::Acquire)
            })
            .await
            {
                worker.close().await;
            }
        });
        Ok(DesktopWorkerStarted {
            session_id,
            process_id,
        })
    }
}

impl Worker {
    fn connected(&self) -> Result<&Client> {
        if self.closing.load(Ordering::Acquire) {
            return Err(anyhow!(self.client.protocol.closed()));
        }
        Ok(&self.client)
    }

    fn start_watchdog(&self) {
        let client = self.client.clone();
        tokio::spawn(async move {
            loop {
                tokio::select! {
                    _ = client.stopped() => break,
                    _ = time::sleep(Duration::from_secs(2)) => {}
                }
                // Ordinary disconnects retain their native reason for polls.
                if client
                    .done(Request::Probe, Duration::from_secs(8))
                    .await
                    .is_err()
                {
                    break;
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

    async fn finish_handshake(
        &self,
        id: u32,
        request: impl Into<Outgoing>,
    ) -> Result<DesktopHandshake> {
        match self.connected()?.call(request, HANDSHAKE_TIMEOUT).await? {
            Reply::Handshake(mut handshake) => {
                handshake.session_id = id;
                Ok(handshake)
            }
            _ => Err(self.client.protocol_error()),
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
        self.finish_handshake(
            id,
            Outgoing::Deferred(Box::new(move || {
                Ok(Request::PrepareTunnel {
                    version: VERSION,
                    host,
                    port,
                    tunnel_handle: tunnel.share()?,
                })
            })),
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
        let request = if let Some(gateway_id) = ssh_gateway_id {
            let tunnel = self.open_ssh_tunnel(gateway_id, host, port).await?;
            Outgoing::Deferred(Box::new(move || {
                Ok(Request::VncConnectTunnel {
                    version: VERSION,
                    username,
                    password,
                    audio_playback,
                    tunnel_handle: tunnel.share()?,
                })
            }))
        } else {
            Outgoing::Ready(Request::VncConnect {
                version: VERSION,
                host,
                port,
                username,
                password,
                audio_playback,
                page_gateway,
            })
        };
        self.start(request, HANDSHAKE_TIMEOUT).await
    }

    async fn start(&self, request: impl Into<Outgoing>, timeout: Duration) -> Result<()> {
        let start_watchdog = !self.session_started.swap(true, Ordering::AcqRel);
        self.connected()?.done(request, timeout).await?;
        if start_watchdog {
            self.start_watchdog();
        }
        Ok(())
    }

    pub(crate) async fn authenticate(&self, request: Request) -> Result<()> {
        self.start(request, AUTH_TIMEOUT).await
    }

    pub(crate) fn forward_vnc_visibility(&self, session: u32) {
        let mut visibility = crate::desktop_frame_stream::watch_producer_visibility(session);
        let client = self.client.clone();
        tokio::spawn(async move {
            loop {
                let next = *visibility.receiver.borrow_and_update();
                if let Some(visible) = next {
                    if client
                        .done(Request::VncFramesVisible(visible), COMMAND_TIMEOUT)
                        .await
                        .is_err()
                    {
                        break;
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

    pub(crate) async fn frame_stream_end(&self) -> anyhow::Error {
        let mut exited = self.exited.clone();
        let _ = exited.wait_for(|exited| *exited).await;
        anyhow!(self.client.protocol.closed())
    }

    pub(crate) async fn frame(
        &self,
        texture_session: u32,
        mut after: u32,
    ) -> Result<Option<DesktopFrame>> {
        let is_vnc = self.client.protocol == Protocol::Vnc;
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
            let request = match pending_offer {
                Some(offer) => Outgoing::Deferred(Box::new(move || {
                    Ok(Request::Frame {
                        after,
                        native,
                        mapping: Some(offer.share()?),
                    })
                })),
                None => Outgoing::Ready(Request::Frame {
                    after,
                    native,
                    mapping: None,
                }),
            };
            let reply = self.connected()?.call(request, POLL_TIMEOUT).await?;
            let is_bgra = matches!(reply, Reply::BgraFrame(_));
            match reply {
                Reply::Frame(Some(mut frame)) | Reply::BgraFrame(mut frame) => {
                    if is_vnc {
                        crate::vnc::validate_desktop_size(frame.width, frame.height)
                    } else {
                        crate::rdp::validate_desktop_size(frame.width, frame.height)
                    }
                    .map_err(|_| self.client.protocol_error())?;
                    let len = usize::from(frame.bitmap_width)
                        .checked_mul(usize::from(frame.bitmap_height))
                        .and_then(|pixels| pixels.checked_mul(4))
                        .ok_or_else(|| self.client.protocol_error())?;
                    let pixels = current
                        .pixels(len, frame.sequence)
                        .map_err(|_| self.client.protocol_error())?;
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
                        .map_err(|_| self.client.protocol_error())?;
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
                _ => return Err(self.client.protocol_error()),
            }
        }
        Err(self.client.protocol_error())
    }

    pub(crate) async fn done(&self, request: Request) -> Result<()> {
        self.connected()?.done(request, COMMAND_TIMEOUT).await
    }

    pub(crate) async fn resize(&self, width: u16, height: u16) -> Result<bool> {
        match self
            .connected()?
            .call(Request::Resize { width, height }, COMMAND_TIMEOUT)
            .await?
        {
            Reply::Resize(sent) => Ok(sent),
            _ => Err(self.client.protocol_error()),
        }
    }

    pub(crate) async fn network_stats(&self) -> Result<DesktopNetworkStats> {
        match self
            .connected()?
            .call(Request::NetworkStats, COMMAND_TIMEOUT)
            .await?
        {
            Reply::NetworkStats(stats) => Ok(stats),
            _ => Err(self.client.protocol_error()),
        }
    }

    pub(crate) async fn clipboard_event(
        &self,
        after: u32,
    ) -> Result<Option<DesktopClipboardEvent>> {
        match self
            .connected()?
            .call(Request::ClipboardEvent { after }, POLL_TIMEOUT)
            .await?
        {
            Reply::Clipboard(event) => Ok(event),
            _ => Err(self.client.protocol_error()),
        }
    }

    async fn close(&self) {
        if !self.closing.swap(true, Ordering::AcqRel) {
            let _ = self.client.call(Request::Close, CLOSE_GRACE).await;
            self.client.stop(self.client.protocol.closed());
        }
        if let Some(bridge) = self.tunnel_bridge.lock().await.take() {
            bridge.abort();
        }
        let mut exited = self.exited.clone();
        let _ = time::timeout(CLOSE_WAIT, exited.wait_for(|value| *value)).await;
    }
}
