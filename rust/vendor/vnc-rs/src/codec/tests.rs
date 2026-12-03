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
    let mut decoder = HextileDecoder::new(RectanglePool::default());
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
