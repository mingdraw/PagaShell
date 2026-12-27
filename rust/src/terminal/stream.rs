use std::sync::atomic::{AtomicU32, Ordering};
use std::sync::Arc;
use std::time::Duration;

use tokio::sync::Notify;

use super::TerminalCore;
use crate::api::terminal::TerminalFrame;

// Match 120 Hz ProMotion / high-refresh displays and avoid waiting two Windows
// timer ticks at the default 15.625 ms resolution.
pub(crate) const FRAME_INTERVAL: Duration = Duration::from_millis(8);
const TERMINAL_DIRTY_BUDGET: usize = 1024 * 1024;
const TERMINAL_INPUT_BUDGET: usize = 128 * 1024;

#[derive(Default)]
pub(crate) struct FrameAcks {
    awaiting: AtomicU32,
    notify: Notify,
}

impl FrameAcks {
    pub(crate) fn is_waiting(&self) -> bool {
        self.awaiting.load(Ordering::Acquire) != 0
    }

    pub(crate) fn ack(&self, frame_id: u32) {
        if frame_id != 0
            && self
                .awaiting
                .compare_exchange(frame_id, 0, Ordering::AcqRel, Ordering::Acquire)
                .is_ok()
        {
            self.notify.notify_one();
        }
    }
}

pub(crate) struct FramePacer {
    acks: Arc<FrameAcks>,
    last_attempt: Option<tokio::time::Instant>,
    next_id: u32,
}

impl FramePacer {
    pub(crate) fn new(acks: Arc<FrameAcks>) -> Self {
        Self {
            acks,
            last_attempt: None,
            next_id: 0,
        }
    }

    // A synchronized update must expire even when the last frame is unacknowledged.
    pub(crate) async fn due(&self, sync: Option<std::time::Instant>) {
        if let Some(deadline) = sync {
            tokio::time::sleep(deadline.saturating_duration_since(std::time::Instant::now())).await;
            return;
        }
        loop {
            if self.acks.is_waiting() {
                self.acks.notify.notified().await;
                continue;
            }
            if let Some(attempt) = self.last_attempt {
                tokio::time::sleep_until(attempt + FRAME_INTERVAL).await;
            }
            return;
        }
    }

    pub(crate) fn attempted(&mut self) {
        self.last_attempt = Some(tokio::time::Instant::now());
    }

    pub(crate) fn begin_frame(&mut self) -> u32 {
        self.next_id = self.next_id.wrapping_add(1).max(1);
        self.acks.awaiting.store(self.next_id, Ordering::Release);
        self.next_id
    }

    pub(crate) fn flush(
        &mut self,
        core: &mut TerminalCore,
        emit: &dyn Fn(TerminalFrame) -> bool,
    ) -> bool {
        if let Some(frame) = core.frame() {
            self.attempted();
            let mut frame: TerminalFrame = frame.into();
            // Register before emit; fast acknowledgements must never get lost.
            frame.frame_id = self.begin_frame();
            if !emit(frame) {
                self.acks.ack(self.next_id);
                return false;
            }
        }
        true
    }
}

pub(crate) struct Renderer {
    pub(crate) scrollback: u32,
    pub(crate) emit: Box<dyn Fn(TerminalFrame) -> bool + Send>,
}

impl TerminalCore {
    pub(crate) fn accepts_input(&self, parsed: usize) -> bool {
        // Only local PTYs can pause reads without blocking the write path.
        // VTE separately bounds the size and age of synchronized updates.
        self.synchronizing()
            || (parsed < TERMINAL_INPUT_BUDGET && self.pending_cell_bytes() < TERMINAL_DIRTY_BUDGET)
    }

    pub(crate) fn parse_chunk_size(&self) -> usize {
        // Newlines can turn a single packet into many dirty rows.
        (TERMINAL_DIRTY_BUDGET / self.cell_bytes_per_row() / 4).clamp(1, 2048)
    }
}
