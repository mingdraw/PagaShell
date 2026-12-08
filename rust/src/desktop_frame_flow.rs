use std::collections::VecDeque;
use std::time::Duration;

use ironrdp::dvc::{encode_dvc_messages, DvcMessage, DvcMessageBatch};
use ironrdp::svc::ChannelFlags;
use ironrdp_egfx::pdu::{FrameAcknowledgePdu, GfxPdu};
use tokio::time::Instant;

// Let the viewer pace delivery, while making progress on a hidden tab, a static
// desktop and a server that pauses sending until it receives an ACK.
const ACK_LIMIT: usize = 8;
const ACK_WAIT: Duration = Duration::from_millis(16);

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct FrameFlowConfig {
    pub ack_wait: Duration,
    pub ack_limit: usize,
}

impl Default for FrameFlowConfig {
    fn default() -> Self {
        Self {
            ack_wait: ACK_WAIT,
            ack_limit: ACK_LIMIT,
        }
    }
}

#[derive(Default)]
pub(crate) struct FrameFlow {
    queue: VecDeque<(FrameAcknowledgePdu, Instant)>,
    channel: Option<u32>,
    delivered: Option<(u32, usize)>,
    consumed: usize,
    config: FrameFlowConfig,
}

impl FrameFlow {
    pub fn set_config(&mut self, config: FrameFlowConfig) {
        self.config = FrameFlowConfig {
            ack_wait: config.ack_wait.max(Duration::from_millis(8)),
            ack_limit: config.ack_limit.max(1),
        };
    }

    pub fn pending_count(&self) -> usize {
        self.queue.len()
    }

    pub fn enqueue(&mut self, channel: u32, acks: Vec<FrameAcknowledgePdu>, now: Instant) {
        if acks.is_empty() {
            return;
        }
        debug_assert!(self.queue.is_empty() || self.channel == Some(channel));
        self.channel = Some(channel);
        let deadline = now + self.config.ack_wait;
        self.queue
            .extend(acks.into_iter().map(|ack| (ack, deadline)));
    }

    pub fn delivered(&mut self, sequence: u32) {
        self.delivered = Some((sequence, self.queue.len()));
    }

    pub fn consume(&mut self, after: u32) {
        if let Some((sequence, count)) = self.delivered {
            if after == sequence {
                self.consumed = count;
                self.delivered = None;
            }
        }
    }

    pub fn deadline(&self) -> Option<Instant> {
        self.queue.front().map(|(_, deadline)| *deadline)
    }

    pub fn take_ready(
        &mut self,
        now: Instant,
        flush: bool,
    ) -> anyhow::Result<Option<DvcMessageBatch>> {
        let len = if flush || self.queue.len() >= self.config.ack_limit {
            self.queue.len()
        } else {
            self.consumed.max(
                self.queue
                    .iter()
                    .take_while(|(_, expires)| *expires <= now)
                    .count(),
            )
        };
        if len == 0 {
            return Ok(None);
        }
        self.consumed = self.consumed.saturating_sub(len);
        if let Some((_, count)) = self.delivered.as_mut() {
            *count = count.saturating_sub(len);
        }
        let messages = self
            .queue
            .drain(..len)
            // QueueDepth is undecoded graphics bytes, independent of ACK pacing.
            .map(|(ack, _)| Box::new(GfxPdu::FrameAcknowledge(ack)) as DvcMessage)
            .collect();
        let channel = self.channel.expect("a queued ACK always has a channel");
        let messages = encode_dvc_messages(channel, messages, ChannelFlags::empty())?;
        Ok(Some(DvcMessageBatch::try_new(channel, messages)?))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::desktop_network::{
        DesktopNetworkTracker, QualityTier, QUALITY_MODE_HIGH, TRANSPORT_TCP,
    };
    use ironrdp::core::decode;
    use ironrdp_egfx::pdu::QueueDepth;

    fn ack(id: u32) -> FrameAcknowledgePdu {
        FrameAcknowledgePdu {
            queue_depth: QueueDepth::AvailableBytes(31),
            frame_id: id,
            total_frames_decoded: id,
        }
    }

    #[test]
    fn presentation_releases_only_its_ack_prefix_without_changing_byte_depth() {
        let now = Instant::now();
        let mut flow = FrameFlow::default();
        flow.enqueue(7, vec![ack(1), ack(2)], now);
        flow.delivered(20);
        flow.enqueue(7, vec![ack(3)], now);
        flow.consume(19);
        assert!(flow.take_ready(now, false).unwrap().is_none());
        flow.consume(20);
        let batch = flow.take_ready(now, false).unwrap().unwrap();
        assert_eq!(batch.channel_id(), 7);
        assert_eq!(
            flow.queue
                .iter()
                .map(|(a, _)| a.frame_id)
                .collect::<Vec<_>>(),
            [3]
        );
        assert_eq!(flow.queue[0].0.queue_depth, QueueDepth::AvailableBytes(31));
        assert!(flow.take_ready(now, false).unwrap().is_none());
        assert!(flow.take_ready(now + ACK_WAIT, false).unwrap().is_some());
        assert!(flow.queue.is_empty());
    }

    #[test]
    fn hidden_view_and_large_batches_release_acks_within_bounds() {
        let now = Instant::now();
        let mut flow = FrameFlow::default();
        flow.enqueue(7, (1..=ACK_LIMIT as u32).map(ack).collect(), now);
        assert!(flow.take_ready(now, false).unwrap().is_some());
        flow.enqueue(7, vec![ack(9)], now);
        flow.delivered(42);
        assert!(flow.take_ready(now + ACK_WAIT, false).unwrap().is_some());
        flow.enqueue(7, vec![ack(10)], now + ACK_WAIT);
        flow.consume(42);
        assert!(flow.take_ready(now + ACK_WAIT, false).unwrap().is_none());
        assert!(flow.take_ready(now + ACK_WAIT, true).unwrap().is_some());
    }

    #[test]
    fn adaptive_pacing_keeps_the_exact_queue_depth_on_the_wire() {
        for tier in [QualityTier::Balanced, QualityTier::Low] {
            let now = Instant::now();
            let mut flow = FrameFlow::default();
            flow.set_config(tier.flow_config());
            let expected = [QueueDepth::Unavailable, QueueDepth::AvailableBytes(31)];
            let acks = expected
                .into_iter()
                .enumerate()
                .map(|(i, queue_depth)| FrameAcknowledgePdu {
                    queue_depth,
                    ..ack(u32::try_from(i).unwrap() + 1)
                })
                .collect();
            flow.enqueue(7, acks, now);
            let batch = flow.take_ready(now, true).unwrap().unwrap();
            let depths: Vec<_> = batch
                .messages()
                .iter()
                .map(|message| {
                    let bytes = message.encode_unframed_pdu().unwrap();
                    let GfxPdu::FrameAcknowledge(ack) = decode(&bytes[2..]).unwrap() else {
                        panic!("expected a graphics frame acknowledgement");
                    };
                    ack.queue_depth
                })
                .collect();
            assert_eq!(depths, expected);
        }
    }

    #[test]
    fn quality_changes_keep_queued_frame_acks_on_the_same_graphics_channel() {
        let start = Instant::now();
        let mut tracker = DesktopNetworkTracker::new(TRANSPORT_TCP, None);
        tracker.observe_auto_detect(Some(30), 260, Some(700));
        let mut flow = FrameFlow::default();
        for elapsed in 0..2 {
            let outcome = tracker.tick(start + Duration::from_secs(elapsed), 0);
            flow.set_config(outcome.flow_config);
        }

        let now = start + Duration::from_secs(2);
        flow.enqueue(7, vec![ack(40)], now);
        let degraded = tracker.tick(now, flow.pending_count());
        assert_eq!(degraded.stats.quality_tier, QualityTier::Low.as_u8());
        flow.set_config(degraded.flow_config);
        assert!(flow.take_ready(now, false).unwrap().is_none());
        flow.enqueue(7, vec![ack(41)], now);
        let batch = flow.take_ready(now, false).unwrap().unwrap();
        assert_eq!(batch.channel_id(), 7);
        assert_eq!(batch.messages().len(), 2);
        for (message, id) in batch.messages().iter().zip([40, 41]) {
            let bytes = message.encode_unframed_pdu().unwrap();
            assert!(matches!(
                decode(&bytes[2..]).unwrap(),
                GfxPdu::FrameAcknowledge(ack) if ack.frame_id == id && ack.total_frames_decoded == id
            ));
        }

        flow.set_config(tracker.set_quality_mode(QUALITY_MODE_HIGH).flow_config);
        flow.enqueue(7, vec![ack(42)], now);
        assert!(flow.take_ready(now, false).unwrap().is_none());
        let batch = flow.take_ready(now + ACK_WAIT, false).unwrap().unwrap();
        let bytes = batch.messages()[0].encode_unframed_pdu().unwrap();
        assert!(matches!(
            decode(&bytes[2..]).unwrap(),
            GfxPdu::FrameAcknowledge(ack) if ack.frame_id == 42 && ack.total_frames_decoded == 42
        ));
    }
}
