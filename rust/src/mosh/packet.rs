//! Authenticated datagrams and bounded, out-of-order reassembly. The packet
//! number is independent of both the SSP state and the fragment group number.
use std::collections::{BTreeMap, VecDeque};
use std::time::Duration;

use aes::Aes128;
use ocb3::{
    aead::{Aead, KeyInit},
    Ocb3,
};
use tokio::time::Instant;
use zeroize::Zeroizing;

use super::protocol::{Update, MAX_MESSAGE};

const FROM_SERVER: u64 = 1 << 63;
const LAST: u16 = 1 << 15;
const HEADER: usize = 4 + 8 + 2; // clocks, group, fragment index
const OVERHEAD: usize = 8 + HEADER + 16; // sequence, plaintext header, OCB tag
pub(super) const CHUNK: usize = 1200 - OVERHEAD;
pub(super) const MAX_PACKET: usize = 2048;
const MAX_FRAGMENTS: u16 = 8192;
const MAX_GROUPS: usize = 4;
const GROUP_TTL: Duration = Duration::from_secs(10);

pub(super) struct Packets {
    cipher: Ocb3<Aes128>,
    next: u64,
    replay: ReplayWindow,
    groups: VecDeque<Group>,
}

pub(super) struct Received {
    pub timestamp: u16,
    pub reply: u16,
    pub update: Option<Update>,
}

fn nonce(sequence: u64) -> [u8; 12] {
    let mut bytes = [0; 12];
    bytes[4..].copy_from_slice(&sequence.to_be_bytes());
    bytes
}

impl Packets {
    pub(super) fn new(key: &[u8; 16]) -> Self {
        Self {
            cipher: Ocb3::new(key.into()),
            next: 1,
            replay: ReplayWindow::default(),
            groups: VecDeque::new(),
        }
    }

    pub(super) fn seal(
        &mut self,
        group: u64,
        index: u16,
        last: bool,
        clocks: (u16, u16),
        payload: &[u8],
    ) -> Option<Vec<u8>> {
        if self.next >= FROM_SERVER || index >= MAX_FRAGMENTS || payload.len() > CHUNK {
            return None;
        }
        // Consume a fresh nonce even if encryption or the socket send fails.
        let sequence = self.next;
        self.next += 1;
        let mut clear = Zeroizing::new(Vec::with_capacity(HEADER + payload.len()));
        clear.extend_from_slice(&clocks.0.to_be_bytes());
        clear.extend_from_slice(&clocks.1.to_be_bytes());
        clear.extend_from_slice(&group.to_be_bytes());
        clear.extend_from_slice(&(index | if last { LAST } else { 0 }).to_be_bytes());
        clear.extend_from_slice(payload);
        let encrypted = self
            .cipher
            .encrypt(&nonce(sequence).into(), clear.as_slice())
            .ok()?;
        let mut packet = Vec::with_capacity(8 + encrypted.len());
        packet.extend_from_slice(&sequence.to_be_bytes());
        packet.extend_from_slice(&encrypted);
        Some(packet)
    }

    pub(super) fn open(&mut self, packet: &[u8], now: Instant) -> Option<Received> {
        if !(OVERHEAD + 1..=MAX_PACKET).contains(&packet.len()) {
            return None;
        }
        let sequence = u64::from_be_bytes(packet[..8].try_into().ok()?);
        if sequence & FROM_SERVER == 0 {
            return None;
        }
        let clear = Zeroizing::new(
            self.cipher
                .decrypt(&nonce(sequence).into(), &packet[8..])
                .ok()?,
        );
        // Never let an unauthenticated sequence advance the replay window.
        if !self.replay.accept(sequence & !FROM_SERVER) {
            return None;
        }
        let timestamp = u16::from_be_bytes(clear[0..2].try_into().ok()?);
        let reply = u16::from_be_bytes(clear[2..4].try_into().ok()?);
        let group = u64::from_be_bytes(clear[4..12].try_into().ok()?);
        let number = u16::from_be_bytes(clear[12..14].try_into().ok()?);
        let index = number & !LAST;
        if index >= MAX_FRAGMENTS {
            return None;
        }
        let payload = &clear[HEADER..];
        let update = if number == LAST {
            Update::decompress(payload)
        } else {
            self.fragment(now, group, index, number & LAST != 0, payload)
        };
        Some(Received {
            timestamp,
            reply,
            update,
        })
    }

    fn fragment(
        &mut self,
        now: Instant,
        id: u64,
        index: u16,
        last: bool,
        bytes: &[u8],
    ) -> Option<Update> {
        self.groups
            .retain(|g| now.duration_since(g.started) < GROUP_TTL);
        let pos = self
            .groups
            .iter()
            .position(|g| g.id == id)
            .unwrap_or_else(|| {
                if self.groups.len() == MAX_GROUPS {
                    self.groups.pop_front();
                }
                self.groups.push_back(Group {
                    id,
                    started: now,
                    pieces: BTreeMap::new(),
                    size: 0,
                    last: None,
                });
                self.groups.len() - 1
            });
        let group = &mut self.groups[pos];
        if group.pieces.contains_key(&index) {
            return None;
        }
        if group.last.is_some_and(|end| index > end || last)
            || (last
                && group
                    .pieces
                    .last_key_value()
                    .is_some_and(|(&n, _)| n > index))
            || group.size + bytes.len() > MAX_MESSAGE
        {
            self.groups.remove(pos);
            return None;
        }
        group.size += bytes.len();
        group.pieces.insert(index, bytes.to_vec());
        if last {
            group.last = Some(index);
        }
        if group.pieces.len() != usize::from(group.last?) + 1 {
            return None;
        }
        let group = self.groups.remove(pos)?;
        let mut compressed = Vec::with_capacity(group.size);
        for bytes in group.pieces.into_values() {
            compressed.extend_from_slice(&bytes);
        }
        Update::decompress(&compressed)
    }
}

struct Group {
    id: u64,
    started: Instant,
    pieces: BTreeMap<u16, Vec<u8>>,
    size: usize,
    last: Option<u16>,
}

/// Circular bitmap. Retain at least one maximum-size reordered message, without
/// allocating space based on the sequence number in an incoming header.
const WORDS: usize = MAX_FRAGMENTS as usize / 64 + 1;
struct ReplayWindow {
    newest_word: u64,
    bits: [u64; WORDS],
}

impl Default for ReplayWindow {
    fn default() -> Self {
        Self {
            newest_word: 0,
            bits: [0; WORDS],
        }
    }
}

impl ReplayWindow {
    fn accept(&mut self, sequence: u64) -> bool {
        let word = sequence / 64;
        if self.newest_word.saturating_sub(word) >= WORDS as u64 {
            return false;
        }
        if word > self.newest_word {
            let shifted = (word - self.newest_word).min(WORDS as u64);
            for i in 0..shifted {
                self.bits[((word - i) % WORDS as u64) as usize] = 0;
            }
            self.newest_word = word;
        }
        let slot = &mut self.bits[(word % WORDS as u64) as usize];
        let bit = 1 << (sequence % 64);
        let fresh = *slot & bit == 0;
        *slot |= bit;
        fresh
    }
}

#[cfg(test)]
pub(super) mod tests {
    use super::*;

    pub(in crate::mosh) fn incoming(sequence: u64, index: u16, payload: &[u8]) -> Vec<u8> {
        // Construct the server side independently of the sender's encoder.
        let sequence = sequence | FROM_SERVER;
        let cipher = Ocb3::<Aes128>::new(&[42u8; 16].into());
        let mut body = vec![0x56, 0x78, 0xff, 0xff, 0, 0, 0, 0, 0, 0, 0, 7];
        body.extend_from_slice(&index.to_be_bytes());
        body.extend_from_slice(payload);
        let mut datagram = sequence.to_be_bytes().to_vec();
        datagram.extend(
            cipher
                .encrypt(&nonce(sequence).into(), body.as_slice())
                .unwrap(),
        );
        datagram
    }

    pub(in crate::mosh) fn outgoing(packet: &[u8]) -> (u64, Update) {
        let sequence = u64::from_be_bytes(packet[..8].try_into().unwrap());
        let cipher = Ocb3::<Aes128>::new(&[42u8; 16].into());
        let body = cipher
            .decrypt(&nonce(sequence).into(), &packet[8..])
            .unwrap();
        (sequence, Update::decompress(&body[HEADER..]).unwrap())
    }

    #[test]
    fn authenticates_before_advancing_replay_window_and_rejects_reflection() {
        let mut packets = Packets::new(&[42; 16]);
        let now = Instant::now();
        let sent = packets.seal(1, 0, true, (0, 123), b"a").unwrap();
        let retry = packets.seal(1, 0, true, (0, 123), b"a").unwrap();
        assert_eq!(&sent[..8], &1u64.to_be_bytes());
        assert_eq!(&retry[..8], &2u64.to_be_bytes());
        assert_ne!(&sent[8..], &retry[8..]);
        assert!(packets.open(&sent, now).is_none());
        let mut forged = incoming(60000, LAST, b"bogus");
        *forged.last_mut().unwrap() ^= 1;
        assert!(packets.open(&forged, now).is_none());
        let first = incoming(1, LAST, b"x");
        let received = packets.open(&first, now).unwrap();
        assert_eq!((received.timestamp, received.reply), (0x5678, 0xffff));
        assert!(received.update.is_none());
        assert!(packets.open(&first, now).is_none());
        assert!(packets.open(&incoming(60000, LAST, b"x"), now).is_some());
        assert!(packets.open(&incoming(2, LAST, b"x"), now).is_none());
        packets.next = FROM_SERVER;
        assert!(packets.seal(1, 0, true, (0, 123), b"a").is_none());
    }

    #[test]
    fn reorders_fragments_across_groups_and_bounds_stale_or_sparse_input() {
        let mut packets = Packets::new(&[42; 16]);
        let now = Instant::now();
        let compressed = Update {
            version: 2,
            base: 7,
            target: 9,
            ..Default::default()
        }
        .compress()
        .unwrap();
        let (a, b) = compressed.split_at(5);
        let end = incoming(4, LAST | 1, b);
        assert!(packets.open(&end, now).unwrap().update.is_none());
        assert!(packets.open(&end, now).is_none());
        assert!(packets.fragment(now, 8, 0, false, a).is_none());
        let result = packets
            .open(&incoming(3, 0, a), now)
            .unwrap()
            .update
            .unwrap();
        assert_eq!((result.base, result.target), (7, 9));
        assert_eq!(packets.fragment(now, 8, 1, true, b).unwrap().target, 9);
        assert!(packets.open(&incoming(5, LAST - 1, a), now).is_none());
        for group in 10..100 {
            assert!(packets.fragment(now, group, 0, false, a).is_none());
        }
        assert_eq!(packets.groups.len(), MAX_GROUPS);
        assert!(packets.fragment(now + GROUP_TTL, 99, 1, true, b).is_none());
        assert_eq!(packets.groups.len(), 1);
    }
}
