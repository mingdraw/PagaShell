use super::{RectanglePool, TiledRectangle};
use crate::{PixelFormat, Rect, VncError, VncEvent};
use std::future::Future;
use tokio::io::{AsyncRead, AsyncReadExt};

const RAW: u8 = 1;
const BACKGROUND: u8 = 2;
const FOREGROUND: u8 = 4;
const SUBRECTS: u8 = 8;
const COLOURED: u8 = 16;

pub(crate) struct Decoder {
    pool: RectanglePool,
    emit_fills: bool,
}

impl Decoder {
    pub(crate) fn new(pool: RectanglePool, emit_fills: bool) -> Self {
        Self { pool, emit_fills }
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
        let bpp = usize::from(format.bits_per_pixel / 8);
        let width = usize::from(rect.width);
        let height = usize::from(rect.height);
        let stride = width * bpp;
        let mut image =
            TiledRectangle::new(&self.pool, stride * height, self.emit_fills && bpp == 4);
        let mut background = None;
        let mut foreground = None;

        for y in (0..height).step_by(16) {
            for x in (0..width).step_by(16) {
                let tile_width = (width - x).min(16);
                let tile_height = (height - y).min(16);
                let flags = input.read_u8().await?;
                let start = y * stride + x * bpp;
                let band_end = (y + tile_height) * stride;
                if flags & RAW != 0 {
                    let pixels = image.pixels(band_end);
                    for row in 0..tile_height {
                        let offset = start + row * stride;
                        input
                            .read_exact(&mut pixels[offset..offset + tile_width * bpp])
                            .await?;
                    }
                    background = None;
                    foreground = None;
                    continue;
                }
                if flags & !31 != 0 || flags & (FOREGROUND | COLOURED) == (FOREGROUND | COLOURED) {
                    return Err(VncError::InvalidImageData);
                }
                if flags & BACKGROUND != 0 {
                    background = Some(read_pixel(input, bpp).await?);
                }
                let bg = background.ok_or(VncError::InvalidImageData)?;
                if flags & FOREGROUND != 0 {
                    foreground = Some(read_pixel(input, bpp).await?);
                } else if flags & COLOURED != 0 {
                    foreground = None;
                }
                if flags & SUBRECTS == 0 && image.defer(&bg) {
                    continue;
                }
                let pixels = image.pixels(band_end);
                fill(
                    &mut pixels[start..],
                    stride,
                    tile_width,
                    tile_height,
                    &bg[..bpp],
                );
                if flags & SUBRECTS == 0 {
                    continue;
                }
                for _ in 0..input.read_u8().await? {
                    let color = if flags & COLOURED != 0 {
                        read_pixel(input, bpp).await?
                    } else {
                        foreground.ok_or(VncError::InvalidImageData)?
                    };
                    let xy = input.read_u8().await?;
                    let wh = input.read_u8().await?;
                    let sx = usize::from(xy >> 4);
                    let sy = usize::from(xy & 15);
                    let sw = usize::from(wh >> 4) + 1;
                    let sh = usize::from(wh & 15) + 1;
                    if sx + sw > tile_width || sy + sh > tile_height {
                        return Err(VncError::InvalidImageData);
                    }
                    let subrect = start + sy * stride + sx * bpp;
                    fill(&mut pixels[subrect..], stride, sw, sh, &color[..bpp]);
                }
            }
        }
        output(image.event(*rect)).await
    }
}

async fn read_pixel(input: &mut (impl AsyncRead + Unpin), bpp: usize) -> Result<[u8; 4], VncError> {
    let mut color = [0; 4];
    input.read_exact(&mut color[..bpp]).await?;
    Ok(color)
}

fn fill(pixels: &mut [u8], stride: usize, width: usize, height: usize, color: &[u8]) {
    let row_bytes = width * color.len();
    for y in 0..height {
        super::fill_row(&mut pixels[y * stride..y * stride + row_bytes], color);
    }
}
