use std::{collections::HashMap, time::Duration};

use anyhow::{anyhow, Result};
use tokio::{
    io::{AsyncRead, AsyncWrite},
    sync::{mpsc, oneshot, watch},
    time,
};

use super::wire::{self, Packet, Reply, Request, MAX_IN_FLIGHT};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Protocol {
    Rdp,
    Vnc,
}

impl Protocol {
    fn exited(self) -> &'static str {
        match self {
            Self::Rdp => "RDP 会话进程已退出，请重新连接",
            Self::Vnc => "VNC 会话进程已退出，请重新连接",
        }
    }

    fn stalled(self) -> &'static str {
        match self {
            Self::Rdp => "RDP 会话进程无响应，请重新连接",
            Self::Vnc => "VNC 会话进程无响应，请重新连接",
        }
    }

    fn invalid_reply(self) -> &'static str {
        match self {
            Self::Rdp => "RDP 会话进程通信失败，请重新连接",
            Self::Vnc => "VNC 会话进程通信失败，请重新连接",
        }
    }

    pub(super) fn closed(self) -> &'static str {
        match self {
            Self::Rdp => "RDP 会话已关闭",
            Self::Vnc => "VNC 会话已关闭",
        }
    }
}

#[derive(Clone)]
pub(super) struct Client {
    tx: mpsc::Sender<Call>,
    terminal: watch::Sender<Option<&'static str>>,
    pub protocol: Protocol,
}

// Transfer OS handles only after the writer accepts a live request.
// Ordinary commands stay inline and need no allocation.
pub(super) enum Outgoing {
    Ready(Request),
    Deferred(Box<dyn FnOnce() -> Result<Request> + Send>),
}

impl From<Request> for Outgoing {
    fn from(request: Request) -> Self {
        Self::Ready(request)
    }
}

struct Call {
    request: Outgoing,
    reply: oneshot::Sender<Reply>,
}

impl Client {
    pub(super) fn start(
        mut reader: impl AsyncRead + Unpin + Send + 'static,
        writer: impl AsyncWrite + Unpin + Send + 'static,
        protocol: Protocol,
    ) -> Self {
        let (tx, calls) = mpsc::channel(MAX_IN_FLIGHT);
        let (replies, responses) = mpsc::channel(MAX_IN_FLIGHT);
        let (terminal, _) = watch::channel(None);
        let reader_terminal = terminal.clone();
        tokio::spawn(async move {
            // A cancelled read may already have consumed a prefix. Cancel
            // only when stopping this whole connection, never per call.
            tokio::select! {
                _ = wait_stopped(&reader_terminal) => {}
                _ = async {
                    loop {
                        let response = wire::read_reply(&mut reader).await;
                        let finished = response.is_err();
                        if replies.send(response).await.is_err() || finished {
                            break;
                        }
                    }
                } => {}
            }
        });
        tokio::spawn(drive(writer, calls, responses, terminal.clone(), protocol));
        Self {
            tx,
            terminal,
            protocol,
        }
    }

    pub(super) fn protocol_error(&self) -> anyhow::Error {
        self.stop(self.protocol.invalid_reply());
        anyhow!(self.protocol.invalid_reply())
    }

    pub(super) async fn done(&self, request: impl Into<Outgoing>, timeout: Duration) -> Result<()> {
        match self.call(request, timeout).await? {
            Reply::Done => Ok(()),
            _ => Err(self.protocol_error()),
        }
    }

    pub(super) async fn call(
        &self,
        request: impl Into<Outgoing>,
        timeout: Duration,
    ) -> Result<Reply> {
        if let Some(reason) = *self.terminal.borrow() {
            return Err(anyhow!(reason));
        }
        let (reply, response) = oneshot::channel();
        match time::timeout(timeout, async {
            self.tx
                .send(Call {
                    request: request.into(),
                    reply,
                })
                .await
                .map_err(|_| ())?;
            response.await.map_err(|_| ())
        })
        .await
        {
            Ok(Ok(Reply::Error(error))) => Err(anyhow!(error)),
            Ok(Ok(reply)) => Ok(reply),
            Ok(Err(())) => Err(anyhow!(self
                .terminal
                .borrow()
                .unwrap_or(self.protocol.exited()))),
            Err(_) => {
                self.stop(self.protocol.stalled());
                Err(anyhow!(self
                    .terminal
                    .borrow()
                    .unwrap_or(self.protocol.stalled())))
            }
        }
    }

    pub(super) fn stop(&self, reason: &'static str) {
        stop(&self.terminal, reason);
    }

    pub(super) async fn stopped(&self) {
        wait_stopped(&self.terminal).await;
    }
}

fn stop(terminal: &watch::Sender<Option<&'static str>>, reason: &'static str) {
    terminal.send_if_modified(|status| {
        if status.is_some() {
            false
        } else {
            *status = Some(reason);
            true
        }
    });
}

async fn wait_stopped(terminal: &watch::Sender<Option<&'static str>>) {
    let _ = terminal.subscribe().wait_for(Option::is_some).await;
}

async fn drive(
    mut writer: impl AsyncWrite + Unpin,
    mut calls: mpsc::Receiver<Call>,
    mut responses: mpsc::Receiver<std::io::Result<Packet<Reply>>>,
    terminal: watch::Sender<Option<&'static str>>,
    protocol: Protocol,
) {
    let closed = protocol.closed();
    let invalid_reply = protocol.invalid_reply();
    let mut pending = HashMap::<u32, oneshot::Sender<Reply>>::new();
    let mut next_id = 1u32;
    let reason = loop {
        tokio::select! {
            biased;
            _ = wait_stopped(&terminal) => break closed,
            response = responses.recv() => {
                let response = match response {
                    Some(Ok(response)) => response,
                    Some(Err(error)) if error.kind() == std::io::ErrorKind::InvalidData => {
                        break invalid_reply;
                    }
                    _ => break protocol.exited(),
                };
                let Some(reply) = pending.remove(&response.id) else { break invalid_reply };
                let _ = reply.send(response.body);
            }
            call = calls.recv(), if pending.len() < MAX_IN_FLIGHT => {
                let Some(call) = call else { break closed };
                if call.reply.is_closed() {
                    continue;
                }
                let request = match call.request {
                    Outgoing::Ready(request) => request,
                    Outgoing::Deferred(prepare) => match prepare() {
                        Ok(request) => request,
                        Err(error) => {
                            let _ = call.reply.send(Reply::Error(format!("{error:#}")));
                            continue;
                        }
                    },
                };
                let id = next_id;
                next_id = next_id.wrapping_add(1);
                pending.insert(id, call.reply);
                let result = tokio::select! {
                    biased;
                    _ = wait_stopped(&terminal) => break closed,
                    result = wire::write_request(&mut writer, Packet { id, body: request }) => result,
                };
                if result.is_err() {
                    break invalid_reply;
                }
            }
        }
    };
    // Publish the reason before dropping in-flight reply senders.
    stop(&terminal, reason);
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::io::{duplex, split};

    #[tokio::test]
    async fn input_can_complete_while_the_same_workers_frame_poll_is_pending() {
        let (app, mut child) = duplex(4096);
        let (read, write) = split(app);
        let client = Client::start(read, write, Protocol::Rdp);
        let frames = client.clone();
        let pending = tokio::spawn(async move {
            frames
                .call(
                    Request::Frame {
                        after: 0,
                        native: false,
                        mapping: None,
                    },
                    Duration::from_secs(2),
                )
                .await
        });
        let frame = wire::read_request(&mut child).await.unwrap();
        assert!(matches!(frame.body, Request::Frame { .. }));

        let inputs = client.clone();
        let input = tokio::spawn(async move {
            inputs
                .call(Request::InputBatch(vec![]), Duration::from_secs(2))
                .await
        });
        let request = wire::read_request(&mut child).await.unwrap();
        assert!(matches!(request.body, Request::InputBatch(_)));
        wire::write(
            &mut child,
            Packet {
                id: request.id,
                body: Reply::Done,
            },
        )
        .await
        .unwrap();
        assert!(matches!(input.await.unwrap().unwrap(), Reply::Done));
        assert!(!pending.is_finished());
        wire::write(
            &mut child,
            Packet {
                id: frame.id,
                body: Reply::Frame(None),
            },
        )
        .await
        .unwrap();
        assert!(matches!(
            pending.await.unwrap().unwrap(),
            Reply::Frame(None)
        ));
        client.stop(Protocol::Rdp.closed());
        client.stopped().await;
    }

    #[tokio::test(start_paused = true)]
    async fn a_stalled_worker_times_out_without_stopping_another_session() {
        let (app, mut stalled) = duplex(4096);
        let (read, write) = split(app);
        let broken = Client::start(read, write, Protocol::Rdp);
        let command = broken.clone();
        let error =
            tokio::spawn(async move { command.call(Request::Probe, Duration::from_secs(1)).await });
        let request = wire::read_request(&mut stalled).await.unwrap();
        assert!(matches!(request.body, Request::Probe));

        let (app, mut live) = duplex(4096);
        let (read, write) = split(app);
        let healthy = Client::start(read, write, Protocol::Rdp);
        let worker = tokio::spawn(async move {
            let request = wire::read_request(&mut live).await.unwrap();
            wire::write(
                &mut live,
                Packet {
                    id: request.id,
                    body: Reply::Done,
                },
            )
            .await
            .unwrap();
        });
        assert!(matches!(
            healthy
                .call(Request::Probe, Duration::from_secs(1))
                .await
                .unwrap(),
            Reply::Done
        ));
        assert!(
            matches!(error.await.unwrap(), Err(error) if error.to_string() == "RDP 会话进程无响应，请重新连接")
        );
        broken.stopped().await;
        worker.await.unwrap();
    }

    #[tokio::test]
    async fn a_worker_exit_wakes_the_inflight_call() {
        let (app, mut child) = duplex(4096);
        let (read, write) = split(app);
        let client = Client::start(read, write, Protocol::Rdp);
        let probe = client.clone();
        let waiting =
            tokio::spawn(async move { probe.call(Request::Probe, Duration::from_secs(2)).await });
        let _ = wire::read_request(&mut child).await.unwrap();
        drop(child);
        assert!(
            matches!(waiting.await.unwrap(), Err(error) if error.to_string() == "RDP 会话进程已退出，请重新连接")
        );
        client.stopped().await;
    }

    #[tokio::test]
    async fn cancelled_rpc_never_executes_handle_sharing_prepare_hook() {
        use std::sync::{
            atomic::{AtomicUsize, Ordering},
            Arc,
        };

        let (app, mut child) = duplex(4096);
        let (read, write) = split(app);
        let client = Client::start(read, write, Protocol::Rdp);

        let shared = Arc::new(AtomicUsize::new(0));
        let shared_clone = Arc::clone(&shared);
        // Poll once on the current-thread runtime to enqueue the request.
        // Drop its reply receiver before the driver is allowed to run.
        {
            let cancelled = client.call(
                Outgoing::Deferred(Box::new(move || {
                    shared_clone.fetch_add(1, Ordering::Relaxed);
                    Ok(Request::Frame {
                        after: 0,
                        native: false,
                        mapping: None,
                    })
                })),
                Duration::from_secs(2),
            );
            tokio::pin!(cancelled);
            assert!(futures_util::poll!(cancelled).is_pending());
            assert_eq!(client.tx.capacity(), MAX_IN_FLIGHT - 1);
        }

        // The next live request must be the first one on the wire.
        let c = client.clone();
        let probe =
            tokio::spawn(async move { c.call(Request::Probe, Duration::from_secs(2)).await });
        let req = wire::read_request(&mut child).await.unwrap();
        assert!(matches!(req.body, Request::Probe));
        wire::write(
            &mut child,
            Packet {
                id: req.id,
                body: Reply::Done,
            },
        )
        .await
        .unwrap();
        assert!(matches!(probe.await.unwrap().unwrap(), Reply::Done));
        assert_eq!(shared.load(Ordering::Relaxed), 0);
        client.stop(Protocol::Rdp.closed());
        client.stopped().await;
    }
}
