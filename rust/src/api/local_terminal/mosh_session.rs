//! Connect the in-process SSP client to the same renderer, recorder and frame
//! acknowledgement path as local terminals. Network status stays out of VT.
use tokio::sync::{mpsc, oneshot, watch};

use super::{LocalTerminal, Renderer, TerminalSize};
use crate::mosh::Session;

pub(super) fn size(cols: u32, rows: u32) -> TerminalSize {
    // Limit the size of a single remotely synchronized screen.
    super::size(cols.min(500), rows.min(200))
}

pub(super) async fn run(
    session: &mut Session,
    local: &LocalTerminal,
    input: mpsc::Receiver<Vec<u8>>,
    sizes: watch::Receiver<TerminalSize>,
    renderer: oneshot::Receiver<Renderer>,
) {
    if let Some(renderer) = local.wait_renderer(renderer).await {
        let (output, mut packets) = mpsc::channel(2);
        let frames = super::run_frames(local, renderer, &mut packets, sizes.clone(), None);
        tokio::pin!(frames);
        tokio::select! {
            _ = &mut frames => (),
            _ = pump(session, input, sizes, output) => {
                // Flush the final frame without delaying the remote exit ACK.
                tokio::join!(frames, session.shutdown());
                return;
            }
        }
    }
    session.shutdown().await;
}

async fn pump(
    session: &mut Session,
    mut input: mpsc::Receiver<Vec<u8>>,
    mut sizes: watch::Receiver<TerminalSize>,
    output: mpsc::Sender<Vec<u8>>,
) {
    loop {
        if session.finished() && session.output.is_none() {
            break;
        }
        tokio::select! {
            // A slow renderer must not disable ACKs or the roaming timer.
            result = output.reserve(), if session.output.is_some() => {
                let Ok(permit) = result else { break };
                permit.send(session.output.take().unwrap());
            }
            data = input.recv(), if !session.finished() && session.can_read_input() => {
                let Some(data) = data else { break };
                session.type_bytes(data);
            }
            result = sizes.changed(), if !session.finished() => {
                if result.is_err() { break; }
                let next = *sizes.borrow_and_update();
                session.resize(next.cols, next.rows);
            }
            result = session.step(), if !session.finished() => {
                if result.is_err() { break; }
            }
        }
    }
}
