use crate::{EncodingHints, ExtendedClipboard, PixelFormat, Rect, VncEncoding, VncError};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};

pub(super) const FENCE_BLOCK_BEFORE: u32 = 1;
pub(super) const FENCE_REQUEST: u32 = 1 << 31;
const MAX_FENCE_PAYLOAD: usize = 64;

#[derive(Debug)]
pub(super) enum ClientMsg {
    SetPixelFormat(PixelFormat),
    SetEncodings(Vec<VncEncoding>, EncodingHints),
    SetQemuAudio(bool),
    FramebufferUpdateRequest(Rect, u8),
    ContinuousUpdates {
        enable: bool,
        rect: Rect,
    },
    Fence {
        flags: u32,
        payload: Vec<u8>,
    },
    KeyEvent(u32, bool),
    PointerEvent(u16, u16, u8),
    ClientCutText(String),
    Clipboard(ExtendedClipboard),
    #[cfg(not(target_arch = "wasm32"))]
    SetDesktopSize(crate::DesktopLayout),
}

impl ClientMsg {
    pub(super) fn encode_into(self, payload: &mut Vec<u8>) -> Result<(), VncError> {
        match self {
            ClientMsg::SetPixelFormat(pf) => {
                payload.extend_from_slice(&[0_u8, 0, 0, 0]);
                payload.extend(<PixelFormat as Into<Vec<u8>>>::into(pf));
                Ok(())
            }
            ClientMsg::SetEncodings(encodings, hints) => {
                let hints = hints.wire_values()?;
                let count = u16::try_from(encodings.len() + hints.clone().count())
                    .map_err(|_| VncError::InvalidImageData)?;
                payload.extend_from_slice(&[2, 0]);
                payload.extend_from_slice(&count.to_be_bytes());
                for e in encodings {
                    payload.extend_from_slice(&u32::from(e).to_be_bytes());
                }
                for hint in hints {
                    payload.extend_from_slice(&hint.to_be_bytes());
                }
                Ok(())
            }
            ClientMsg::SetQemuAudio(true) => {
                // SetFormat (S16, stereo) must precede Enable on the wire.
                payload.extend_from_slice(&[255, 1, 0, 2, 3, 2]);
                payload.extend_from_slice(&crate::QEMU_AUDIO_RATE.to_be_bytes());
                payload.extend_from_slice(&[255, 1, 0, 0]);
                Ok(())
            }
            ClientMsg::SetQemuAudio(false) => {
                payload.extend_from_slice(&[255, 1, 0, 1]);
                Ok(())
            }
            ClientMsg::FramebufferUpdateRequest(rect, incremental) => {
                payload.extend_from_slice(&[3, incremental]);
                payload.extend_from_slice(&rect.x.to_be_bytes());
                payload.extend_from_slice(&rect.y.to_be_bytes());
                payload.extend_from_slice(&rect.width.to_be_bytes());
                payload.extend_from_slice(&rect.height.to_be_bytes());
                Ok(())
            }
            ClientMsg::ContinuousUpdates { enable, rect } => {
                payload.extend_from_slice(&[150, u8::from(enable)]);
                for value in [rect.x, rect.y, rect.width, rect.height] {
                    payload.extend_from_slice(&value.to_be_bytes());
                }
                Ok(())
            }
            ClientMsg::Fence {
                flags,
                payload: data,
            } => {
                if data.len() > MAX_FENCE_PAYLOAD {
                    return Err(VncError::InvalidImageData);
                }
                payload.extend_from_slice(&[248, 0, 0, 0]);
                payload.extend_from_slice(&flags.to_be_bytes());
                payload.push(data.len() as u8);
                payload.extend_from_slice(&data);
                Ok(())
            }
            ClientMsg::KeyEvent(keycode, down) => {
                payload.extend_from_slice(&[4, down as u8, 0, 0]);
                payload.extend_from_slice(&keycode.to_be_bytes());
                Ok(())
            }
            ClientMsg::PointerEvent(x, y, mask) => {
                payload.extend_from_slice(&[5, mask]);
                payload.extend_from_slice(&x.to_be_bytes());
                payload.extend_from_slice(&y.to_be_bytes());
                Ok(())
            }
            #[cfg(not(target_arch = "wasm32"))]
            ClientMsg::SetDesktopSize(layout) => {
                layout.validate()?;
                payload.extend_from_slice(&[251, 0]);
                payload.extend_from_slice(&layout.width.to_be_bytes());
                payload.extend_from_slice(&layout.height.to_be_bytes());
                payload.extend_from_slice(&[layout.screens.len() as u8, 0]);
                for screen in layout.screens {
                    payload.extend_from_slice(&screen.id.to_be_bytes());
                    payload.extend_from_slice(&screen.x.to_be_bytes());
                    payload.extend_from_slice(&screen.y.to_be_bytes());
                    payload.extend_from_slice(&screen.width.to_be_bytes());
                    payload.extend_from_slice(&screen.height.to_be_bytes());
                    payload.extend_from_slice(&screen.flags.to_be_bytes());
                }
                // Some servers release resize confirmations only with an outstanding
                // update request. Keep it ordered with the resize and bounded to one pixel.
                payload.extend_from_slice(&[3, 1, 0, 0, 0, 0, 0, 1, 0, 1]);
                Ok(())
            }
            ClientMsg::ClientCutText(s) => {
                payload.extend_from_slice(&[6_u8, 0, 0, 0]);
                payload.extend_from_slice(&(s.len() as u32).to_be_bytes());
                payload.extend_from_slice(s.as_bytes());
                Ok(())
            }
            ClientMsg::Clipboard(message) => message.encode(payload),
        }
    }

    pub(super) async fn write<S>(self, writer: &mut S) -> Result<(), VncError>
    where
        S: AsyncWrite + Unpin,
    {
        let mut payload = Vec::with_capacity(64);
        self.encode_into(&mut payload)?;
        writer.write_all(&payload).await?;
        writer.flush().await?;
        Ok(())
    }
}

#[derive(Debug)]
pub(super) enum ServerMsg {
    FramebufferUpdate(u16),
    SetColorMapEntries,
    Bell,
    Qemu,
    ServerCutText(String),
    Clipboard(Option<ExtendedClipboard>),
    EndOfContinuousUpdates,
    Fence { flags: u32, payload: Vec<u8> },
}

impl ServerMsg {
    pub(super) async fn read<S>(reader: &mut S) -> Result<Self, VncError>
    where
        S: AsyncRead + Unpin,
    {
        let server_msg = reader.read_u8().await?;

        match server_msg {
            0 => {
                // FramebufferUpdate
                //   +--------------+--------------+----------------------+
                //   | No. of bytes | Type [Value] | Description          |
                //   +--------------+--------------+----------------------+
                //   | 1            | U8 [0]       | message-type         |
                //   | 1            |              | padding              |
                //   | 2            | U16          | number-of-rectangles |
                //   +--------------+--------------+----------------------+
                let _padding = reader.read_u8().await?;
                let rects = reader.read_u16().await?;
                Ok(ServerMsg::FramebufferUpdate(rects))
            }
            1 => {
                // SetColorMapEntries
                // +--------------+--------------+------------------+
                // | No. of bytes | Type [Value] | Description      |
                // +--------------+--------------+------------------+
                // | 1            | U8 [1]       | message-type     |
                // | 1            |              | padding          |
                // | 2            | U16          | first-color      |
                // | 2            | U16          | number-of-colors |
                // +--------------+--------------+------------------+
                let _padding = reader.read_u8().await?;
                let _first_color = reader.read_u16().await?;
                let num_colors = usize::from(reader.read_u16().await?);
                let mut remaining = num_colors * 6;
                let mut scratch = [0u8; 384];
                while remaining > 0 {
                    let take = remaining.min(scratch.len());
                    reader.read_exact(&mut scratch[..take]).await?;
                    remaining -= take;
                }
                Ok(ServerMsg::SetColorMapEntries)
            }
            2 => {
                // Bell
                //   +--------------+--------------+--------------+
                //   | No. of bytes | Type [Value] | Description  |
                //   +--------------+--------------+--------------+
                //   | 1            | U8 [2]       | message-type |
                //   +--------------+--------------+--------------+
                Ok(ServerMsg::Bell)
            }
            3 => {
                // ServerCutText
                // +--------------+--------------+--------------+
                // | No. of bytes | Type [Value] | Description  |
                // +--------------+--------------+--------------+
                // | 1            | U8 [3]       | message-type |
                // | 3            |              | padding      |
                // | 4            | U32          | length       |
                // | length       | U8 array     | text         |
                // +--------------+--------------+--------------+
                let mut padding = [0; 3];
                reader.read_exact(&mut padding).await?;
                let length = reader.read_i32().await?;
                if length < 0 {
                    return Ok(Self::Clipboard(
                        ExtendedClipboard::read(reader, length.unsigned_abs() as usize).await?,
                    ));
                }
                if length as usize > crate::limits::MAX_TEXT {
                    return Err(VncError::InvalidImageData);
                }
                let mut text = vec![0; length as usize];
                reader.read_exact(&mut text).await?;
                Ok(Self::ServerCutText(
                    String::from_utf8_lossy(&text).into_owned(),
                ))
            }
            150 => Ok(Self::EndOfContinuousUpdates),
            248 => {
                let mut padding = [0; 3];
                reader.read_exact(&mut padding).await?;
                let flags = reader.read_u32().await?;
                let len = usize::from(reader.read_u8().await?);
                if len > MAX_FENCE_PAYLOAD {
                    return Err(VncError::InvalidImageData);
                }
                let mut payload = vec![0; len];
                reader.read_exact(&mut payload).await?;
                Ok(Self::Fence { flags, payload })
            }
            255 => Ok(Self::Qemu),
            _ => Err(VncError::WrongServerMessage),
        }
    }
}
