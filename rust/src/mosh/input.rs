//! Reliable user input over SSP. An update describes the suffix since the last
//! acknowledged input state, never a request to replay an individual key.
use std::collections::VecDeque;

use zeroize::{Zeroize, Zeroizing};

use super::protocol::{Action, Data, Dimensions, Update, VERSION};

const BLOCK: usize = 4096;
const WINDOW: usize = 2 * BLOCK + 256;
const MAX_BATCHES: usize = 32;

struct Pending {
    encoded: Zeroizing<Vec<u8>>,
    resize: bool,
}

#[derive(Default)]
pub(super) struct Input {
    pub acknowledged: u64,
    pub last_sent: u64,
    in_flight: VecDeque<(u64, Zeroizing<Vec<u8>>)>,
    queued: VecDeque<Pending>,
}

impl Input {
    pub(super) fn resize(&mut self, size: Dimensions) {
        // Only supersede a resize that has not been transmitted, and never
        // move it across an intervening keystroke.
        if self.queued.back().is_some_and(|op| op.resize) {
            self.queued.pop_back();
        }
        self.push(Action {
            data: None,
            resize: Some(size),
        });
    }

    pub(super) fn type_bytes(&mut self, bytes: Zeroizing<Vec<u8>>) {
        for part in bytes.chunks(BLOCK) {
            self.push(Action {
                data: Some(Data {
                    bytes: part.to_vec(),
                }),
                resize: None,
            });
        }
    }

    fn push(&mut self, mut action: Action) {
        let mut encoded = Zeroizing::new(Vec::new());
        action.append_to(&mut encoded);
        if let Some(data) = &mut action.data {
            data.bytes.zeroize();
        }
        self.queued.push_back(Pending {
            encoded,
            resize: action.resize.is_some(),
        });
    }

    fn outstanding(&self) -> usize {
        self.in_flight.iter().map(|(_, batch)| batch.len()).sum()
    }

    pub(super) fn can_read(&self) -> bool {
        // Backpressure the existing bounded terminal channel even while offline.
        self.queued.len() < 64
            && self.queued.iter().map(|op| op.encoded.len()).sum::<usize>() < WINDOW
    }

    pub(super) fn ready(&self) -> bool {
        self.in_flight.len() < MAX_BATCHES
            && self
                .queued
                .front()
                .is_some_and(|op| op.encoded.len() + self.outstanding() <= WINDOW)
    }

    pub(super) fn waiting_for_ack(&self) -> bool {
        !self.in_flight.is_empty()
    }

    pub(super) fn acknowledge(&mut self, id: u64) {
        if id <= self.acknowledged || id > self.last_sent {
            return;
        }
        self.acknowledged = id;
        while self.in_flight.front().is_some_and(|(n, _)| *n <= id) {
            self.in_flight.pop_front();
        }
    }

    pub(super) fn prepare(&mut self) {
        if self.ready() {
            let remaining = WINDOW - self.outstanding();
            let mut batch = Zeroizing::new(Vec::with_capacity(remaining));
            while self
                .queued
                .front()
                .is_some_and(|op| batch.len() + op.encoded.len() <= remaining)
            {
                batch.extend_from_slice(&self.queued.pop_front().unwrap().encoded);
            }
            self.last_sent += 1;
            self.in_flight.push_back((self.last_sent, batch));
        } else if !self.waiting_for_ack() {
            // Empty states carry ACKs and keepalives. Only a changed state gets
            // a fresh ID when retransmitting an outstanding input suffix.
            self.last_sent += 1;
        }
    }

    pub(super) fn update(&self, screen: u64) -> Update {
        let mut delta = Vec::with_capacity(self.outstanding());
        for (_, batch) in &self.in_flight {
            delta.extend_from_slice(batch);
        }
        Update {
            version: VERSION,
            base: self.acknowledged,
            target: self.last_sent,
            ack: screen,
            discard_before: self.acknowledged,
            delta,
            padding: vec![],
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::mosh::protocol::screen_delta;

    #[test]
    fn retries_use_the_same_state_and_only_acknowledged_prefixes_retire() {
        let mut input = Input::default();
        input.type_bytes(Zeroizing::new(b"one".to_vec()));
        input.prepare();
        input.prepare();
        let retry = input.update(3);
        assert_eq!((retry.base, retry.target, retry.ack), (0, 1, 3));
        assert_eq!(screen_delta(&retry.delta).unwrap(), b"one");
        input.type_bytes(Zeroizing::new(b"two".to_vec()));
        input.prepare();
        input.acknowledge(100);
        let combined = input.update(5);
        assert_eq!(screen_delta(&combined.delta).unwrap(), b"onetwo");
        input.acknowledge(1);
        input.acknowledge(0);
        let next = input.update(5);
        assert_eq!((next.base, next.target), (1, 2));
        assert_eq!(screen_delta(&next.delta).unwrap(), b"two");
        input.acknowledge(2);
        input.prepare();
        assert!(!input.waiting_for_ack());
        assert!(input.update(6).delta.is_empty());
    }

    #[test]
    fn large_paste_is_windowed_and_resize_does_not_overtake_keys() {
        let mut input = Input::default();
        let data: Vec<u8> = (0..65536).map(|i| (i % 251) as u8).collect();
        input.type_bytes(Zeroizing::new(data.clone()));
        input.resize(Dimensions::new(20, 20));
        input.resize(Dimensions::new(80, 24));
        assert!(!input.can_read());
        let mut delivered = vec![];
        while input.ready() {
            input.prepare();
            let update = input.update(0);
            assert!(update.delta.len() <= WINDOW);
            delivered.extend(screen_delta(&update.delta).unwrap());
            if delivered.len() == data.len() {
                assert!(update.delta.ends_with(&[10, 6, 26, 4, 40, 80, 48, 24]));
            }
            input.acknowledge(update.target);
        }
        assert_eq!(delivered, data);
        assert!(input.can_read());
    }
}
