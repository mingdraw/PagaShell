use super::*;
use crate::{PixelFormat, Rect, VncError, VncEvent};
use std::sync::Mutex;

#[tokio::test]
async fn tight_fill_copy_and_palette_modes_preserve_pixels() {
    let rect = Rect {
        x: 0,
        y: 0,
        width: 2,
        height: 1,
    };
    for (bytes, expected) in [
        (vec![0x80, 1, 2, 3], vec![1, 2, 3, 255, 1, 2, 3, 255]),
        (vec![0, 1, 2, 3, 4, 5, 6], vec![1, 2, 3, 255, 4, 5, 6, 255]),
        (
            vec![0x40, 1, 1, 1, 2, 3, 4, 5, 6, 0x40],
            vec![1, 2, 3, 255, 4, 5, 6, 255],
        ),
        (
            vec![0x40, 1, 2, 1, 2, 3, 4, 5, 6, 7, 8, 9, 0, 2],
            vec![1, 2, 3, 255, 7, 8, 9, 255],
        ),
    ] {
        let output = Mutex::new(Vec::new());
        TightDecoder::new()
            .decode(
                &PixelFormat::rgba(),
                &rect,
                &mut bytes.as_slice(),
                &|event| {
                    output.lock().unwrap().push(event);
                    async { Ok(()) }
                },
            )
            .await
            .unwrap();
        assert!(
            matches!(&output.into_inner().unwrap()[0], VncEvent::RawImage(_, pixels) if pixels == &expected)
        );
    }
}

#[tokio::test]
async fn tight_fill_preserves_wire_order_and_falls_back_for_rgb565() {
    let mut decoder = TightDecoder::with_pool(RectanglePool::default(), true);
    let rect = Rect {
        x: 3,
        y: 1,
        width: 2,
        height: 1,
    };
    let jpeg = decoder
        .decode(
            &PixelFormat::bgra(),
            &rect,
            &mut &[0x8f, 3, 2, 1][..],
            &|event| {
                assert!(
                    matches!(event, VncEvent::Fill(r, [1, 2, 3, 255]) if r.x == 3 && r.width == 2)
                );
                async { Ok(()) }
            },
        )
        .await
        .unwrap();
    assert!(!jpeg);
    decoder
        .decode(
            &PixelFormat::rgb565(),
            &rect,
            &mut &[0x80, 31, 0][..],
            &|event| {
                assert!(matches!(event, VncEvent::RawImage(_, p) if p == [31, 0, 31, 0]));
                async { Ok(()) }
            },
        )
        .await
        .unwrap();
}

#[tokio::test]
async fn hextile_defers_only_uniform_tiles_and_keeps_foreground_state() {
    let mut decoder = HextileDecoder::new(RectanglePool::default(), true);
    let rect = Rect {
        x: 0,
        y: 0,
        width: 17,
        height: 17,
    };
    let bg = [1, 2, 3, 0];
    let fg = [9, 8, 7, 0];
    // A foreground declared on the first tile can be used on the last one.
    for tail in [
        &[0][..],
        &[8, 1, 0, 0],
        &[1, 9, 8, 7, 0],
        &[2, 9, 8, 7, 0],
        &[8, 1, 0],
    ] {
        let wire = [&[6][..], &bg, &fg, &[0, 0], tail].concat();
        let seen = Mutex::new(Vec::new());
        let result = decoder
            .decode(
                &PixelFormat::bgra(),
                &rect,
                &mut wire.as_slice(),
                &|event| {
                    seen.lock().unwrap().push(event);
                    async { Ok(()) }
                },
            )
            .await;
        let events = seen.into_inner().unwrap();
        if tail.len() == 3 {
            assert!(result.is_err() && events.is_empty());
            continue;
        }
        result.unwrap();
        if tail == [0] {
            assert!(matches!(events.as_slice(), [VncEvent::Fill(_, c)] if *c == bg));
        } else {
            let mut expected = bg.repeat(17 * 17 - 1);
            expected.extend(fg);
            assert!(matches!(events.as_slice(), [VncEvent::RawImage(_, p)] if *p == expected));
        }
    }
}

#[tokio::test]
async fn tight_binary_palette_restarts_each_odd_width_row_in_both_pixel_sizes() {
    let rect = Rect {
        x: 0,
        y: 0,
        width: 9,
        height: 2,
    };
    for (format, wire, palette) in [
        (
            PixelFormat::bgra(),
            vec![1, 2, 3, 4, 5, 6],
            vec![3, 2, 1, 255, 6, 5, 4, 255],
        ),
        (PixelFormat::rgb565(), vec![1, 2, 3, 4], vec![1, 2, 3, 4]),
    ] {
        let mut data = vec![0x40, 1, 1];
        data.extend(wire);
        data.extend([0x55, 0x7f, 0xaa, 0x80]);
        let bpp = usize::from(format.bits_per_pixel / 8);
        let expected = palette.repeat(9);
        TightDecoder::new()
            .decode(&format, &rect, &mut data.as_slice(), &|event| {
                let VncEvent::RawImage(_, pixels) = event else {
                    panic!("expected pixels")
                };
                assert_eq!(pixels.len(), 18 * bpp);
                assert_eq!(pixels, expected);
                async { Ok(()) }
            })
            .await
            .unwrap();
    }
}

#[tokio::test]
async fn tight_256_color_palette_accepts_the_last_entry_in_rgb565() {
    let rect = Rect {
        x: 0,
        y: 0,
        width: 3,
        height: 1,
    };
    let mut data = vec![0x40, 1, 255];
    for index in 0..=255u8 {
        data.extend([index, !index]);
    }
    data.extend([255, 0, 120]);
    TightDecoder::new()
        .decode(
            &PixelFormat::rgb565(),
            &rect,
            &mut data.as_slice(),
            &|event| {
                assert!(matches!(event, VncEvent::RawImage(_, pixels)
                if pixels == [255, 0, 0, 255, 120, 135]));
                async { Ok(()) }
            },
        )
        .await
        .unwrap();
}

#[tokio::test]
async fn tight_jpeg_checks_dimensions_and_decodes_into_the_wire_layout() {
    let jpeg = include_bytes!("tests/tight-8x8.jpg");
    let mut bytes = vec![
        0x90,
        (jpeg.len() as u8 & 127) | 128,
        (jpeg.len() >> 7) as u8,
    ];
    bytes.extend_from_slice(jpeg);
    let rect = Rect {
        x: 0,
        y: 0,
        width: 8,
        height: 8,
    };
    let mut big = PixelFormat::bgra();
    big.big_endian_flag = 1;
    for (format, expected) in [
        (PixelFormat::bgra(), vec![16, 32, 240, 255]),
        (big, vec![255, 240, 32, 16]),
        (PixelFormat::rgb565(), vec![0x02, 0xe9]),
    ] {
        let output = Mutex::new(Vec::new());
        let jpeg_decoded = TightDecoder::new()
            .decode(&format, &rect, &mut bytes.as_slice(), &|event| {
                output.lock().unwrap().push(event);
                async { Ok(()) }
            })
            .await
            .unwrap();
        assert!(jpeg_decoded);
        let events = output.into_inner().unwrap();
        let [VncEvent::RawImage(_, pixels)] = events.as_slice() else {
            panic!("one decoded rectangle expected");
        };
        assert_eq!(pixels.len(), 64 * expected.len());
        for p in pixels.chunks_exact(expected.len()) {
            if expected.len() == 2 {
                assert_eq!(p, expected.as_slice());
            } else {
                assert!(p.iter().zip(&expected).all(|(a, b)| a.abs_diff(*b) <= 2));
            }
        }
    }
    let mismatch = Rect { height: 7, ..rect };
    let result = TightDecoder::new()
        .decode(&big, &mismatch, &mut bytes.as_slice(), &|_| async {
            panic!("must reject bad dimensions")
        })
        .await;
    assert!(matches!(result, Err(VncError::InvalidImageData)));
}

#[tokio::test]
async fn tight_basic_stream_survives_multiple_rectangles_and_resets_on_request() {
    use flate2::{Compress, Compression, FlushCompress};
    let rect = Rect {
        x: 0,
        y: 0,
        width: 64,
        height: 1,
    };
    let mut compressor = Compress::new(Compression::default(), true);
    let mut decoder = TightDecoder::new();
    for (reset, rgb) in [
        (false, [12, 33, 90]),
        (false, [12, 33, 90]),
        (true, [21, 67, 189]),
    ] {
        if reset {
            compressor = Compress::new(Compression::default(), true);
        }
        let mut compressed = Vec::with_capacity(512);
        compressor
            .compress_vec(&rgb.repeat(64), &mut compressed, FlushCompress::Sync)
            .unwrap();
        assert!(compressed.len() < 128);
        let mut wire = vec![0x20 | if reset { 4 } else { 0 }, compressed.len() as u8];
        wire.extend(compressed);
        let output = Mutex::new(Vec::new());
        decoder
            .decode(
                &PixelFormat::rgba(),
                &rect,
                &mut wire.as_slice(),
                &|event| {
                    output.lock().unwrap().push(event);
                    async { Ok(()) }
                },
            )
            .await
            .unwrap();
        let expected = [rgb[0], rgb[1], rgb[2], 255].repeat(64);
        assert!(
            matches!(&output.into_inner().unwrap()[0], VncEvent::RawImage(_, pixels)
            if pixels == &expected)
        );
    }
}

#[tokio::test]
async fn tight_rgb_crosses_inflate_boundaries_and_keeps_channel_order() {
    use flate2::{Compress, Compression, FlushCompress};
    let rect = Rect {
        x: 0,
        y: 0,
        width: 511,
        height: 45,
    };
    let count = usize::from(rect.width) * usize::from(rect.height);
    let rgb: Vec<u8> = (0..count * 3).map(|i| (i * 73) as u8).collect();
    let mut compressed = Vec::with_capacity(rgb.len() + 512);
    Compress::new(Compression::fast(), true)
        .compress_vec(&rgb, &mut compressed, FlushCompress::Sync)
        .unwrap();
    let len = compressed.len();
    assert!((128..16384).contains(&len));
    let mut data = vec![1, 128 | (len as u8 & 127), (len >> 7) as u8];
    data.extend(compressed);
    for (shifts, big, order) in [
        ([16, 8, 0], 0, [2, 1, 0, 3]),
        ([0, 8, 16], 0, [0, 1, 2, 3]),
        ([8, 16, 24], 1, [2, 1, 0, 3]),
        ([24, 16, 8], 1, [0, 1, 2, 3]),
        ([16, 8, 0], 1, [3, 0, 1, 2]),
    ] {
        let mut format = PixelFormat::bgra();
        [format.red_shift, format.green_shift, format.blue_shift] = shifts;
        format.big_endian_flag = big;
        TightDecoder::new()
            .decode(&format, &rect, &mut data.as_slice(), &|event| {
                let VncEvent::RawImage(_, pixels) = event else {
                    panic!("expected pixels")
                };
                assert_eq!(pixels.len(), count * 4);
                for (&[r, g, b], &dst) in
                    rgb.as_chunks::<3>().0.iter().zip(pixels.as_chunks::<4>().0)
                {
                    assert_eq!(dst, order.map(|i| [r, g, b, 255][i]));
                }
                async { Ok(()) }
            })
            .await
            .unwrap();
    }
    for height in [44, 46] {
        let wrong = Rect { height, ..rect };
        let result = TightDecoder::new()
            .decode(
                &PixelFormat::rgba(),
                &wrong,
                &mut data.as_slice(),
                &|_| async { panic!("size mismatch must not publish a frame") },
            )
            .await;
        assert!(result.is_err());
    }
}

#[tokio::test]
async fn tight_gradient_preserves_big_endian_pixels_and_rejects_a_truncated_stream() {
    let mut format = PixelFormat::bgra();
    format.big_endian_flag = 1;
    let rect = Rect {
        x: 0,
        y: 0,
        width: 2,
        height: 1,
    };
    let output = Mutex::new(Vec::new());
    let mut decoder = TightDecoder::new();
    decoder
        .decode(
            &format,
            &rect,
            &mut &[0x40, 2, 1, 2, 3, 2, 4, 6][..],
            &|event| {
                output.lock().unwrap().push(event);
                async { Ok(()) }
            },
        )
        .await
        .unwrap();
    assert!(
        matches!(&output.into_inner().unwrap()[0], VncEvent::RawImage(_, pixels)
        if pixels == &[255, 1, 2, 3, 255, 3, 6, 9])
    );
    let result = decoder
        .decode(
            &format,
            &Rect { width: 4, ..rect },
            &mut &[0, 10, 0x78][..],
            &|_| async { panic!("truncated rectangle must not be emitted") },
        )
        .await;
    assert!(result.is_err());
}

#[tokio::test]
async fn hextile_reuses_colors_across_tiles_and_validates_edge_subrectangles() {
    let rect = Rect {
        x: 0,
        y: 0,
        width: 33,
        height: 1,
    };
    let format = PixelFormat::rgb565();
    let mut decoder = HextileDecoder::new(RectanglePool::default(), false);
    let output = Mutex::new(Vec::new());
    let tile_bytes = [
        14, 0, 0, 0, 0xf8, 1, 0xf0, 0, // Black and one red pixel at (15, 0).
        24, 1, 0xe0, 7, 0x10, 0, // Reuse black and paint a green pixel at (17, 0).
        1, 0x1f, 0, // Raw blue on the right edge.
    ];
    decoder
        .decode(&format, &rect, &mut tile_bytes.as_slice(), &|event| {
            output.lock().unwrap().push(event);
            async { Ok(()) }
        })
        .await
        .unwrap();
    let mut expected = vec![0; 66];
    expected[30..32].copy_from_slice(&[0, 0xf8]);
    expected[34..36].copy_from_slice(&[0xe0, 7]);
    expected[64..66].copy_from_slice(&[0x1f, 0]);
    assert!(
        matches!(&output.into_inner().unwrap()[0], VncEvent::RawImage(_, pixels)
        if pixels == &expected)
    );
    let result = decoder
        .decode(
            &format,
            &Rect { width: 1, ..rect },
            &mut &[14, 0, 0, 0, 0xf8, 1, 0x10, 0][..],
            &|_| async { panic!("subrectangle crosses the tile edge") },
        )
        .await;
    assert!(matches!(result, Err(VncError::InvalidImageData)));
}

#[tokio::test]
async fn zlib_rectangles_share_a_stream_and_reject_excess_pixels() {
    use flate2::{Compress, Compression, FlushCompress};
    let mut compressor = Compress::new(Compression::fast(), true);
    let mut encode = |pixels: &[u8]| {
        let mut block = Vec::with_capacity(64);
        compressor
            .compress_vec(pixels, &mut block, FlushCompress::Sync)
            .unwrap();
        let mut wire = (block.len() as u32).to_be_bytes().to_vec();
        wire.extend(block);
        wire
    };
    let rect = Rect {
        x: 0,
        y: 0,
        width: 1,
        height: 1,
    };
    let format = PixelFormat::rgba();
    let mut decoder = ZlibDecoder::new(RectanglePool::default());
    for expected in [[9, 8, 7, 0], [10, 11, 12, 0]] {
        let bytes = encode(&expected);
        let output = Mutex::new(Vec::new());
        decoder
            .decode(&format, &rect, &mut bytes.as_slice(), &|event| {
                output.lock().unwrap().push(event);
                async { Ok(()) }
            })
            .await
            .unwrap();
        assert!(
            matches!(&output.into_inner().unwrap()[0], VncEvent::RawImage(_, pixels)
            if pixels == &expected)
        );
    }
    let invalid = encode(&[0; 8]);
    let result = decoder
        .decode(&format, &rect, &mut invalid.as_slice(), &|_| async {
            panic!("excess pixels must not be emitted")
        })
        .await;
    assert!(matches!(result, Err(VncError::InvalidImageData)));
}

#[tokio::test]
async fn tight_rejects_invalid_palette_indexes_and_unsupported_formats() {
    let rect = Rect {
        x: 0,
        y: 0,
        width: 2,
        height: 1,
    };
    for bytes in [
        vec![0x40, 1, 0], // a single color must use Fill
        vec![0x40, 1, 2, 1, 2, 3, 4, 5, 6, 7, 8, 9, 3, 0],
    ] {
        let result = TightDecoder::new()
            .decode(
                &PixelFormat::rgba(),
                &rect,
                &mut bytes.as_slice(),
                &|_| async { Ok(()) },
            )
            .await;
        assert!(matches!(result, Err(VncError::InvalidImageData)));
    }
    let mut format = PixelFormat::rgba();
    format.true_color_flag = 0;
    format.red_shift = 255; // ignored for indexed color, must never be shifted
    let result = TightDecoder::new()
        .decode(&format, &rect, &mut &[][..], &|_| async { Ok(()) })
        .await;
    assert!(matches!(result, Err(VncError::WrongPixelFormat)));
}

#[tokio::test]
async fn cursor_preserves_alpha_mask_and_accepts_empty_shapes() {
    for (width, bytes, expected) in [
        (1, vec![1, 2, 3, 0, 0x80], vec![1, 2, 3, 255]),
        (1, vec![1, 2, 3, 255, 0], vec![1, 2, 3, 0]),
        (0, vec![], vec![]),
    ] {
        let output = Mutex::new(Vec::new());
        CursorDecoder::new()
            .decode(
                &PixelFormat::rgba(),
                &Rect {
                    x: 0,
                    y: 0,
                    width,
                    height: 1,
                },
                &mut bytes.as_slice(),
                &|event| {
                    output.lock().unwrap().push(event);
                    async { Ok(()) }
                },
            )
            .await
            .unwrap();
        assert!(
            matches!(&output.into_inner().unwrap()[0], VncEvent::SetCursor(_, pixels) if pixels == &expected)
        );
    }
}

#[tokio::test]
async fn tight_rejects_component_widths_its_filters_cannot_decode() {
    let mut format = PixelFormat::rgba();
    format.red_max = 65535;
    format.red_shift = 0;
    format.green_max = 127;
    format.green_shift = 16;
    format.blue_max = 1;
    format.blue_shift = 23;
    assert!(format.validate().is_ok());
    let result = TightDecoder::new()
        .decode(
            &format,
            &Rect {
                x: 0,
                y: 0,
                width: 1,
                height: 1,
            },
            &mut &[0x40, 2, 255, 255, 255][..],
            &|_| async { Ok(()) },
        )
        .await;
    assert!(matches!(result, Err(VncError::WrongPixelFormat)));
}
