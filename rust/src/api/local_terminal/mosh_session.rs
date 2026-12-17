//! Connect the in-process SSP client to the same renderer, recorder and frame
//! acknowledgement path as local terminals. Network status stays out of VT.
use std::time::Duration;

use anyhow::Result;
use tokio::sync::{mpsc, oneshot, watch};
use tokio_util::sync::CancellationToken;

use super::{run_frames, LocalTerminal, Renderer, TerminalSize};
use crate::mosh::{Bootstrap, Session};

pub(super) fn size(cols: u32, rows: u32) -> TerminalSize {
    // Limit the size of a single remotely synchronized screen.
    super::size(cols.min(500), rows.min(200))
}

pub(super) struct Client {
    session: Session,
    pub(super) interrupted: watch::Sender<bool>,
}

impl Client {
    pub(super) async fn connect(
        bootstrap: Bootstrap,
        size: TerminalSize,
        cancelled: CancellationToken,
    ) -> Result<Self> {
        let session =
            Session::connect(bootstrap, size.cols, size.rows, cancelled.cancelled()).await?;
        Ok(Self {
            interrupted: session.interrupted.clone(),
            session,
        })
    }

    pub(super) async fn run(
        mut self,
        local: &LocalTerminal,
        input: mpsc::Receiver<Vec<u8>>,
        sizes: watch::Receiver<TerminalSize>,
        renderer: oneshot::Receiver<Renderer>,
    ) {
        let renderer = tokio::select! {
            _ = local.cancel.cancelled() => None,
            result = tokio::time::timeout(Duration::from_secs(15), renderer) => result.ok().and_then(Result::ok),
        };
        if let Some(renderer) = renderer {
            let (output, mut packets) = mpsc::channel(2);
            let (_alive, mut exited) = watch::channel(false);
            #[cfg(unix)]
            let initial = *sizes.borrow();
            let frames = run_frames(
                local,
                renderer,
                &mut packets,
                sizes.clone(),
                &mut exited,
                #[cfg(unix)]
                None,
                #[cfg(unix)]
                initial,
            );
            tokio::pin!(frames);
            tokio::select! {
                _ = &mut frames => (),
                _ = self.pump(input, sizes, output) => {
                    // Flush the final frame without delaying the remote exit ACK.
                    tokio::join!(frames, self.session.shutdown());
                    return;
                }
            }
        }
        self.session.shutdown().await;
    }

    async fn pump(
        &mut self,
        mut input: mpsc::Receiver<Vec<u8>>,
        mut sizes: watch::Receiver<TerminalSize>,
        output: mpsc::Sender<Vec<u8>>,
    ) {
        loop {
            if self.session.finished() && self.session.output.is_none() {
                break;
            }
            tokio::select! {
                // A slow renderer must not disable ACKs or the roaming timer.
                result = output.reserve(), if self.session.output.is_some() => {
                    let Ok(permit) = result else { break };
                    permit.send(self.session.output.take().unwrap());
                }
                data = input.recv(), if !self.session.finished() && self.session.can_read_input() => {
                    let Some(data) = data else { break };
                    self.session.type_bytes(data);
                }
                result = sizes.changed(), if !self.session.finished() => {
                    if result.is_err() { break; }
                    let next = *sizes.borrow_and_update();
                    self.session.resize(next.cols, next.rows);
                }
                result = self.session.step(), if !self.session.finished() => {
                    if result.is_err() { break; }
                }
            }
        }
    }
}
