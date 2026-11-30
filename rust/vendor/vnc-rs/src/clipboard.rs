//! Extended Clipboard messages carried by signed-length CutText records.
use std::fmt;
use std::io::{Read, Write};

use flate2::{read::ZlibDecoder, write::ZlibEncoder, Compression};
use tokio::io::{AsyncRead, AsyncReadExt};

use crate::{limits::MAX_TEXT, VncError};

const CAPS: u32 = 1 << 24;
const MAX_WIRE: usize = 4 * MAX_TEXT;
const MAX_UTF8_ON_WIRE: usize = 2 * MAX_TEXT + 1;

#[derive(Clone)]
pub enum ExtendedClipboard {
    Capabilities(u32),
    RequestText,
    Peek,
    Notify(bool),
    Provide(Option<String>),
}

impl fmt::Debug for ExtendedClipboard {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Capabilities(flags) => f.debug_tuple("Capabilities").field(flags).finish(),
            Self::RequestText => f.write_str("RequestText"),
            Self::Peek => f.write_str("Peek"),
            Self::Notify(text) => f.debug_tuple("Notify").field(text).finish(),
            Self::Provide(text) => f.debug_struct("Provide").field("has_text", &text.is_some()).finish(),
        }
    }
}

impl ExtendedClipboard {
    pub const TEXT: u32 = 1;
    pub const REQUEST: u32 = 1 << 25;
    pub const PEEK: u32 = 1 << 26;
    pub const NOTIFY: u32 = 1 << 27;
    pub const PROVIDE: u32 = 1 << 28;

    pub(crate) fn encode(self, output: &mut Vec<u8>) -> Result<(), VncError> {
        let mut tail = Vec::new();
        let flags = match self {
            Self::Capabilities(flags) => {
                // Zero unsolicited size: the peer should send Notify on copy.
                tail.resize((flags as u16).count_ones() as usize * 4, 0);
                CAPS | flags
            }
            Self::RequestText => Self::REQUEST | Self::TEXT,
            Self::Peek => Self::PEEK,
            Self::Notify(text) => Self::NOTIFY | (u32::from(text) * Self::TEXT),
            Self::Provide(None) => Self::PROVIDE,
            Self::Provide(Some(text)) => {
                if text.len() > MAX_TEXT {
                    return Err(VncError::InvalidImageData);
                }
                let text = text.replace('\n', "\r\n");
                let mut encoder = ZlibEncoder::new(Vec::new(), Compression::fast());
                encoder.write_all(&((text.len() + 1) as u32).to_be_bytes())?;
                encoder.write_all(text.as_bytes())?;
                encoder.write_all(&[0])?;
                tail = encoder.finish()?;
                Self::PROVIDE | Self::TEXT
            }
        };
        output.extend_from_slice(&[6, 0, 0, 0]);
        output.extend_from_slice(&(-((tail.len() + 4) as i32)).to_be_bytes());
        output.extend_from_slice(&flags.to_be_bytes());
        output.extend_from_slice(&tail);
        Ok(())
    }

    pub(crate) async fn read(
        reader: &mut (impl AsyncRead + Unpin),
        length: usize,
    ) -> Result<Option<Self>, VncError> {
        if length > MAX_WIRE {
            return Err(VncError::InvalidImageData);
        }
        let mut data = vec![0; length];
        reader.read_exact(&mut data).await?;
        Ok(Self::decode(&data))
    }

    fn decode(data: &[u8]) -> Option<Self> {
        let flags = u32::from_be_bytes(data.get(..4)?.try_into().ok()?);
        let tail = &data[4..];
        let has_text = flags & Self::TEXT != 0;
        if flags & CAPS != 0 {
            return (tail.len() == (flags as u16).count_ones() as usize * 4)
                .then_some(Self::Capabilities(flags & !CAPS));
        }
        match flags & 0xff00_0000 {
            Self::REQUEST if has_text && tail.is_empty() => Some(Self::RequestText),
            Self::PEEK if tail.is_empty() => Some(Self::Peek),
            Self::NOTIFY if tail.is_empty() => Some(Self::Notify(has_text)),
            Self::PROVIDE => Some(Self::Provide(has_text.then(|| Self::read_text(tail)).flatten())),
            _ => None,
        }
    }

    fn read_text(tail: &[u8]) -> Option<String> {
        // Text is the first format; do not inflate other advertised formats.
        let mut decoder = ZlibDecoder::new(tail);
        let mut length = [0; 4];
        decoder.read_exact(&mut length).ok()?;
        let len = u32::from_be_bytes(length) as usize;
        if len == 0 || len > MAX_UTF8_ON_WIRE {
            return None;
        }
        let mut text = vec![0; len];
        decoder.read_exact(&mut text).ok()?;
        if text.pop()? != 0 {
            return None;
        }
        let text = String::from_utf8(text).ok()?.replace("\r\n", "\n");
        (text.len() <= MAX_TEXT).then_some(text)
    }
}
