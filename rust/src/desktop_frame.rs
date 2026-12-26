use std::sync::atomic::{AtomicU32, Ordering};

use ironrdp::pdu::geometry::InclusiveRectangle;
use ironrdp::session::image::DecodedImage;
use ironrdp_egfx::gpu::GpuPresentedFrame;
use tokio::sync::oneshot;

use crate::api::desktop::{DesktopCursor, DesktopFrame, DesktopTile};

static NEXT_SESSION_ID: AtomicU32 = AtomicU32::new(1);

/// Allocate a session identifier shared across RDP and VNC so native texture
/// registries and desktop workers never collide.
pub(crate) fn reserve_desktop_session_id() -> u32 {
    NEXT_SESSION_ID.fetch_add(1, Ordering::Relaxed)
}

pub(crate) const TILE_SIZE: u16 = 128;
// Sample neighboring framebuffer pixels in a one-pixel gutter. Bilinear
// filtering must never bleed from an unrelated tile packed next to this one.
const ATLAS_CELL_SIZE: u16 = TILE_SIZE + 2;

// Desktop pixels are opaque, even when a codec uses the fourth byte as padding.
fn opaque([r, g, b, _]: [u8; 4]) -> [u8; 4] {
    [r, g, b, 255]
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum OpaquePixels {
    Rgba,
    #[cfg(any(target_os = "macos", windows))]
    Bgra,
}

impl OpaquePixels {
    fn rgba(self, pixel: [u8; 4]) -> [u8; 4] {
        match self {
            Self::Rgba => pixel,
            #[cfg(any(target_os = "macos", windows))]
            Self::Bgra => [pixel[2], pixel[1], pixel[0], pixel[3]],
        }
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum SnapshotMode {
    FlutterAtlas,
    NativePacked,
    #[cfg(any(test, target_os = "macos", target_os = "linux"))]
    NativeBorrow,
}

pub(crate) trait FrameDestination: Send {
    fn capacity(&self) -> usize;
    fn publish_with(&mut self, len: usize, sequence: u32, write: &mut dyn FnMut(&mut [u8]))
        -> bool;
}

pub(crate) struct FrameDelivery {
    pub frame: DesktopFrame,
    pub gpu: Option<Box<dyn GpuPresentedFrame>>,
    #[cfg(any(target_os = "macos", target_os = "linux"))]
    pub source: Option<crate::desktop_texture::Source>,
    pub published: bool,
    pub need_space: Option<usize>,
}

pub(crate) struct FrameRequest {
    pub after: u32,
    pub mode: SnapshotMode,
    pub destination: Option<Box<dyn FrameDestination>>,
    pub reply: oneshot::Sender<FrameDelivery>,
}

#[derive(PartialEq, Eq)]
enum DamageMode {
    Gpu,
    Tiles,
    Regions,
}

/// Keep exact dirty tiles until the consumer requests an update. A single atlas
/// upload replaces only these tiles on the GPU, without flattening the desktop.
pub(crate) struct FrameEncoder {
    sequence: u32,
    width: u16,
    height: u16,
    columns: usize,
    dirty: Vec<bool>,
    // Only scan and clear the span between the first and last damaged tiles.
    dirty_span: std::ops::Range<usize>,
    // Keep exact damage for native textures and sparse Flutter patches.
    // None forces tile/base recovery.
    regions: Option<Vec<DesktopTile>>,
    cursor: Option<DesktopCursor>,
    cursor_dirty: bool,
}

impl FrameEncoder {
    pub fn new(width: u16, height: u16) -> Self {
        let columns = usize::from(width.div_ceil(TILE_SIZE));
        let rows = usize::from(height.div_ceil(TILE_SIZE));
        Self {
            sequence: 0,
            width,
            height,
            columns,
            dirty: vec![true; columns * rows],
            dirty_span: 0..columns * rows,
            regions: None,
            cursor: None,
            cursor_dirty: false,
        }
    }

    pub fn damage(&mut self, rect: InclusiveRectangle) {
        if rect.left >= self.width
            || rect.top >= self.height
            || rect.right < rect.left
            || rect.bottom < rect.top
        {
            return;
        }
        let last_x = rect.right.min(self.width - 1);
        let last_y = rect.bottom.min(self.height - 1);
        self.record_region(
            rect.left,
            rect.top,
            last_x - rect.left + 1,
            last_y - rect.top + 1,
        );
        let left = usize::from(rect.left / TILE_SIZE);
        let right = usize::from(last_x / TILE_SIZE) + 1;
        let top = usize::from(rect.top / TILE_SIZE);
        let bottom = usize::from(last_y / TILE_SIZE);
        self.dirty_span.start = self.dirty_span.start.min(top * self.columns + left);
        self.dirty_span.end = self.dirty_span.end.max(bottom * self.columns + right);
        for y in top..=bottom {
            let row = y * self.columns;
            self.dirty[row + left..row + right].fill(true);
        }
    }

    fn record_region(&mut self, x: u16, y: u16, width: u16, height: u16) {
        let Some(regions) = &mut self.regions else {
            return;
        };
        if width == self.width && height == self.height {
            self.regions = None;
            return;
        }
        // A scroll often repaints smaller details inside the copied window.
        // Keep the exact union for containment and aligned strips in either
        // direction. Never widen diagonal damage or scan the whole history.
        if let Some(last) = regions.last_mut() {
            let (right, bottom) = (x + width, y + height);
            let (old_right, old_bottom) = (last.x + last.width, last.y + last.height);
            if x >= last.x && y >= last.y && right <= old_right && bottom <= old_bottom {
                return;
            }
            if (x <= last.x && y <= last.y && right >= old_right && bottom >= old_bottom)
                || (x == last.x && right == old_right && y <= old_bottom && bottom >= last.y)
                || (y == last.y && bottom == old_bottom && x <= old_right && right >= last.x)
            {
                last.x = x.min(last.x);
                last.y = y.min(last.y);
                last.source_x = last.x;
                last.source_y = last.y;
                last.width = right.max(old_right) - last.x;
                last.height = bottom.max(old_bottom) - last.y;
                return;
            }
        }
        if regions.len() == 1024 {
            self.regions = None;
            return;
        }
        regions.push(DesktopTile {
            x,
            y,
            width,
            height,
            source_x: x,
            source_y: y,
        });
    }

    pub fn damage_region(&mut self, x: u16, y: u16, width: u16, height: u16) {
        if width != 0 && height != 0 {
            self.damage(InclusiveRectangle {
                left: x,
                top: y,
                right: x.saturating_add(width - 1),
                bottom: y.saturating_add(height - 1),
            });
        }
    }

    pub fn cursor(&mut self, cursor: DesktopCursor) {
        self.cursor = Some(cursor);
        self.cursor_dirty = true;
    }

    pub fn ready(&self, after: u32) -> bool {
        !self.dirty_span.is_empty() || self.cursor_dirty || after != self.sequence
    }

    /// The previous framebuffer is no longer a valid base, even at the same size.
    pub fn invalidate(&mut self, width: u16, height: u16) {
        self.resize(width, height);
        self.dirty.fill(true);
        self.dirty_span = 0..self.dirty.len();
        self.regions = None;
        self.cursor_dirty = self.cursor.is_some();
    }

    #[cfg(test)]
    pub fn snapshot(&mut self, image: &DecodedImage, after: u32) -> DesktopFrame {
        self.snapshot_image(image, after, false)
    }

    #[cfg(test)]
    pub fn snapshot_native(&mut self, image: &DecodedImage, after: u32) -> DesktopFrame {
        self.snapshot_image(image, after, true)
    }

    pub fn snapshot_into(
        &mut self,
        image: &DecodedImage,
        after: u32,
        native: bool,
        destination: Option<&mut Box<dyn FrameDestination>>,
    ) -> Result<(DesktopFrame, bool), usize> {
        self.snapshot_pixels_into(
            image.width(),
            image.height(),
            image.data(),
            after,
            image.is_opaque_rgba().then_some(OpaquePixels::Rgba),
            native,
            destination,
        )
    }

    #[cfg(test)]
    fn snapshot_image(&mut self, image: &DecodedImage, after: u32, native: bool) -> DesktopFrame {
        self.snapshot_pixels(
            image.width(),
            image.height(),
            image.data(),
            after,
            image.is_opaque_rgba().then_some(OpaquePixels::Rgba),
            native,
        )
    }

    pub fn snapshot_gpu(&mut self, width: u16, height: u16, after: u32) -> DesktopFrame {
        self.take_frame(width, height, after, DamageMode::Gpu)
    }

    pub fn resize(&mut self, width: u16, height: u16) -> bool {
        // EGFX ResetGraphics can change dimensions without DeactivateAll.
        let resized = self.width != width || self.height != height;
        if resized {
            let mut next = Self::new(width, height);
            next.sequence = self.sequence;
            next.cursor = self.cursor.take();
            next.cursor_dirty = next.cursor.is_some();
            *self = next;
        }
        resized
    }

    #[cfg(test)]
    pub fn snapshot_opaque(
        &mut self,
        width: u16,
        height: u16,
        pixels: &[u8],
        after: u32,
        layout: OpaquePixels,
    ) -> DesktopFrame {
        self.snapshot_pixels(width, height, pixels, after, Some(layout), false)
    }

    #[cfg(any(windows, target_os = "macos"))]
    pub fn snapshot_native_opaque_into(
        &mut self,
        width: u16,
        height: u16,
        pixels: &[u8],
        after: u32,
        layout: OpaquePixels,
        destination: Option<&mut Box<dyn FrameDestination>>,
    ) -> Result<(DesktopFrame, OpaquePixels, bool), usize> {
        let (frame, published) = self.snapshot_pixels_into(
            width,
            height,
            pixels,
            after,
            Some(layout),
            true,
            destination,
        )?;
        Ok((frame, layout, published))
    }

    pub fn snapshot_opaque_into(
        &mut self,
        width: u16,
        height: u16,
        pixels: &[u8],
        after: u32,
        layout: OpaquePixels,
        destination: Option<&mut Box<dyn FrameDestination>>,
    ) -> Result<(DesktopFrame, bool), usize> {
        self.snapshot_pixels_into(
            width,
            height,
            pixels,
            after,
            Some(layout),
            false,
            destination,
        )
    }

    /// Metadata for an upload that reads directly from a full framebuffer.
    /// Cursor-only updates still carry no bitmap or tile metadata.
    #[cfg(any(test, target_os = "macos", target_os = "linux"))]
    pub fn snapshot_source(&mut self, width: u16, height: u16, after: u32) -> DesktopFrame {
        let mode = if self.region_area().is_some() {
            DamageMode::Regions
        } else {
            DamageMode::Tiles
        };
        self.take_frame(width, height, after, mode)
    }

    fn take_frame(
        &mut self,
        width: u16,
        height: u16,
        after: u32,
        mode: DamageMode,
    ) -> DesktopFrame {
        // A cancelled poll may have consumed a frame. Recover the entire base
        // and cursor in that case, including when switching texture backends.
        let need_base = self.resize(width, height) || after != self.sequence;
        // With these empty bounds the next damage can extend either end.
        let span = std::mem::replace(&mut self.dirty_span, self.dirty.len()..0);
        let has_pixels =
            mode != DamageMode::Gpu && (need_base || !span.is_empty() || self.dirty.is_empty());
        let mut tiles = Vec::new();
        if has_pixels && !need_base && mode == DamageMode::Regions {
            tiles = self.regions.take().unwrap_or_default();
        }
        self.regions.get_or_insert_default().clear();
        if has_pixels
            && !need_base
            && tiles.is_empty()
            && (span.len() < self.dirty.len() || self.dirty.contains(&false))
        {
            for index in span.clone() {
                if self.dirty[index] {
                    let (x, y, width, height) = self.tile_at(index);
                    tiles.push(DesktopTile {
                        x,
                        y,
                        width,
                        height,
                        source_x: x,
                        source_y: y,
                    });
                }
            }
        }
        if !span.is_empty() {
            self.dirty[span].fill(false);
        }
        let cursor = if need_base || self.cursor_dirty {
            self.cursor.clone()
        } else {
            None
        };
        self.cursor_dirty = false;
        self.sequence = self.sequence.wrapping_add(1).max(1);
        DesktopFrame {
            sequence: self.sequence,
            width,
            height,
            bitmap_width: if has_pixels { width } else { 0 },
            bitmap_height: if has_pixels { height } else { 0 },
            rgba: Vec::new(),
            tiles,
            cursor,
            texture_id: None,
        }
    }

    fn tile_at(&self, index: usize) -> (u16, u16, u16, u16) {
        let x = (index % self.columns) as u16 * TILE_SIZE;
        let y = (index / self.columns) as u16 * TILE_SIZE;
        (
            x,
            y,
            TILE_SIZE.min(self.width - x),
            TILE_SIZE.min(self.height - y),
        )
    }

    /// A short interactive update can span multiple tile boundaries. Count
    /// the actual pixels, never a bounding box or an invalidated base.
    pub(crate) fn small_update(&self) -> bool {
        let Some(regions) = &self.regions else {
            return false;
        };
        let mut remaining = u32::from(TILE_SIZE).pow(2);
        for tile in regions {
            let area = u32::from(tile.width) * u32::from(tile.height);
            if area > remaining {
                return false;
            }
            remaining -= area;
        }
        !regions.is_empty()
    }

    fn region_area(&self) -> Option<usize> {
        let regions = self.regions.as_deref()?;
        if regions.is_empty() {
            return None;
        }
        let area: usize = regions
            .iter()
            .map(|t| usize::from(t.width) * usize::from(t.height))
            .sum();
        // Don't turn many overlapping rectangles into more work than the
        // original tile mask. Dense damage can use the contiguous base.
        let limit = usize::from(self.width) * usize::from(self.height);
        if area >= limit
            || (area >= limit - limit / 8
                && self.dirty_span.len() == self.dirty.len()
                && !self.dirty.contains(&false))
        {
            return None;
        }
        if regions.len() > 8 {
            let affected = self.dirty[self.dirty_span.clone()]
                .iter()
                .filter(|&&bit| bit)
                .count();
            if regions.len() > affected * 2 || area > affected * usize::from(TILE_SIZE).pow(2) {
                return None;
            }
        }
        Some(area)
    }

    // The native texture copies exact pixels. Flutter also repaints the
    // neighboring pixel affected by interpolation and samples a one-pixel
    // gutter around that expanded destination.
    fn pack_regions(&mut self, native: bool) -> Option<(u16, u16)> {
        let area = self.region_area()?;
        let regions = self.regions.as_mut()?;
        let gutter = u16::from(!native);
        let mut width = regions.iter().map(|tile| tile.width).max()?;
        let desktop = usize::from(self.width) * usize::from(self.height);
        let mut limit = desktop;
        if !native {
            // Only switch to overlays for a substantial reduction. Include
            // padding and empty space in the final cost check below.
            let cells = self.dirty[self.dirty_span.clone()]
                .iter()
                .filter(|&&v| v)
                .count();
            // A single window or stripe can be drawn directly instead of as
            // hundreds of sprites. Other layouts must save at least half.
            limit = desktop.min(cells * usize::from(ATLAS_CELL_SIZE).pow(2));
            if regions.len() > 1 {
                limit /= 2;
            }
            if area >= limit {
                return None;
            }
            let mut padded = 0usize;
            width = 0;
            for tile in &mut *regions {
                let right = (tile.x + tile.width).saturating_add(1).min(self.width);
                let bottom = (tile.y + tile.height).saturating_add(1).min(self.height);
                tile.x = tile.x.saturating_sub(1);
                tile.y = tile.y.saturating_sub(1);
                tile.width = right - tile.x;
                tile.height = bottom - tile.y;
                width = width.max(tile.width.checked_add(2)?);
                padded += (usize::from(tile.width) + 2) * (usize::from(tile.height) + 2);
            }
            if padded >= limit {
                return None;
            }
            // Avoid producing a tall strip for hundreds of tiny rectangles.
            if regions.len() > 1 {
                width = width.max(padded.isqrt() as u16);
            }
        }
        let (mut x, mut y, mut height) = (0u16, 0u16, 0u16);
        for tile in regions {
            let columns = tile.width + gutter * 2;
            if columns > width - x {
                x = 0;
                y = height;
            }
            tile.source_x = x + gutter;
            tile.source_y = y.checked_add(gutter)?;
            x += columns;
            height = height.max(y.checked_add(tile.height)?.checked_add(gutter * 2)?);
        }
        let size = usize::from(width) * usize::from(height);
        if size >= limit || (!native && width.max(height) > 4096) {
            return None;
        }
        if native && size > area * 2 {
            // Allow extra padding only when the original tile atlas would
            // still be at least twice as large.
            let count = self.dirty[self.dirty_span.clone()]
                .iter()
                .filter(|&&v| v)
                .count();
            if size * 2 > count * usize::from(TILE_SIZE).pow(2) {
                return None;
            }
        }
        Some((width, height))
    }

    #[cfg(test)]
    fn snapshot_pixels(
        &mut self,
        width: u16,
        height: u16,
        pixels: &[u8],
        after: u32,
        layout: Option<OpaquePixels>,
        native: bool,
    ) -> DesktopFrame {
        self.snapshot_pixels_into(width, height, pixels, after, layout, native, None)
            .expect("owned pixel allocation never exceeds capacity")
            .0
    }

    fn atlas_columns(count: usize) -> usize {
        (1..=count.min(32))
            .filter(|&columns| {
                let rows = count.div_ceil(columns);
                rows <= columns * 4
                    && columns <= rows * 4
                    && rows <= usize::from(u16::MAX / ATLAS_CELL_SIZE)
            })
            .min_by_key(|&columns| {
                let rows = count.div_ceil(columns);
                (
                    columns * rows,
                    columns.abs_diff(rows),
                    std::cmp::Reverse(columns),
                )
            })
            .unwrap_or(1)
    }

    // Check required byte size before mutating dirty flags or sequence so a
    // NeedFrameSpace retry never loses dirty regions.
    fn estimate_dimensions(&self, width: u16, height: u16, after: u32, native: bool) -> (u16, u16) {
        let need_base = self.width != width || self.height != height || after != self.sequence;
        let has_pixels = need_base || !self.dirty_span.is_empty() || self.dirty.is_empty();
        if !has_pixels {
            return (0, 0);
        }
        if need_base {
            return (width, height);
        }
        if let Some(area) = self.region_area() {
            if let Some(source_regions) = self.regions.as_ref() {
                let mut regions: Vec<DesktopTile> = source_regions
                    .iter()
                    .map(|t| DesktopTile {
                        x: t.x,
                        y: t.y,
                        width: t.width,
                        height: t.height,
                        source_x: t.source_x,
                        source_y: t.source_y,
                    })
                    .collect();
                let gutter = u16::from(!native);
                let mut pack_w = regions.iter().map(|t| t.width).max().unwrap_or(0);
                let desktop = usize::from(self.width) * usize::from(self.height);
                let mut limit = desktop;
                let mut ok = true;
                if !native {
                    let cells = self.dirty[self.dirty_span.clone()]
                        .iter()
                        .filter(|&&v| v)
                        .count();
                    limit = desktop.min(cells * usize::from(ATLAS_CELL_SIZE).pow(2));
                    if regions.len() > 1 {
                        limit /= 2;
                    }
                    if area >= limit {
                        ok = false;
                    } else {
                        let mut padded = 0usize;
                        pack_w = 0;
                        for tile in &mut regions {
                            let right = (tile.x + tile.width).saturating_add(1).min(self.width);
                            let bottom = (tile.y + tile.height).saturating_add(1).min(self.height);
                            tile.x = tile.x.saturating_sub(1);
                            tile.y = tile.y.saturating_sub(1);
                            tile.width = right - tile.x;
                            tile.height = bottom - tile.y;
                            match tile.width.checked_add(2) {
                                Some(w) => pack_w = pack_w.max(w),
                                None => {
                                    ok = false;
                                    break;
                                }
                            }
                            padded +=
                                (usize::from(tile.width) + 2) * (usize::from(tile.height) + 2);
                        }
                        if padded >= limit {
                            ok = false;
                        } else if regions.len() > 1 {
                            pack_w = pack_w.max(padded.isqrt() as u16);
                        }
                    }
                }
                if ok {
                    let (mut x, mut y, mut pack_h) = (0u16, 0u16, 0u16);
                    for tile in &regions {
                        let columns = tile.width + gutter * 2;
                        if columns > pack_w - x {
                            x = 0;
                            y = pack_h;
                        }
                        let Some(next_h) = y
                            .checked_add(tile.height)
                            .and_then(|v| v.checked_add(gutter * 2))
                        else {
                            ok = false;
                            break;
                        };
                        x += columns;
                        pack_h = pack_h.max(next_h);
                    }
                    if ok {
                        let size = usize::from(pack_w) * usize::from(pack_h);
                        if size < limit && (native || pack_w.max(pack_h) <= 4096) {
                            let allow_native = if native && size > area * 2 {
                                let count = self.dirty[self.dirty_span.clone()]
                                    .iter()
                                    .filter(|&&v| v)
                                    .count();
                                size * 2 <= count * usize::from(TILE_SIZE).pow(2)
                            } else {
                                true
                            };
                            if allow_native {
                                return (pack_w, pack_h);
                            }
                        }
                    }
                }
            }
        }
        if self.dirty_span.len() < self.dirty.len() || self.dirty.contains(&false) {
            let count = self.dirty[self.dirty_span.clone()]
                .iter()
                .filter(|&&v| v)
                .count();
            if count > 0 {
                let columns = Self::atlas_columns(count);
                return (
                    columns as u16 * ATLAS_CELL_SIZE,
                    count.div_ceil(columns) as u16 * ATLAS_CELL_SIZE,
                );
            }
        }
        (width, height)
    }

    #[allow(clippy::too_many_arguments)]
    fn snapshot_pixels_into(
        &mut self,
        width: u16,
        height: u16,
        pixels: &[u8],
        after: u32,
        layout: Option<OpaquePixels>,
        native: bool,
        destination: Option<&mut Box<dyn FrameDestination>>,
    ) -> Result<(DesktopFrame, bool), usize> {
        if let Some(dst) = destination.as_deref() {
            let (est_w, est_h) = self.estimate_dimensions(width, height, after, native);
            let required = usize::from(est_w) * usize::from(est_h) * 4;
            if required > dst.capacity() {
                return Err(required);
            }
        }
        let raw_copy = matches!(layout, Some(OpaquePixels::Rgba)) || (native && layout.is_some());
        let packed = self.pack_regions(native);
        let mode = if packed.is_some() {
            DamageMode::Regions
        } else {
            DamageMode::Tiles
        };
        let mut frame = self.take_frame(width, height, after, mode);
        if frame.bitmap_width == 0 || frame.bitmap_height == 0 {
            return Ok((frame, false));
        }
        let convert = |pixel| layout.map_or_else(|| opaque(pixel), |layout| layout.rgba(pixel));
        let count = frame.tiles.len();
        if count == 0 {
            let required = usize::from(frame.bitmap_width) * usize::from(frame.bitmap_height) * 4;
            let write_full = |out: &mut [u8]| {
                if raw_copy {
                    out[..pixels.len()].copy_from_slice(pixels);
                } else {
                    for (to, &from) in out[..required]
                        .as_chunks_mut::<4>()
                        .0
                        .iter_mut()
                        .zip(pixels.as_chunks::<4>().0)
                    {
                        *to = convert(from);
                    }
                }
            };
            if let Some(dst) = destination {
                if dst.publish_with(required, frame.sequence, &mut |out| write_full(out)) {
                    return Ok((frame, true));
                }
            }
            frame.rgba = if raw_copy {
                pixels.to_vec()
            } else {
                pixels
                    .as_chunks::<4>()
                    .0
                    .iter()
                    .copied()
                    .map(convert)
                    .collect::<Vec<_>>()
                    .into_flattened()
            };
            return Ok((frame, false));
        }

        if let Some((w, h)) = packed.filter(|_| native) {
            frame.bitmap_width = w;
            frame.bitmap_height = h;
            let stride = usize::from(w) * 4;
            let src_stride = usize::from(width) * 4;
            let required = stride * usize::from(h);
            let write_native = |out: &mut [u8]| {
                for tile in &frame.tiles {
                    let bytes = usize::from(tile.width) * 4;
                    let mut offset = usize::from(tile.y) * src_stride + usize::from(tile.x) * 4;
                    let mut dest =
                        usize::from(tile.source_y) * stride + usize::from(tile.source_x) * 4;
                    for _ in 0..tile.height {
                        let src = &pixels[offset..offset + bytes];
                        let dst = &mut out[dest..dest + bytes];
                        if raw_copy {
                            dst.copy_from_slice(src);
                        } else {
                            for (to, &from) in dst
                                .as_chunks_mut::<4>()
                                .0
                                .iter_mut()
                                .zip(src.as_chunks::<4>().0)
                            {
                                *to = opaque(from);
                            }
                        }
                        dest += stride;
                        offset += src_stride;
                    }
                }
            };
            if let Some(dst) = destination {
                if dst.publish_with(required, frame.sequence, &mut |out| write_native(out)) {
                    return Ok((frame, true));
                }
            }
            let mut out = vec![0; required];
            write_native(&mut out);
            frame.rgba = out;
            return Ok((frame, false));
        }

        if let Some((w, h)) = packed {
            frame.bitmap_width = w;
            frame.bitmap_height = h;
        } else {
            // Choose a compact grid with bounded aspect ratio for dense damage.
            let columns = Self::atlas_columns(count);
            frame.bitmap_width = columns as u16 * ATLAS_CELL_SIZE;
            frame.bitmap_height = count.div_ceil(columns) as u16 * ATLAS_CELL_SIZE;
            for (slot, tile) in frame.tiles.iter_mut().enumerate() {
                tile.source_x = (slot % columns) as u16 * ATLAS_CELL_SIZE + 1;
                tile.source_y = (slot / columns) as u16 * ATLAS_CELL_SIZE + 1;
            }
        }
        let input_stride = usize::from(self.width) * 4;
        let output_stride = usize::from(frame.bitmap_width) * 4;
        let required = output_stride * usize::from(frame.bitmap_height);
        let write_atlas = |out: &mut [u8]| {
            for tile in &frame.tiles {
                let col = usize::from(tile.x);
                let cols = usize::from(tile.width);
                for row in 0..tile.height + 2 {
                    let image_row = (u32::from(tile.y) + u32::from(row))
                        .saturating_sub(1)
                        .min(u32::from(self.height) - 1) as u16;
                    let input = usize::from(image_row) * input_stride;
                    let output = usize::from(tile.source_y + row - 1) * output_stride
                        + usize::from(tile.source_x - 1) * 4;
                    let source = pixels[input..input + input_stride].as_chunks::<4>().0;
                    let target = out[output..output + (cols + 2) * 4].as_chunks_mut::<4>().0;
                    let left = source[col.saturating_sub(1)];
                    let right = source[(col + cols).min(source.len() - 1)];
                    let row = &source[col..col + cols];
                    if raw_copy {
                        target[0] = left;
                        target[cols + 1] = right;
                        target[1..cols + 1].copy_from_slice(row);
                    } else {
                        target[0] = convert(left);
                        target[cols + 1] = convert(right);
                        for (to, &from) in target[1..cols + 1].iter_mut().zip(row) {
                            *to = convert(from);
                        }
                    }
                }
            }
        };
        if let Some(dst) = destination {
            if dst.publish_with(required, frame.sequence, &mut |out| write_atlas(out)) {
                return Ok((frame, true));
            }
        }
        let mut out = vec![0; required];
        write_atlas(&mut out);
        frame.rgba = out;
        Ok((frame, false))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use ironrdp::graphics::image_processing::PixelFormat;

    fn damage(left: u16, top: u16, right: u16, bottom: u16) -> InclusiveRectangle {
        InclusiveRectangle {
            left,
            top,
            right,
            bottom,
        }
    }

    #[test]
    fn sparse_updates_do_not_copy_the_area_between_them_and_recover_missed_atlas() {
        let image = DecodedImage::new(PixelFormat::RgbA32, 1280, 800);
        let mut encoder = FrameEncoder::new(1280, 800);
        let first = encoder.snapshot(&image, 0);
        assert!(first.tiles.is_empty());
        assert_eq!(first.rgba.len(), 1280 * 800 * 4);
        encoder.damage(damage(10, 20, 19, 29));
        encoder.damage(damage(1200, 740, 1210, 750));
        let update = encoder.snapshot(&image, first.sequence);
        assert_eq!(update.tiles.len(), 2);
        assert!(update.rgba.len() <= 2 * 20 * 15 * 4);
        assert_eq!((update.tiles[0].x, update.tiles[0].y), (9, 19));
        assert_eq!((update.tiles[1].x, update.tiles[1].y), (1199, 739));
        assert!(!encoder.ready(update.sequence));
        let recovered = encoder.snapshot(&image, first.sequence);
        assert!(recovered.tiles.is_empty());
        assert_eq!(
            (recovered.bitmap_width, recovered.bitmap_height),
            (1280, 800)
        );
        assert_eq!(recovered.rgba.len(), first.rgba.len());
    }

    #[test]
    fn scrolling_uses_one_window_and_dense_disjoint_tiles_keep_the_compact_grid() {
        let image = DecodedImage::new(PixelFormat::RgbA32, 1280, 800);
        let mut encoder = FrameEncoder::new(1280, 800);
        let first = encoder.snapshot(&image, 0);
        encoder.damage(damage(128, 0, 1151, 511));
        let window = encoder.snapshot(&image, first.sequence);
        assert_eq!(window.tiles.len(), 1);
        assert_eq!((window.bitmap_width, window.bitmap_height), (1028, 515));
        assert_eq!(window.rgba.len(), 1028 * 515 * 4);
        encoder.damage(damage(128, 0, 639, 511));
        encoder.damage(damage(768, 0, 1279, 511));
        let frame = encoder.snapshot(&image, window.sequence);
        assert_eq!(frame.tiles.len(), 32);
        assert_eq!(frame.rgba.len(), 32 * 130 * 130 * 4);
    }

    #[test]
    fn overlapping_damage_and_tile_edges_are_not_duplicated() {
        let image = DecodedImage::new(PixelFormat::RgbA32, 260, 130);
        let mut encoder = FrameEncoder::new(260, 130);
        let first = encoder.snapshot(&image, 0);
        encoder.damage(damage(128, 127, 259, 129));
        encoder.damage(damage(128, 128, 259, 129));
        let frame = encoder.snapshot(&image, first.sequence);
        assert_eq!(frame.tiles.len(), 1);
        let edge = &frame.tiles[0];
        assert_eq!(
            (edge.x, edge.y, edge.width, edge.height),
            (127, 126, 133, 4)
        );
        for tile in frame.tiles {
            for row in 0..tile.height {
                let start = (usize::from(tile.source_y + row) * usize::from(frame.bitmap_width)
                    + usize::from(tile.source_x))
                    * 4;
                assert!(frame.rgba[start..start + usize::from(tile.width) * 4]
                    .as_chunks::<4>()
                    .0
                    .iter()
                    .all(|p| p[3] == 255));
            }
        }
    }

    #[test]
    fn egfx_resize_sends_a_contiguous_frame_even_when_the_sequence_matches() {
        let mut encoder = FrameEncoder::new(128, 128);
        let first = encoder.snapshot(&DecodedImage::new(PixelFormat::RgbA32, 128, 128), 0);
        let frame = encoder.snapshot(
            &DecodedImage::new(PixelFormat::RgbA32, 257, 129),
            first.sequence,
        );
        assert_eq!((frame.width, frame.height), (257, 129));
        assert!(frame.tiles.is_empty());
        assert_eq!((frame.bitmap_width, frame.bitmap_height), (257, 129));
        assert_eq!(frame.rgba.len(), 257 * 129 * 4);
    }

    #[test]
    fn same_size_reset_replaces_the_base_without_reusing_sequence_numbers() {
        let mut encoder = FrameEncoder::new(256, 256);
        let image = DecodedImage::new(PixelFormat::RgbA32, 256, 256);
        let first = encoder.snapshot(&image, 0);
        encoder.invalidate(256, 256);
        encoder.damage(damage(0, 0, 127, 127));
        let next = encoder.snapshot(&image, first.sequence);
        assert!(next.tiles.is_empty());
        assert_eq!(next.rgba.len(), 256 * 256 * 4);
        assert_eq!(next.sequence, first.sequence + 1);
    }

    #[test]
    fn cursor_changes_do_not_copy_the_desktop() {
        let image = DecodedImage::new(PixelFormat::RgbA32, 1280, 800);
        let mut encoder = FrameEncoder::new(1280, 800);
        let first = encoder.snapshot(&image, 0);
        encoder.cursor(DesktopCursor {
            kind: 1,
            width: 0,
            height: 0,
            hotspot_x: 0,
            hotspot_y: 0,
            rgba: vec![],
        });
        let cursor = encoder.snapshot(&image, first.sequence);
        assert!(cursor.rgba.is_empty());
        assert!(cursor.tiles.is_empty());
        assert_eq!(cursor.cursor.unwrap().kind, 1);
        assert!(!encoder.ready(cursor.sequence));
    }

    #[test]
    fn small_updates_count_changed_pixels_without_including_gaps() {
        let mut encoder = FrameEncoder::new(1024, 768);
        assert!(!encoder.small_update());
        encoder.snapshot_source(1024, 768, 0);
        assert!(!encoder.small_update());
        encoder.damage_region(0, 0, 128, 64);
        encoder.damage_region(896, 704, 128, 64);
        assert!(encoder.small_update());
        encoder.damage_region(256, 128, 1, 1);
        assert!(!encoder.small_update());
        encoder.invalidate(1024, 768);
        encoder.damage_region(0, 0, 1, 1);
        assert!(!encoder.small_update());
    }

    #[test]
    fn gpu_and_bitmap_updates_consume_only_their_own_damage() {
        let mut encoder = FrameEncoder::new(513, 259);
        let gpu = encoder.snapshot_gpu(513, 259, 0);
        assert!(!encoder.ready(gpu.sequence));
        encoder.damage_region(513, 0, 1, 1);
        encoder.damage_region(0, 0, 0, 259);
        assert!(!encoder.ready(gpu.sequence));
        encoder.damage_region(512, 258, 2, 2);
        encoder.damage_region(1, 1, 2, 2);
        assert!(encoder.ready(gpu.sequence));
        let patch = encoder.snapshot_source(513, 259, gpu.sequence);
        assert_eq!(patch.tiles.len(), 2);
        assert_eq!(
            patch
                .tiles
                .iter()
                .map(|t| (t.x, t.y, t.width, t.height))
                .collect::<Vec<_>>(),
            [(512, 258, 1, 1), (1, 1, 2, 2)]
        );
        assert!(!encoder.ready(patch.sequence));
        encoder.damage_region(129, 130, 1, 1);
        let next = encoder.snapshot_gpu(513, 259, patch.sequence);
        assert!(next.tiles.is_empty() && next.bitmap_width == 0);
        assert!(!encoder.ready(next.sequence));
        let missed = encoder.snapshot_source(513, 259, patch.sequence);
        assert!(missed.tiles.is_empty() && missed.bitmap_width == 513);
    }

    #[test]
    fn source_snapshot_keeps_tile_coordinates_and_recovers_a_missed_base() {
        let mut encoder = FrameEncoder::new(260, 130);
        let first = encoder.snapshot_source(260, 130, 0);
        assert_eq!((first.bitmap_width, first.bitmap_height), (260, 130));
        assert!(first.rgba.is_empty() && first.tiles.is_empty());
        encoder.damage_region(256, 128, 4, 2);
        let patch = encoder.snapshot_source(260, 130, first.sequence);
        let [tile] = patch.tiles.as_slice() else {
            panic!("expected one dirty tile")
        };
        assert_eq!((tile.x, tile.y, tile.width, tile.height), (256, 128, 4, 2));
        assert_eq!((tile.source_x, tile.source_y), (256, 128));
        assert!(patch.rgba.is_empty());
        let resync = encoder.snapshot_source(260, 130, first.sequence);
        assert_eq!((resync.bitmap_width, resync.bitmap_height), (260, 130));
        assert!(resync.tiles.is_empty());
    }

    #[test]
    fn native_patches_stay_exact_across_grid_edges_and_preserve_opacity() {
        let (width, height) = (641u16, 325u16);
        let pixels = (0..usize::from(width) * usize::from(height))
            .flat_map(|i| [i as u8, (i >> 8) as u8, (i >> 16) as u8, 0])
            .collect::<Vec<_>>();
        let mut encoder = FrameEncoder::new(width, height);
        let first = encoder.snapshot_source(width, height, 0);
        encoder.damage_region(126, 127, 7, 5);
        encoder.damage_region(126, 127, 7, 5);
        encoder.damage_region(126, 132, 7, 2);
        encoder.damage_region(637, 323, 20, 5);
        let patch = encoder.snapshot_pixels(width, height, &pixels, first.sequence, None, true);
        assert_eq!((patch.bitmap_width, patch.bitmap_height), (7, 9));
        assert_eq!(patch.rgba.len(), 7 * 9 * 4);
        assert_eq!(patch.tiles.len(), 2);
        for (t, bounds) in patch
            .tiles
            .iter()
            .zip([(126, 127, 7, 7, 0), (637, 323, 4, 2, 7)])
        {
            assert_eq!((t.x, t.y, t.width, t.height, t.source_y), bounds);
            assert_eq!(t.source_x, 0);
            for row in 0..t.height {
                for col in 0..t.width {
                    let at =
                        (usize::from(t.y + row) * usize::from(width) + usize::from(t.x + col)) * 4;
                    let pos = (usize::from(t.source_y + row) * 7 + usize::from(col)) * 4;
                    assert_eq!(patch.rgba[pos..pos + 3], pixels[at..at + 3]);
                    assert_eq!(patch.rgba[pos + 3], 255);
                }
            }
        }
        assert_eq!(patch.rgba[8 * 7 * 4 + 16..], [0; 12]);
        encoder.damage_region(126, 127, 7, 5);
        let atlas =
            encoder.snapshot_opaque(width, height, &pixels, patch.sequence, OpaquePixels::Rgba);
        assert_eq!((atlas.bitmap_width, atlas.bitmap_height), (11, 9));
        assert_eq!(atlas.tiles.len(), 1);
        assert_eq!((atlas.tiles[0].x, atlas.tiles[0].y), (125, 126));
        assert_eq!((atlas.tiles[0].source_x, atlas.tiles[0].source_y), (1, 1));
    }

    #[test]
    fn flutter_patches_repaint_bilinear_neighbors_and_clamp_every_gutter_pixel() {
        let (width, height) = (641, 325);
        let pixels = (0..usize::from(width) * usize::from(height))
            .flat_map(|i| [i as u8, (i >> 8) as u8, (i >> 16) as u8, 255])
            .collect::<Vec<_>>();
        let mut encoder = FrameEncoder::new(width, height);
        let mut after = encoder.snapshot_source(width, height, 0).sequence;
        for layout in [
            OpaquePixels::Rgba,
            #[cfg(any(target_os = "macos", windows))]
            OpaquePixels::Bgra,
        ] {
            let changes = [
                (0, 0, 1, 1),
                (127, 126, 5, 3),
                (300, 82, 107, 5),
                (640, 324, 1, 1),
            ];
            for (x, y, w, h) in changes {
                encoder.damage_region(x, y, w, h);
            }
            let frame = encoder.snapshot_opaque(width, height, &pixels, after, layout);
            assert_eq!(frame.tiles.len(), changes.len());
            assert!(frame.rgba.len() < 16 * 1024);
            for (tile, (x, y, w, h)) in frame.tiles.iter().zip(changes) {
                assert_eq!((tile.x, tile.y), (x.saturating_sub(1), y.saturating_sub(1)));
                assert_eq!(tile.x + tile.width, (x + w + 1).min(width));
                assert_eq!(tile.y + tile.height, (y + h + 1).min(height));
                assert!(tile.source_x > 0 && tile.source_y > 0);
                assert!(tile.source_x + tile.width < frame.bitmap_width);
                assert!(tile.source_y + tile.height < frame.bitmap_height);
                for row in 0..tile.height + 2 {
                    for col in 0..tile.width + 2 {
                        let sx = (tile.x + col).saturating_sub(1).min(width - 1);
                        let sy = (tile.y + row).saturating_sub(1).min(height - 1);
                        let src = usize::from(sy) * usize::from(width) + usize::from(sx);
                        let dst = usize::from(tile.source_y + row - 1)
                            * usize::from(frame.bitmap_width)
                            + usize::from(tile.source_x + col - 1);
                        assert_eq!(
                            frame.rgba.as_chunks::<4>().0[dst],
                            layout.rgba(pixels.as_chunks::<4>().0[src])
                        );
                    }
                }
            }
            after = frame.sequence;
        }
        encoder.damage_region(4, 10, 1, 1);
        let lost = encoder.snapshot_opaque(width, height, &pixels, 0, OpaquePixels::Rgba);
        assert!(lost.tiles.is_empty());
        assert_eq!(lost.rgba, pixels);
    }

    #[test]
    fn native_pack_shares_rows_without_copying_neighbors_or_overwriting_other_regions() {
        let mut encoder = FrameEncoder::new(512, 256);
        let pixels: Vec<u8> = (0..512 * 256u32).flat_map(u32::to_le_bytes).collect();
        let first = encoder.snapshot_source(512, 256, 0);
        for (x, y, w, h) in [
            (0, 5, 512, 2),
            (8, 11, 4, 7),
            (400, 220, 2, 5),
            (5, 33, 3, 19),
        ] {
            encoder.damage_region(x, y, w, h);
        }
        let patch = encoder.snapshot_pixels(
            512,
            256,
            &pixels,
            first.sequence,
            Some(OpaquePixels::Rgba),
            true,
        );
        assert_eq!((patch.bitmap_width, patch.bitmap_height), (512, 21));
        assert_eq!(patch.tiles.len(), 4);
        assert_eq!((patch.tiles[2].source_x, patch.tiles[2].source_y), (4, 2));
        for tile in patch.tiles {
            for row in 0..tile.height {
                let src = (usize::from(tile.y + row) * 512 + usize::from(tile.x)) * 4;
                let dst = (usize::from(tile.source_y + row) * 512 + usize::from(tile.source_x)) * 4;
                let bytes = usize::from(tile.width) * 4;
                assert_eq!(patch.rgba[dst..dst + bytes], pixels[src..src + bytes]);
            }
        }
        assert_eq!(&patch.rgba[patch.rgba.len() - 4..], &[0; 4]);
        // A near-screen update that touched every tile stays contiguous.
        encoder.damage_region(1, 1, 510, 254);
        let dense = encoder.snapshot_source(512, 256, patch.sequence);
        assert!(dense.tiles.is_empty());
        assert_eq!((dense.bitmap_width, dense.bitmap_height), (512, 256));
    }

    #[test]
    fn packed_texture_resync_invalidation_and_resize_replace_every_pixel() {
        let mut encoder = FrameEncoder::new(259, 130);
        let image = DecodedImage::new(PixelFormat::RgbA32, 259, 130);
        encoder.damage_region(43, 17, 2, 1);
        let initial = encoder.snapshot_native(&image, 0);
        assert!(initial.tiles.is_empty());
        encoder.damage_region(43, 17, 2, 1);
        let current = encoder.snapshot_native(&image, initial.sequence);
        assert_eq!(current.rgba.len(), 8);
        encoder.damage_region(45, 19, 1, 1);
        let recovered = encoder.snapshot_native(&image, initial.sequence);
        assert_eq!(recovered.rgba, initial.rgba);
        assert!(recovered.tiles.is_empty());
        encoder.invalidate(259, 130);
        encoder.damage_region(1, 1, 1, 1);
        let reset = encoder.snapshot_native(&image, recovered.sequence);
        assert_eq!(reset.rgba, initial.rgba);
        encoder.damage_region(89, 7, 12, 23);
        let resized = encoder.snapshot_native(
            &DecodedImage::new(PixelFormat::RgbA32, 40, 60),
            reset.sequence,
        );
        assert!(resized.tiles.is_empty());
        assert_eq!(resized.rgba.len(), 40 * 60 * 4);
    }

    #[test]
    fn reversed_strips_and_nested_repaints_preserve_source_coordinates() {
        let mut encoder = FrameEncoder::new(3840, 2160);
        let base = encoder.snapshot_source(3840, 2160, 0);
        encoder.damage_region(250, 200, 30, 10);
        encoder.damage_region(200, 180, 500, 350);
        encoder.damage_region(200, 150, 500, 30);
        encoder.damage_region(170, 150, 30, 380);
        for i in 0..80 {
            encoder.damage_region(220, 151 + 4 * i, 20, 3);
        }
        let frame = encoder.snapshot_source(3840, 2160, base.sequence);
        assert_eq!(frame.tiles.len(), 1);
        let tile = &frame.tiles[0];
        assert_eq!(
            (tile.x, tile.y, tile.source_x, tile.source_y),
            (170, 150, 170, 150)
        );
        assert_eq!((tile.width, tile.height), (530, 380));
        encoder.damage_region(170, 150, 100, 50);
        encoder.damage_region(120, 141, 100, 50);
        assert_eq!(
            encoder
                .snapshot_source(3840, 2160, frame.sequence)
                .tiles
                .len(),
            2
        );
    }

    #[test]
    fn excessive_and_overlapping_native_damage_stays_bounded() {
        let mut encoder = FrameEncoder::new(1024, 512);
        let initial = encoder.snapshot_source(1024, 512, 0);
        for i in 0..1025 {
            encoder.damage_region(i % 16, i % 8, 10, 2);
        }
        assert!(encoder.regions.is_none());
        encoder.damage_region(700, 302, 4, 4);
        let tiles = encoder.snapshot_source(1024, 512, initial.sequence);
        assert_eq!(tiles.tiles.len(), 2);
        assert_eq!((tiles.tiles[0].x, tiles.tiles[1].x), (0, 640));
        for i in 0..50 {
            encoder.damage_region(i, i, 55, 55);
        }
        let single = encoder.snapshot_source(1024, 512, tiles.sequence);
        assert_eq!(single.tiles.len(), 1);
        assert_eq!(single.tiles[0].width, 128);
        encoder.damage_region(11, 9, 7, 9);
        let exact = encoder.snapshot_source(1024, 512, single.sequence);
        assert_eq!((exact.tiles[0].width, exact.tiles[0].height), (7, 9));
    }
}
