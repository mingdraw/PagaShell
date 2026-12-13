mod cursor;
mod hextile;
mod raw;
mod rectangle_pool;
mod tight;
mod trle;
mod zlib;
mod zlib_rect;
mod zrle;
pub(crate) use cursor::Decoder as CursorDecoder;
pub(crate) use hextile::Decoder as HextileDecoder;
pub(crate) use raw::Decoder as RawDecoder;
pub(crate) use rectangle_pool::RectanglePool;
pub(crate) use tight::Decoder as TightDecoder;
pub(crate) use trle::Decoder as TrleDecoder;
pub(crate) use zlib_rect::Decoder as ZlibDecoder;
pub(crate) use zrle::Decoder as ZrleDecoder;

// Hextile and ZRLE visit tiles from left to right, one band at a time.
// Keep a solid prefix as one pixel until a different tile requires storage.
struct TiledRectangle<'a> {
    pool: &'a RectanglePool,
    len: usize,
    data: Vec<u8>,
    color: Option<[u8; 4]>,
}

impl<'a> TiledRectangle<'a> {
    fn new(pool: &'a RectanglePool, len: usize, defer_fills: bool) -> Self {
        Self {
            pool,
            len,
            data: if defer_fills {
                Vec::new()
            } else {
                pool.take(len)
            },
            color: None,
        }
    }

    fn defer(&mut self, pixel: &[u8]) -> bool {
        if !self.data.is_empty() {
            return false;
        }
        let Ok(color) = <[u8; 4]>::try_from(pixel) else {
            return false;
        };
        *self.color.get_or_insert(color) == color
    }

    fn pixels(&mut self, band_end: usize) -> &mut [u8] {
        if self.data.is_empty() {
            self.data = self.pool.take(self.len);
            if let Some(color) = self.color.take() {
                // Later tiles overwrite the remainder of the current band.
                fill_row(&mut self.data[..band_end], &color);
            }
        }
        &mut self.data
    }

    fn event(self, rect: crate::Rect) -> crate::VncEvent {
        match self.color {
            Some(color) => crate::VncEvent::Fill(rect, color),
            None => crate::VncEvent::RawImage(rect, self.data),
        }
    }
}

#[inline]
fn fill_row(row: &mut [u8], color: &[u8]) {
    match color {
        &[a, b, c, d] => row.as_chunks_mut::<4>().0.fill([a, b, c, d]),
        &[a, b] => row.as_chunks_mut::<2>().0.fill([a, b]),
        &[a] => row.fill(a),
        _ => unreachable!("validated pixel width"),
    }
}

// Tight and ZRLE both store the first pixel in the high bits. Only decode
// the used indices in the last byte because each row is padded separately.
#[inline]
fn unpack_indices<const BPP: usize, const N: usize>(
    pixels: &mut [[u8; BPP]],
    packed: &[u8],
    colors: &[[u8; BPP]],
) -> Result<(), crate::VncError> {
    let bits = 8 / N;
    let mask = u8::MAX >> (8 - bits);
    let color = |byte: u8, i: usize| {
        let index = (byte >> ((N - 1 - i) * bits)) & mask;
        colors
            .get(usize::from(index))
            .copied()
            .ok_or(crate::VncError::InvalidImageData)
    };
    let (groups, tail) = pixels.as_chunks_mut::<N>();
    for (group, &byte) in groups.iter_mut().zip(packed) {
        for (i, pixel) in group.iter_mut().enumerate() {
            *pixel = color(byte, i)?;
        }
    }
    for (i, pixel) in tail.iter_mut().enumerate() {
        *pixel = color(packed[groups.len()], i)?;
    }
    Ok(())
}

fn initialized_vec(len: usize) -> Vec<u8> {
    vec![0; len]
}

#[cfg(test)]
mod tests;
