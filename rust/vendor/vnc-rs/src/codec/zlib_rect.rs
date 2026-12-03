use super::RectanglePool;
use crate::{PixelFormat, Rect, VncError, VncEvent};
use flate2::{Decompress, FlushDecompress, Status};
use std::future::Future;
use tokio::io::{AsyncRead, AsyncReadExt};

// RFB encoding 6 is a connection-wide zlib stream of ordinary wire pixels.
pub(crate) struct Decoder {
    stream: Decompress,
    input: Vec<u8>,
    pool: RectanglePool,
}

impl Decoder {
    pub(crate) fn new(pool: RectanglePool) -> Self {
        Self {
            stream: Decompress::new(true),
            input: Vec::new(),
            pool,
        }
    }

    pub(crate) async fn decode<S, F, Fut>(
        &mut self,
        format: &PixelFormat,
        rect: &Rect,
        input: &mut S,
        output: &F,
    ) -> Result<(), VncError>
    where
        S: AsyncRead + Unpin,
        F: Fn(VncEvent) -> Fut,
        Fut: Future<Output = Result<(), VncError>>,
    {
        crate::limits::dimensions(rect.width, rect.height)?;
        format.validate()?;
        let compressed_len = input.read_u32().await? as usize;
        if !(1..=crate::limits::MAX_COMPRESSED).contains(&compressed_len) {
            return Err(VncError::InvalidImageData);
        }
        self.input.resize(compressed_len, 0);
        input.read_exact(&mut self.input).await?;

        let len = usize::from(rect.width)
            * usize::from(rect.height)
            * usize::from(format.bits_per_pixel / 8);
        let mut pixels = self.pool.take(len);
        let start_in = self.stream.total_in();
        let start_out = self.stream.total_out();
        let mut consumed = 0;
        let mut written = 0;
        let mut overflow = [0];
        loop {
            // Even after all pixels are decoded, consume the sync-flush trailer.
            let target = if written == len {
                &mut overflow[..]
            } else {
                &mut pixels[written..]
            };
            let status = self
                .stream
                .decompress(&self.input[consumed..], target, FlushDecompress::None)
                .map_err(|_| VncError::InvalidImageData)?;
            let next_in = (self.stream.total_in() - start_in) as usize;
            let next_out = (self.stream.total_out() - start_out) as usize;
            if next_out > len {
                return Err(VncError::InvalidImageData);
            }
            if status == Status::StreamEnd {
                if next_in != compressed_len || next_out != len {
                    return Err(VncError::InvalidImageData);
                }
                self.stream.reset(true);
                break;
            }
            if next_in == consumed && next_out == written {
                if consumed != compressed_len || written != len {
                    return Err(VncError::InvalidImageData);
                }
                break;
            }
            consumed = next_in;
            written = next_out;
        }
        output(VncEvent::RawImage(*rect, pixels)).await
    }
}
