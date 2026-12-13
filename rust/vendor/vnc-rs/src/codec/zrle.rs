use crate::{PixelFormat, Rect, VncError, VncEvent};
use std::future::Future;
use tokio::io::{AsyncRead, AsyncReadExt};
use tracing::error;

use super::{fill_row, unpack_indices, zlib::ZlibReader, RectanglePool, TiledRectangle};

#[inline]
fn read_run_length(
    reader: &mut ZlibReader,
    mut part: u8,
    remaining: usize,
) -> Result<usize, VncError> {
    let mut run_length = 1;
    loop {
        run_length += usize::from(part);
        if run_length > remaining {
            return Err(VncError::InvalidImageData);
        }
        if part != 255 {
            return Ok(run_length);
        }
        part = reader.read_u8()?;
    }
}

#[inline]
fn read_true_color(
    reader: &mut ZlibReader,
    pad: bool,
    compressed_bpp: usize,
) -> Result<[u8; 4], VncError> {
    let mut buf = [255; 4];
    reader.read_bytes(&mut buf[pad as usize..pad as usize + compressed_bpp])?;
    Ok(buf)
}

struct Tile<'a> {
    pixels: &'a mut [u8],
    stride: usize,
    width: usize,
    bpp: usize,
}

impl Tile<'_> {
    fn rows(&mut self) -> impl ExactSizeIterator<Item = &mut [u8]> {
        let row_bytes = self.width * self.bpp;
        self.pixels
            .chunks_mut(self.stride)
            .map(move |row| &mut row[..row_bytes])
    }

    fn indexed<const BPP: usize>(
        &mut self,
        reader: &mut ZlibReader<'_>,
        palette: &[u8],
    ) -> Result<(), VncError> {
        let colors = palette.as_chunks::<BPP>().0;
        match colors.len() {
            2 => self.unpack::<BPP, 8>(reader, colors),
            3..=4 => self.unpack::<BPP, 4>(reader, colors),
            5..=16 => self.unpack::<BPP, 2>(reader, colors),
            _ => Err(VncError::InvalidImageData),
        }
    }

    fn unpack<const BPP: usize, const N: usize>(
        &mut self,
        reader: &mut ZlibReader<'_>,
        colors: &[[u8; BPP]],
    ) -> Result<(), VncError> {
        let len = self.width.div_ceil(N);
        let mut scratch = [0; 32];
        for row in self.rows() {
            let packed = reader.read_span(&mut scratch[..len])?;
            unpack_indices::<BPP, N>(row.as_chunks_mut::<BPP>().0, packed, colors)?;
        }
        Ok(())
    }

    fn runs<const BPP: usize>(
        &mut self,
        reader: &mut ZlibReader<'_>,
        palette: &[u8],
        alpha_first: bool,
        wire_bytes: usize,
    ) -> Result<(), VncError> {
        let colors = palette.as_chunks::<BPP>().0;
        let width = self.width;
        let mut rows = self.rows();
        let mut remaining = width * rows.len();
        let mut dst: &mut [[u8; BPP]] = &mut [];
        while remaining > 0 {
            let (color, mut count) = if colors.is_empty() {
                let mut color = [255; BPP];
                // A compact 32-bit pixel and the first length byte form one word.
                let first = if wire_bytes == 3 {
                    let mut buf = [0; 4];
                    let word = reader.read_span(&mut buf)?;
                    let start = usize::from(alpha_first);
                    color[start..start + 3].copy_from_slice(&word[..3]);
                    word[3]
                } else {
                    reader.read_bytes(&mut color)?;
                    reader.read_u8()?
                };
                (color, read_run_length(reader, first, remaining)?)
            } else {
                let code = reader.read_u8()?;
                let color = *colors
                    .get(usize::from(code & 0x7f))
                    .ok_or(VncError::InvalidImageData)?;
                let count = if code < 128 {
                    1
                } else {
                    let first = reader.read_u8()?;
                    read_run_length(reader, first, remaining)?
                };
                (color, count)
            };
            remaining -= count;
            // A run can span multiple rows, but it cannot enter the next tile.
            while count > dst.len() {
                dst.fill(color);
                count -= dst.len();
                dst = rows
                    .next()
                    .ok_or(VncError::InvalidImageData)?
                    .as_chunks_mut::<BPP>()
                    .0;
            }
            let (head, tail) = dst.split_at_mut(count);
            head.fill(color);
            dst = tail;
        }
        Ok(())
    }
}

pub struct Decoder {
    decompressor: Option<flate2::Decompress>,
    zlib_data: Vec<u8>,
    zlib_buf: Vec<u8>,
    palette: Vec<u8>,
    rect_buffers: RectanglePool,
    emit_fills: bool,
}

impl Decoder {
    #[cfg(test)]
    pub fn new() -> Self {
        Self::with_pool(RectanglePool::default(), false)
    }

    pub fn with_pool(rect_buffers: RectanglePool, emit_fills: bool) -> Self {
        Self {
            decompressor: Some(flate2::Decompress::new(true)),
            zlib_data: Vec::new(),
            zlib_buf: Vec::new(),
            palette: Vec::with_capacity(128 * 4),
            rect_buffers,
            emit_fills,
        }
    }

    pub async fn decode<S, F, Fut>(
        &mut self,
        format: &PixelFormat,
        rect: &Rect,
        input: &mut S,
        output_func: &F,
    ) -> Result<(), VncError>
    where
        S: AsyncRead + Unpin,
        F: Fn(VncEvent) -> Fut,
        Fut: Future<Output = Result<(), VncError>>,
    {
        crate::limits::dimensions(rect.width, rect.height)?;
        format.validate()?;
        let data_len = input.read_u32().await? as usize;
        if data_len > crate::limits::MAX_COMPRESSED {
            return Err(VncError::InvalidImageData);
        }
        self.zlib_data.resize(data_len, 0);
        input.read_exact(&mut self.zlib_data).await?;
        let decompressor = self.decompressor.take().ok_or(VncError::InvalidImageData)?;
        let zlib_buf = std::mem::take(&mut self.zlib_buf);
        let mut reader = ZlibReader::with_buffer(decompressor, &self.zlib_data, zlib_buf);

        let bpp = format.bits_per_pixel as usize / 8;
        let pixel_mask = if format.true_color_flag != 0 {
            ((format.red_max as u32) << format.red_shift)
                | ((format.green_max as u32) << format.green_shift)
                | ((format.blue_max as u32) << format.blue_shift)
        } else {
            0
        };

        let (compressed_bpp, alpha_at_first) =
            if format.bits_per_pixel == 32 && format.true_color_flag > 0 && format.depth <= 24 {
                if pixel_mask & 0x000000ff == 0 {
                    // rgb at the most significant bits
                    // if format.big_endian_flag is set
                    // then decompressed data is expected to be [rgb.0, rgb.1, rgb.2, alpha]
                    // otherwise the decompressed data should be [alpha, rgb.0, rgb.1, rgb.2]
                    (3, format.big_endian_flag == 0)
                } else if pixel_mask & 0xff000000 == 0 {
                    // rgb at the least significant bits
                    // if format.big_endian_flag is set
                    // then decompressed data is expected to be [alpha, rgb.0, rgb.1, rgb.2]
                    // otherwise the decompressed data should be [rgb.0, rgb.1, rgb.2, alpha]
                    (3, format.big_endian_flag > 0)
                } else {
                    (4, false)
                }
            } else {
                (bpp, false)
            };

        let rect_w = usize::from(rect.width);
        let rect_h = usize::from(rect.height);
        let rect_stride = rect_w * bpp;
        let mut image = TiledRectangle::new(
            &self.rect_buffers,
            rect_stride * rect_h,
            self.emit_fills && bpp == 4,
        );
        let mut scratch = [0u8; 64 * 3];

        let mut y = 0u16;
        while y < rect.height {
            let height = (rect.height - y).min(64);
            let mut x = 0u16;
            while x < rect.width {
                let width = (rect.width - x).min(64);
                let (w, h) = (usize::from(width), usize::from(height));
                let start = usize::from(y) * rect_stride + usize::from(x) * bpp;
                let end = start + (h - 1) * rect_stride + w * bpp;
                x += width;

                let control = reader.read_u8()?;
                let is_rle = control & 0x80 > 0;
                let palette_size = control & 0x7f;
                self.palette.clear();

                for _ in 0..palette_size {
                    let px = read_true_color(&mut reader, alpha_at_first, compressed_bpp)?;
                    self.palette.extend_from_slice(&px[..bpp]);
                }

                if control == 1 && image.defer(&self.palette) {
                    continue;
                }
                let mut tile = Tile {
                    pixels: &mut image.pixels(usize::from(y + height) * rect_stride)[start..end],
                    stride: rect_stride,
                    width: w,
                    bpp,
                };
                match (is_rle, palette_size) {
                    (false, 0) => {
                        for row in tile.rows() {
                            if compressed_bpp == bpp {
                                reader.read_bytes(row)?;
                            } else {
                                let wire =
                                    reader.read_span(&mut scratch[..w * 3])?.as_chunks::<3>().0;
                                let output = row.as_chunks_mut::<4>().0;
                                if alpha_at_first {
                                    for (pixel, &[a, b, c]) in output.iter_mut().zip(wire) {
                                        *pixel = [255, a, b, c];
                                    }
                                } else {
                                    for (pixel, &[a, b, c]) in output.iter_mut().zip(wire) {
                                        *pixel = [a, b, c, 255];
                                    }
                                }
                            }
                        }
                    }
                    (false, 1) => {
                        let color = self.palette.get(..bpp).ok_or(VncError::InvalidImageData)?;
                        for row in tile.rows() {
                            fill_row(row, color);
                        }
                    }
                    (false, 2..=16) => match bpp {
                        4 => tile.indexed::<4>(&mut reader, &self.palette)?,
                        2 => tile.indexed::<2>(&mut reader, &self.palette)?,
                        1 => tile.indexed::<1>(&mut reader, &self.palette)?,
                        _ => return Err(VncError::WrongPixelFormat),
                    },
                    (true, 0 | 2..=127) => match bpp {
                        4 => tile.runs::<4>(
                            &mut reader,
                            &self.palette,
                            alpha_at_first,
                            compressed_bpp,
                        )?,
                        2 => tile.runs::<2>(&mut reader, &self.palette, false, 2)?,
                        1 => tile.runs::<1>(&mut reader, &self.palette, false, 1)?,
                        _ => return Err(VncError::WrongPixelFormat),
                    },
                    (rle, pal) => {
                        error!("ZRLE subencoding error {:?}", (rle, pal));
                        return Err(VncError::InvalidImageData);
                    }
                }
            }
            y += height;
        }

        let (decompressor, zlib_buf) = reader.into_parts()?;
        self.decompressor = Some(decompressor);
        self.zlib_buf = zlib_buf;
        output_func(image.event(*rect)).await?;

        Ok(())
    }
}

#[cfg(test)]
mod tests;
