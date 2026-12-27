use super::*;

struct Destination(Vec<u8>);

impl FrameDestination for Destination {
    fn capacity(&self) -> usize {
        self.0.len()
    }

    fn publish_with(
        &mut self,
        len: usize,
        sequence: u32,
        write: &mut dyn FnMut(&mut [u8]),
    ) -> bool {
        assert_eq!(len, self.capacity());
        assert_eq!(sequence, 2);
        write(&mut self.0);
        true
    }
}

#[test]
fn short_destination_preserves_exact_damage_and_cursor_across_retries() {
    let pixels: Vec<_> = (0..512 * 256 * 4).map(|n| (n % 251) as u8).collect();
    for native in [false, true] {
        for (after, region, bytes) in [
            // A sparse region needs a gutter only on Flutter.
            (1, (7, 4, 3, 2), if native { 3 * 2 * 4 } else { 7 * 6 * 4 }),
            // Two dirty cells use the tile atlas if exact damage is unavailable.
            (1, (16, 32, 200, 32), 2 * 130 * 130 * 4),
            // Lost base forces a full frame.
            (0, (9, 9, 1, 1), 512 * 256 * 4),
        ] {
            let mut encoder = FrameEncoder::new(512, 256);
            encoder.snapshot_source(512, 256, 0);
            encoder.damage_region(region.0, region.1, region.2, region.3);
            if region.2 == 200 {
                encoder.regions = None;
            }
            encoder.cursor(DesktopCursor {
                kind: 1,
                width: 0,
                height: 0,
                hotspot_x: 0,
                hotspot_y: 0,
                rgba: vec![],
            });
            let before = serde_json::to_value(&encoder.regions).unwrap();
            for capacity in [0, bytes - 1, bytes] {
                let mut dst: Box<dyn FrameDestination> = Box::new(Destination(vec![0; capacity]));
                let result = encoder.snapshot_pixels_into(
                    512,
                    256,
                    &pixels,
                    after,
                    Some(OpaquePixels::Rgba),
                    native,
                    Some(&mut dst),
                );
                if capacity < bytes {
                    assert_eq!(result.err(), Some(bytes));
                    assert_eq!(encoder.sequence, 1);
                    assert!(encoder.cursor_dirty);
                    assert_eq!(serde_json::to_value(&encoder.regions).unwrap(), before);
                } else {
                    let (frame, published) = result.unwrap();
                    assert!(published);
                    assert_eq!(frame.cursor.unwrap().kind, 1);
                    assert!(frame.rgba.is_empty());
                    assert!(!encoder.ready(2));
                }
            }
        }
    }
}
