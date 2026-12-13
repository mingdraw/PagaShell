use super::{zlib::ZlibReader, RectanglePool};
use crate::{PixelFormat, Rect, VncError, VncEvent};
use std::future::Future;
use tokio::io::{AsyncRead, AsyncReadExt};
use zune_jpeg::{
    zune_core::{bytestream::ZCursor, colorspace::ColorSpace, options::DecoderOptions},
    JpegDecoder,
};

pub(crate) struct Decoder {
    streams: [Option<flate2::Decompress>; 4],
    compressed: Vec<u8>,
    inflate_buffer: Vec<u8>,
    pool: RectanglePool,
    emit_fills: bool,
}

impl Decoder {
    #[cfg(test)]
    pub(crate) fn new() -> Self {
        Self::with_pool(RectanglePool::default(), false)
    }

    pub(crate) fn with_pool(pool: RectanglePool, emit_fills: bool) -> Self {
        Self {
            streams: std::array::from_fn(|_| Some(flate2::Decompress::new(true))),
            compressed: Vec::new(),
            inflate_buffer: Vec::new(),
            pool,
            emit_fills,
        }
    }

    pub(crate) async fn decode<S, F, Fut>(
        &mut self,
        format: &PixelFormat,
        rect: &Rect,
        input: &mut S,
        output: &F,
    ) -> Result<bool, VncError>
    where
        S: AsyncRead + Unpin,
        F: Fn(VncEvent) -> Fut,
        Fut: Future<Output = Result<(), VncError>>,
    {
        crate::limits::dimensions(rect.width, rect.height)?;
        let format = TightFormat::new(*format)?;
        let width = usize::from(rect.width);
        let height = usize::from(rect.height);
        let count = width * height;
        let control = input.read_u8().await?;
        for (i, stream) in self.streams.iter_mut().enumerate() {
            if control & (1 << i) != 0 {
                *stream = Some(flate2::Decompress::new(true));
            }
        }

        let mode = control >> 4;
        let image = match mode {
            8 => {
                let mut wire = [0; 4];
                input.read_exact(&mut wire[..format.tight_bpp()]).await?;
                let color = format.expand(&wire);
                if self.emit_fills && format.bpp() == 4 {
                    output(VncEvent::Fill(*rect, color)).await?;
                    return Ok(false);
                }
                let mut image = self.pool.take(count * format.bpp());
                super::fill_row(&mut image, &color[..format.bpp()]);
                image
            }
            9 => {
                read_compact_block(input, &mut self.compressed).await?;
                format.decode_jpeg(&self.compressed, width, height, &self.pool)?
            }
            0..=7 => {
                let filter = if mode & 4 != 0 {
                    input.read_u8().await?
                } else {
                    0
                };
                let stream = usize::from(mode & 3);
                match filter {
                    0 if format.compact => {
                        let mut image = self.pool.take(count * 4);
                        let pixels = image.as_chunks_mut::<4>().0;
                        if count < 4 {
                            let mut literal = [0; 9];
                            let rgb = &mut literal[..count * 3];
                            input.read_exact(rgb).await?;
                            format.expand_rgb(rgb, pixels);
                        } else {
                            // Expand directly from inflate's buffer. Only a span
                            // crossing a refill boundary needs a temporary copy.
                            self.inflate(stream, input, |reader| {
                                let mut scratch = [0; 1024 * 3];
                                for chunk in pixels.chunks_mut(1024) {
                                    let rgb = reader.read_span(&mut scratch[..chunk.len() * 3])?;
                                    format.expand_rgb(rgb, chunk);
                                }
                                Ok(())
                            })
                            .await?;
                        }
                        image
                    }
                    0 => self.read_basic(stream, input, count * format.bpp()).await?,
                    1 => match format.bpp() {
                        4 => {
                            self.decode_palette::<4>(stream, format, width, height, input)
                                .await?
                        }
                        2 => {
                            self.decode_palette::<2>(stream, format, width, height, input)
                                .await?
                        }
                        _ => return Err(VncError::WrongPixelFormat),
                    },
                    2 => {
                        let data = self
                            .read_basic(stream, input, count * format.tight_bpp())
                            .await?;
                        let mut image = self.pool.take(count * format.bpp());
                        format.decode_gradient(width, &data, &mut image);
                        self.pool.recycle(data);
                        image
                    }
                    _ => return Err(VncError::InvalidImageData),
                }
            }
            _ => return Err(VncError::InvalidImageData),
        };
        output(VncEvent::RawImage(*rect, image)).await?;
        Ok(mode == 9)
    }

    async fn decode_palette<const BPP: usize>(
        &mut self,
        stream: usize,
        format: TightFormat,
        width: usize,
        height: usize,
        input: &mut (impl AsyncRead + Unpin),
    ) -> Result<Vec<u8>, VncError> {
        let colors = usize::from(input.read_u8().await?) + 1;
        if colors < 2 {
            return Err(VncError::InvalidImageData);
        }
        let mut palette = [[0; BPP]; 256];
        let mut wire = [0; 4];
        for color in &mut palette[..colors] {
            input.read_exact(&mut wire[..format.tight_bpp()]).await?;
            color.copy_from_slice(&format.expand(&wire)[..BPP]);
        }
        let row_len = if colors == 2 {
            width.div_ceil(8)
        } else {
            width
        };
        let data = self.read_basic(stream, input, row_len * height).await?;
        let mut image = self.pool.take(width * height * BPP);
        let pixels = image.as_chunks_mut::<BPP>().0;
        if colors == 2 {
            for (row, target) in data
                .chunks_exact(row_len)
                .zip(pixels.chunks_exact_mut(width))
            {
                super::unpack_indices::<BPP, 8>(target, row, &palette[..2])?;
            }
        } else {
            super::unpack_indices::<BPP, 1>(pixels, &data, &palette[..colors])?;
        }
        self.pool.recycle(data);
        Ok(image)
    }

    async fn read_basic(
        &mut self,
        stream: usize,
        input: &mut (impl AsyncRead + Unpin),
        len: usize,
    ) -> Result<Vec<u8>, VncError> {
        let mut data = self.pool.take(len);
        if len < 12 {
            input.read_exact(&mut data).await?;
        } else {
            self.inflate(stream, input, |reader| reader.read_bytes(&mut data))
                .await?;
        }
        Ok(data)
    }

    async fn inflate(
        &mut self,
        stream: usize,
        input: &mut (impl AsyncRead + Unpin),
        read: impl FnOnce(&mut ZlibReader<'_>) -> std::io::Result<()>,
    ) -> Result<(), VncError> {
        read_compact_block(input, &mut self.compressed).await?;
        let mut reader = ZlibReader::with_buffer(
            self.streams[stream]
                .take()
                .ok_or(VncError::InvalidImageData)?,
            &self.compressed,
            std::mem::take(&mut self.inflate_buffer),
        );
        read(&mut reader)?;
        let (decompressor, buffer) = reader.into_parts()?;
        self.streams[stream] = Some(decompressor);
        self.inflate_buffer = buffer;
        Ok(())
    }
}

async fn read_compact_block(
    input: &mut (impl AsyncRead + Unpin),
    buffer: &mut Vec<u8>,
) -> Result<(), VncError> {
    let first = usize::from(input.read_u8().await?);
    let mut len = first & 127;
    if first & 128 != 0 {
        let second = usize::from(input.read_u8().await?);
        len |= (second & 127) << 7;
        if second & 128 != 0 {
            len |= usize::from(input.read_u8().await?) << 14;
        }
    }
    // Tight's length field is at most 22 bits, below the limit for other codecs.
    if len == 0 {
        return Err(VncError::InvalidImageData);
    }
    buffer.resize(len, 0);
    input.read_exact(buffer).await?;
    Ok(())
}

#[derive(Clone, Copy)]
struct TightFormat {
    pf: PixelFormat,
    max: [u16; 3],
    shift: [u8; 3],
    compact: bool,
    padding: u32,
}

impl TightFormat {
    fn new(pf: PixelFormat) -> Result<Self, VncError> {
        pf.validate()?;
        let max = [pf.red_max, pf.green_max, pf.blue_max];
        let shift = [pf.red_shift, pf.green_shift, pf.blue_shift];
        let rgb32 = pf.bits_per_pixel == 32 && max == [255; 3];
        let compact = rgb32 && pf.depth == 24;
        if pf.true_color_flag == 0 || (!rgb32 && pf.bits_per_pixel != 16) {
            return Err(VncError::WrongPixelFormat);
        }
        let colors = (u32::from(max[0]) << shift[0])
            | (u32::from(max[1]) << shift[1])
            | (u32::from(max[2]) << shift[2]);
        Ok(Self {
            pf,
            max,
            shift,
            compact,
            padding: if rgb32 { !colors } else { 0 },
        })
    }

    fn bpp(self) -> usize {
        usize::from(self.pf.bits_per_pixel / 8)
    }

    fn tight_bpp(self) -> usize {
        if self.compact {
            3
        } else {
            self.bpp()
        }
    }

    fn pack(self, rgb: [u16; 3]) -> [u8; 4] {
        let word = self.padding
            | (u32::from(rgb[0]) << self.shift[0])
            | (u32::from(rgb[1]) << self.shift[1])
            | (u32::from(rgb[2]) << self.shift[2]);
        match (self.bpp(), self.pf.big_endian_flag != 0) {
            (2, true) => {
                let [a, b] = (word as u16).to_be_bytes();
                [a, b, 0, 0]
            }
            (_, true) => word.to_be_bytes(),
            (_, false) => word.to_le_bytes(),
        }
    }

    fn expand(self, tight: &[u8]) -> [u8; 4] {
        if self.compact {
            self.pack([
                u16::from(tight[0]),
                u16::from(tight[1]),
                u16::from(tight[2]),
            ])
        } else {
            let mut pixel = [0; 4];
            pixel[..self.bpp()].copy_from_slice(&tight[..self.bpp()]);
            pixel
        }
    }

    fn expand_rgb(self, rgb: &[u8], pixels: &mut [[u8; 4]]) {
        let pairs = pixels.iter_mut().zip(rgb.as_chunks::<3>().0);
        match (self.shift, self.pf.big_endian_flag) {
            ([16, 8, 0], 0) | ([8, 16, 24], 1) => {
                for (dst, &[r, g, b]) in pairs {
                    *dst = [b, g, r, 255];
                }
            }
            ([0, 8, 16], 0) | ([24, 16, 8], 1) => {
                for (dst, &[r, g, b]) in pairs {
                    *dst = [r, g, b, 255];
                }
            }
            _ => {
                for (dst, src) in pairs {
                    *dst = self.expand(src);
                }
            }
        }
    }

    fn components(self, tight: &[u8]) -> [u16; 3] {
        if self.compact {
            return [
                u16::from(tight[0]),
                u16::from(tight[1]),
                u16::from(tight[2]),
            ];
        }
        let big = self.pf.big_endian_flag != 0;
        let word = if self.bpp() == 2 {
            let pair = [tight[0], tight[1]];
            u32::from(if big {
                u16::from_be_bytes(pair)
            } else {
                u16::from_le_bytes(pair)
            })
        } else {
            let bytes = tight.try_into().expect("4-byte Tight pixel");
            if big {
                u32::from_be_bytes(bytes)
            } else {
                u32::from_le_bytes(bytes)
            }
        };
        std::array::from_fn(|i| ((word >> self.shift[i]) as u16) & self.max[i])
    }

    fn decode_gradient(self, width: usize, data: &[u8], image: &mut [u8]) {
        let mut above = vec![[0_u16; 3]; width];
        for (row, target) in data
            .chunks_exact(width * self.tight_bpp())
            .zip(image.chunks_exact_mut(width * self.bpp()))
        {
            let mut left = [0; 3];
            let mut upper_left = [0; 3];
            for ((src, dst), upper) in row
                .chunks_exact(self.tight_bpp())
                .zip(target.chunks_exact_mut(self.bpp()))
                .zip(&mut above)
            {
                let delta = self.components(src);
                let rgb = std::array::from_fn(|i| {
                    let max = i32::from(self.max[i]);
                    let predicted = (i32::from(upper[i]) + i32::from(left[i])
                        - i32::from(upper_left[i]))
                    .clamp(0, max);
                    ((predicted + i32::from(delta[i])) & max) as u16
                });
                upper_left = *upper;
                *upper = rgb;
                left = rgb;
                dst.copy_from_slice(&self.pack(rgb)[..self.bpp()]);
            }
        }
    }

    fn decode_jpeg(
        self,
        jpeg: &[u8],
        width: usize,
        height: usize,
        pool: &RectanglePool,
    ) -> Result<Vec<u8>, VncError> {
        let endian = self.pf.big_endian_flag;
        let direct = match (self.bpp() == 4, endian, self.shift) {
            (true, 0, [0, 8, 16]) | (true, 1, [24, 16, 8]) => Some(ColorSpace::RGBA),
            (true, 0, [16, 8, 0]) | (true, 1, [8, 16, 24]) => Some(ColorSpace::BGRA),
            _ => None,
        };
        let expected = direct.unwrap_or(ColorSpace::RGB);
        let options = DecoderOptions::default()
            .set_max_width(width)
            .set_max_height(height)
            .jpeg_set_out_colorspace(expected);
        let mut decoder = JpegDecoder::new_with_options(ZCursor::new(jpeg), options);
        decoder
            .decode_headers()
            .map_err(|_| VncError::InvalidImageData)?;
        let count = width * height;
        let jpeg_bpp = if direct.is_some() { 4 } else { 3 };
        if decoder.dimensions() != Some((width, height))
            || decoder.output_colorspace() != Some(expected)
            || decoder.output_buffer_size() != Some(count * jpeg_bpp)
        {
            return Err(VncError::InvalidImageData);
        }
        let mut decoded = pool.take(count * jpeg_bpp);
        decoder
            .decode_into(&mut decoded)
            .map_err(|_| VncError::InvalidImageData)?;
        if direct.is_some() {
            return Ok(decoded);
        }
        let mut image = pool.take(count * self.bpp());
        for (rgb, dst) in decoded
            .chunks_exact(3)
            .zip(image.chunks_exact_mut(self.bpp()))
        {
            let rgb = std::array::from_fn(|i| {
                ((u32::from(rgb[i]) * u32::from(self.max[i]) + 127) / 255) as u16
            });
            dst.copy_from_slice(&self.pack(rgb)[..self.bpp()]);
        }
        pool.recycle(decoded);
        Ok(image)
    }
}
