//! State synchronization messages. The two inner protocols use the same
//! field numbers for terminal bytes and window sizes, with opposite direction.
use miniz_oxide::{deflate::compress_to_vec_zlib, inflate::decompress_to_vec_zlib_with_limit};
use prost::{encoding, Message};
use zeroize::Zeroizing;

pub(super) const VERSION: u32 = 2;
pub(super) const END: u64 = u64::MAX;
pub(super) const MAX_MESSAGE: usize = 4 * 1024 * 1024;

#[derive(Message, PartialEq)]
pub(super) struct Update {
    #[prost(uint32, required, tag = "1")]
    pub version: u32,
    #[prost(uint64, required, tag = "2")]
    pub base: u64,
    #[prost(uint64, required, tag = "3")]
    pub target: u64,
    #[prost(uint64, required, tag = "4")]
    pub ack: u64,
    #[prost(uint64, required, tag = "5")]
    pub discard_before: u64,
    #[prost(bytes, tag = "6")]
    pub delta: Vec<u8>,
    #[prost(bytes, tag = "7")]
    pub padding: Vec<u8>,
}

impl Update {
    pub(super) fn compress(mut self) -> Option<Zeroizing<Vec<u8>>> {
        // Vary even very small datagrams in length to obscure keystroke sizes.
        let mut random = [0; 17];
        getrandom::fill(&mut random).ok()?;
        self.padding = random[1..1 + usize::from(random[0] & 15)].to_vec();
        let encoded = Zeroizing::new(self.encode_to_vec());
        zeroize::Zeroize::zeroize(&mut self.delta);
        Some(Zeroizing::new(compress_to_vec_zlib(&encoded, 1)))
    }

    pub(super) fn decompress(bytes: &[u8]) -> Option<Self> {
        let data = Zeroizing::new(decompress_to_vec_zlib_with_limit(bytes, MAX_MESSAGE).ok()?);
        let mut update = Self::decode(data.as_slice()).ok()?;
        // Padding has no semantic value. Never retain it in the reorder buffer.
        update.padding = Vec::new();
        Some(update)
    }
}

#[derive(Message)]
pub(super) struct Action {
    #[prost(message, optional, tag = "2")]
    pub data: Option<Data>,
    #[prost(message, optional, tag = "3")]
    pub resize: Option<Dimensions>,
    // EchoAck (#7) is only for local prediction. We display server state only.
}

#[derive(Message)]
pub(super) struct Data {
    #[prost(bytes, tag = "4")]
    pub bytes: Vec<u8>,
}

#[derive(Message, Clone, Copy, Eq, PartialEq)]
pub(super) struct Dimensions {
    #[prost(int32, tag = "5")]
    pub cols: i32,
    #[prost(int32, tag = "6")]
    pub rows: i32,
}

impl Dimensions {
    pub(super) fn new(cols: u16, rows: u16) -> Self {
        Self {
            cols: cols.into(),
            rows: rows.into(),
        }
    }
}

impl Action {
    pub(super) fn append_to(&self, delta: &mut Vec<u8>) {
        // Repeated, length-delimited field #1 of the input message.
        encoding::message::encode(1, self, delta);
    }
}

pub(super) struct Edit {
    pub vt: Vec<u8>,
    pub size: Option<Dimensions>,
}

/// Validate a complete delta before displaying or acknowledging any part of it.
/// Decode one operation at a time so a long run of empty fields cannot expand
/// into millions of heap-allocated message structs.
pub(super) fn decode_screen(mut delta: &[u8]) -> Option<Edit> {
    let mut vt = Vec::new();
    let mut size = None;
    while !delta.is_empty() {
        let (tag, wire) = encoding::decode_key(&mut delta).ok()?;
        if tag != 1 {
            encoding::skip_field(wire, tag, &mut delta, encoding::DecodeContext::default()).ok()?;
            continue;
        }
        if wire != encoding::WireType::LengthDelimited {
            return None;
        }
        let action = Action::decode_length_delimited(&mut delta).ok()?;
        if let Some(data) = action.data {
            vt.extend_from_slice(&data.bytes);
        }
        if let Some(dimensions) = action.resize {
            if !(2..=500).contains(&dimensions.cols) || !(1..=200).contains(&dimensions.rows) {
                return None;
            }
            size = Some(dimensions);
        }
    }
    Some(Edit { vt, size })
}

#[cfg(test)]
pub(super) fn screen_delta(delta: &[u8]) -> Option<Vec<u8>> {
    Some(decode_screen(delta)?.vt)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn wire_fields_match_ssp_and_do_not_render_echo_numbers() {
        let mut delta = vec![];
        Action {
            resize: Some(Dimensions::new(80, 24)),
            data: None,
        }
        .append_to(&mut delta);
        assert_eq!(delta, [10, 6, 26, 4, 40, 80, 48, 24]);
        delta.extend_from_slice(&[10, 4, 58, 2, 64, 1, 10, 5, 18, 3, 34, 1, b'Z']);
        assert_eq!(screen_delta(&delta).unwrap(), b"Z");
        delta.push(10);
        assert!(screen_delta(&delta).is_none());

        let update = Update {
            version: VERSION,
            target: 1,
            ..Default::default()
        };
        assert_eq!(update.encode_to_vec(), [8, 2, 16, 0, 24, 1, 32, 0, 40, 0]);
        let compressed = update.compress().unwrap();
        assert_eq!(Update::decompress(&compressed).unwrap().target, 1);
    }

    #[test]
    fn broken_and_oversized_compressed_states_are_ignored() {
        assert!(Update::decompress(b"not zlib").is_none());
        let oversized = compress_to_vec_zlib(&vec![0; MAX_MESSAGE + 1], 1);
        assert!(Update::decompress(&oversized).is_none());
    }
}
