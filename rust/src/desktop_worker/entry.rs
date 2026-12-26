use std::sync::Arc;

use anyhow::{anyhow, bail, Context, Result};
use tokio::{
    io::{AsyncRead, AsyncWrite},
    sync::{Mutex, Semaphore},
};

use super::{
    handles::{accept_tunnel, FrameWriter},
    wire::{self, Packet, Reply, Request, MAX_FRAME_BYTES, MAX_IN_FLIGHT, VERSION},
};
use crate::{desktop, vnc};

#[derive(Clone, Copy)]
enum SessionKind {
    Rdp(u32),
    Vnc(u32),
}

#[derive(Default)]
struct FrameResources {
    mapping: Option<FrameWriter>,
    // The parent completes its consumer-owned GPU copy before polling again.
    // Keeping this lease prevents the compositor from writing that slot early.
    gpu: Option<(u32, Box<dyn ironrdp_egfx::gpu::GpuPresentedFrame>)>,
}

impl SessionKind {
    async fn disconnect(self) {
        match self {
            Self::Rdp(id) => desktop::disconnect_worker(id).await,
            Self::Vnc(id) => vnc::disconnect_worker(id).await,
        }
    }
}

/// Called by the platform runner before it creates a Flutter engine.
#[no_mangle]
pub extern "system" fn pagashell_rdp_worker_main() -> isize {
    #[cfg(unix)]
    if super::handles::initialize().is_err() {
        return 1;
    }
    crate::worker_process::run(async { serve(tokio::io::stdin(), tokio::io::stdout()).await })
}

async fn serve<R, W>(input: R, mut output: W) -> Result<()>
where
    R: AsyncRead + Unpin,
    W: AsyncWrite + Unpin + Send + 'static,
{
    let mut input = tokio::io::BufReader::with_capacity(8192, input);
    let first = wire::read_request(&mut input).await?;
    let session = match first.body {
        Request::Prepare {
            version,
            host,
            port,
        } if version == VERSION => {
            prepare_rdp(&mut output, first.id, desktop::prepare(host, port, None)).await?
        }
        Request::PreparePage {
            version,
            host,
            port,
            gateway,
        } if version == VERSION => {
            prepare_rdp(
                &mut output,
                first.id,
                desktop::prepare_with_page(host, port, None, Some(gateway)),
            )
            .await?
        }
        Request::PrepareTunnel {
            version,
            host,
            port,
            tunnel_handle,
        } if version == VERSION => match accept_tunnel(tunnel_handle) {
            Ok(pipe) => {
                prepare_rdp(
                    &mut output,
                    first.id,
                    desktop::prepare_transport(host, port, desktop::Transport::Pipe(pipe)),
                )
                .await?
            }
            Err(error) => {
                wire::write(
                    &mut output,
                    Packet {
                        id: first.id,
                        body: error_reply(error),
                    },
                )
                .await?;
                return Ok(());
            }
        },
        Request::VncConnect {
            version,
            host,
            port,
            username,
            password,
            audio_playback,
            page_gateway,
        } if version == VERSION => {
            connect_vnc(
                &mut output,
                first.id,
                vnc::connect(
                    host,
                    port,
                    username,
                    password,
                    audio_playback,
                    None,
                    page_gateway,
                ),
            )
            .await?
        }
        Request::VncConnectTunnel {
            version,
            username,
            password,
            audio_playback,
            tunnel_handle,
        } if version == VERSION => match accept_tunnel(tunnel_handle) {
            Ok(pipe) => {
                connect_vnc(
                    &mut output,
                    first.id,
                    vnc::connect_transport(
                        username,
                        password,
                        audio_playback,
                        desktop::Transport::Pipe(pipe),
                    ),
                )
                .await?
            }
            Err(error) => {
                wire::write(
                    &mut output,
                    Packet {
                        id: first.id,
                        body: error_reply(error),
                    },
                )
                .await?;
                return Ok(());
            }
        },
        Request::Close => {
            wire::write(
                &mut output,
                Packet {
                    id: first.id,
                    body: Reply::Done,
                },
            )
            .await?;
            return Ok(());
        }
        _ => {
            wire::write(
                &mut output,
                Packet {
                    id: first.id,
                    body: Reply::Error("桌面会话进程协议版本不兼容".into()),
                },
            )
            .await?;
            return Ok(());
        }
    };
    let Some(session) = session else {
        return Ok(());
    };
    let output = Arc::new(Mutex::new(output));
    let framebuffer = Arc::new(Mutex::new(FrameResources::default()));
    let limit = Arc::new(Semaphore::new(MAX_IN_FLIGHT));
    let result: Result<()> = async {
        loop {
            let packet = wire::read_request(&mut input).await?;
            if matches!(packet.body, Request::Close) {
                session.disconnect().await;
                wire::write(
                    &mut *output.lock().await,
                    Packet {
                        id: packet.id,
                        body: Reply::Done,
                    },
                )
                .await?;
                return Ok(());
            }
            let permit = limit
                .clone()
                .acquire_owned()
                .await
                .context("桌面会话进程已关闭")?;
            let output = output.clone();
            let framebuffer = framebuffer.clone();
            // The frame/clipboard long polls must not hold back input or close.
            tokio::spawn(async move {
                let response = invoke(session, packet.body, &framebuffer)
                    .await
                    .unwrap_or_else(error_reply);
                // Take the output lock only after the native call has completed.
                let _ = wire::write_reply(
                    &mut *output.lock().await,
                    Packet {
                        id: packet.id,
                        body: response,
                    },
                )
                .await;
                drop(permit);
            });
        }
    }
    .await;
    session.disconnect().await;
    result
}

async fn prepare_rdp<W: AsyncWrite + Unpin>(
    output: &mut W,
    packet_id: u32,
    future: impl std::future::Future<Output = Result<crate::api::desktop::DesktopHandshake>>,
) -> Result<Option<SessionKind>> {
    match future.await {
        Ok(handshake) => {
            let session_id = handshake.session_id;
            wire::write(
                output,
                Packet {
                    id: packet_id,
                    body: Reply::Handshake(handshake),
                },
            )
            .await?;
            Ok(Some(SessionKind::Rdp(session_id)))
        }
        Err(error) => {
            wire::write(
                output,
                Packet {
                    id: packet_id,
                    body: error_reply(error),
                },
            )
            .await?;
            Ok(None)
        }
    }
}

async fn connect_vnc<W: AsyncWrite + Unpin>(
    output: &mut W,
    packet_id: u32,
    future: impl std::future::Future<Output = Result<u32>>,
) -> Result<Option<SessionKind>> {
    match future.await {
        Ok(session_id) => {
            wire::write(
                output,
                Packet {
                    id: packet_id,
                    body: Reply::Done,
                },
            )
            .await?;
            Ok(Some(SessionKind::Vnc(session_id)))
        }
        Err(error) => {
            wire::write(
                output,
                Packet {
                    id: packet_id,
                    body: error_reply(error),
                },
            )
            .await?;
            Ok(None)
        }
    }
}

fn error_reply(error: anyhow::Error) -> Reply {
    // These messages are already filtered by the desktop API. Keep the error
    // stage and code so Dart can still distinguish bad credentials.
    Reply::Error(format!("{error:#}"))
}

async fn invoke(
    session: SessionKind,
    command: Request,
    target: &Mutex<FrameResources>,
) -> Result<Reply> {
    match (session, command) {
        (
            SessionKind::Rdp(session_id),
            Request::Authenticate {
                fingerprint,
                username,
                password,
                domain,
                preferences,
                gpu_adapter_luid,
            },
        ) => {
            // A CVPixelBuffer pointer is local to its process. Unix workers
            // send packed damage via shared memory, retaining hardware decode.
            desktop::authenticate_with_gpu(
                session_id,
                fingerprint,
                username,
                password,
                domain,
                preferences,
                if cfg!(windows) {
                    gpu_adapter_luid
                } else {
                    None
                },
            )
            .await?;
        }
        (SessionKind::Rdp(session_id), Request::DisableGpu) => {
            desktop::disable_gpu(session_id).await;
        }
        (
            session,
            Request::Frame {
                after,
                native,
                mapping,
            },
        ) => {
            let mut target = target.lock().await;
            // A retry with after=0 can follow a failed or timed out copy.
            // Only the acknowledged frame permits the writer to reuse its slot.
            if target
                .gpu
                .as_ref()
                .is_some_and(|(sequence, _)| *sequence == after)
            {
                target.gpu = None;
            }
            if let Some(offer) = mapping {
                target.mapping = Some(FrameWriter::accept(offer)?);
            }
            let destination = target.mapping.as_ref().map(FrameWriter::destination);
            let (mut frame, gpu, is_bgra, published, need_space) = match session {
                SessionKind::Rdp(session_id) => {
                    let mode = if native {
                        crate::desktop_frame::SnapshotMode::NativePacked
                    } else {
                        crate::desktop_frame::SnapshotMode::FlutterAtlas
                    };
                    let Some(delivery) =
                        desktop::frame_delivery(session_id, after, mode, destination).await?
                    else {
                        return Ok(Reply::Frame(None));
                    };
                    (
                        delivery.frame,
                        delivery.gpu,
                        false,
                        delivery.published,
                        delivery.need_space,
                    )
                }
                #[cfg(any(windows, target_os = "macos"))]
                SessionKind::Vnc(session_id) if native => {
                    let Some((frame, is_bgra, published, need_space)) =
                        vnc::frame_native_into(session_id, after, destination).await?
                    else {
                        return Ok(Reply::Frame(None));
                    };
                    (frame, None, is_bgra, published, need_space)
                }
                SessionKind::Vnc(session_id) => {
                    let Some((frame, published, need_space)) =
                        vnc::frame_into(session_id, after, destination).await?
                    else {
                        return Ok(Reply::Frame(None));
                    };
                    (frame, None, false, published, need_space)
                }
            };
            if let Some(required) = need_space {
                if required > MAX_FRAME_BYTES {
                    bail!("桌面会话进程画面超限");
                }
                return Ok(Reply::NeedFrameSpace(required as u32));
            }
            #[cfg(unix)]
            if gpu.is_some() {
                bail!("桌面会话进程画面无效");
            }
            #[cfg(windows)]
            if let Some(gpu_frame) = gpu {
                let surface = tokio::task::spawn_blocking(move || {
                    if !gpu_frame.wait_ready() {
                        return None;
                    }
                    let d3d = gpu_frame
                        .as_any()
                        .downcast_ref::<ironrdp_egfx_native::D3D11PresentedFrame>()?;
                    let offer = wire::GpuSurfaceOffer {
                        handle: d3d.shared_handle(),
                        generation: d3d.generation(),
                    };
                    Some((gpu_frame, offer))
                })
                .await?;
                if let Some((lease, surface)) = surface {
                    target.gpu = Some((frame.sequence, lease));
                    return Ok(Reply::GpuFrame { frame, surface });
                }
                if let SessionKind::Rdp(id) = session {
                    desktop::disable_gpu(id).await;
                }
                return Ok(Reply::Frame(None));
            }
            if published || !frame.rgba.is_empty() {
                // A fresh CPU frame after fallback no longer uses the GPU ring.
                target.gpu = None;
            }
            if !published {
                let target = target
                    .mapping
                    .as_mut()
                    .ok_or_else(|| anyhow!("桌面会话进程缺少帧缓冲"))?;
                if frame.rgba.len() > target.capacity() {
                    if frame.rgba.len() > MAX_FRAME_BYTES {
                        bail!("桌面会话进程画面超限");
                    }
                    return Ok(Reply::NeedFrameSpace(frame.rgba.len() as u32));
                }
                let pixels = std::mem::take(&mut frame.rgba);
                target.publish(&pixels, frame.sequence);
            }
            return Ok(if is_bgra {
                Reply::BgraFrame(frame)
            } else {
                Reply::Frame(Some(frame))
            });
        }
        (
            SessionKind::Rdp(session_id),
            Request::Input {
                kind,
                code,
                flags,
                x,
                y,
                text,
            },
        ) => {
            desktop::input(session_id, kind, code, flags, x, y, text).await?;
        }
        (
            SessionKind::Vnc(session_id),
            Request::VncInput {
                kind,
                code,
                flags,
                x,
                y,
                text,
            },
        ) => {
            vnc::input(session_id, kind, code, flags, x, y, text).await?;
        }
        (SessionKind::Vnc(session_id), Request::VncInputBatch(events)) => {
            vnc::input_batch(session_id, events).await?;
        }
        (SessionKind::Vnc(session_id), Request::VncFramesVisible(visible)) => {
            crate::desktop_frame_stream::set_producer_visible(session_id, visible);
        }
        (SessionKind::Rdp(session_id), Request::InputBatch(events)) => {
            desktop::input_batch(session_id, events).await?;
        }
        (SessionKind::Rdp(session_id), Request::Resize { width, height }) => {
            return Ok(Reply::Resize(
                desktop::resize(session_id, width, height).await?,
            ));
        }
        (SessionKind::Vnc(session_id), Request::Resize { width, height }) => {
            return Ok(Reply::Resize(vnc::resize(session_id, width, height).await?));
        }
        (SessionKind::Rdp(session_id), Request::NetworkStats) => {
            return Ok(Reply::NetworkStats(
                desktop::network_stats(session_id).await?,
            ));
        }
        (SessionKind::Vnc(session_id), Request::NetworkStats) => {
            return Ok(Reply::NetworkStats(vnc::network_stats(session_id).await?));
        }
        (SessionKind::Rdp(session_id), Request::SetAudioPlayback(enabled)) => {
            desktop::set_audio_playback(session_id, enabled).await?;
        }
        (SessionKind::Vnc(session_id), Request::SetAudioPlayback(enabled)) => {
            vnc::set_audio_playback(session_id, enabled).await?;
        }
        (SessionKind::Rdp(session_id), Request::SetQualityMode { mode }) => {
            desktop::set_quality_mode(session_id, mode).await?;
        }
        (SessionKind::Vnc(session_id), Request::SetQualityMode { mode }) => {
            vnc::set_quality_mode(session_id, mode).await?;
        }
        (SessionKind::Rdp(session_id), Request::ClipboardActive { active, directory }) => {
            desktop::clipboard_active(session_id, active, directory).await?;
        }
        (SessionKind::Vnc(session_id), Request::ClipboardActive { active, .. }) => {
            vnc::clipboard_active(session_id, active).await?;
        }
        (SessionKind::Rdp(session_id), Request::ClipboardUpdate { text, files }) => {
            desktop::clipboard_update(session_id, text, files).await?;
        }
        (SessionKind::Vnc(session_id), Request::ClipboardUpdate { text, .. }) => {
            vnc::clipboard_update(session_id, text).await?;
        }
        (SessionKind::Rdp(session_id), Request::ClipboardEvent { after }) => {
            return Ok(Reply::Clipboard(
                desktop::clipboard_event(session_id, after).await?,
            ));
        }
        (SessionKind::Vnc(session_id), Request::ClipboardEvent { after }) => {
            return Ok(Reply::Clipboard(
                vnc::clipboard_event(session_id, after).await?,
            ));
        }
        (
            SessionKind::Rdp(session_id),
            Request::ClipboardReadOffer {
                offer_id,
                file_list_only,
            },
        ) => {
            desktop::clipboard_request(session_id, offer_id, file_list_only).await?;
        }
        (
            SessionKind::Vnc(session_id),
            Request::ClipboardReadOffer {
                offer_id,
                file_list_only: false,
            },
        ) => {
            vnc::clipboard_request(session_id, offer_id).await?;
        }
        (SessionKind::Vnc(session_id), Request::ClipboardPreparePaste) => {
            vnc::clipboard_prepare_paste(session_id).await?;
        }
        (SessionKind::Rdp(session_id), Request::ClipboardCancel) => {
            desktop::clipboard_cancel(session_id).await?;
        }
        (SessionKind::Vnc(session_id), Request::ClipboardCancel) => {
            vnc::clipboard_cancel(session_id).await?;
        }
        (SessionKind::Rdp(session_id), Request::Probe) => desktop::probe(session_id).await?,
        (SessionKind::Vnc(session_id), Request::Probe) => vnc::probe(session_id).await?,
        _ => bail!("桌面会话进程状态无效"),
    }
    Ok(Reply::Done)
}
