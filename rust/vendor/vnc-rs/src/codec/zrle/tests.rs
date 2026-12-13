use super::*;
use std::sync::Mutex;

fn compress(compressor: &mut flate2::Compress, data: &[u8]) -> Vec<u8> {
    let consumed = compressor.total_in();
    let mut output = Vec::with_capacity(data.len() + data.len() / 100 + 128);
    compressor
        .compress_vec(data, &mut output, flate2::FlushCompress::Sync)
        .unwrap();
    assert_eq!(compressor.total_in() - consumed, data.len() as u64);
    let mut packet = (output.len() as u32).to_be_bytes().to_vec();
    packet.extend(output);
    packet
}

#[tokio::test]
async fn malformed_palette_index_and_runs_return_errors() {
    // 1x1 tiles: packed index 3 into a three-color palette; overlong plain/indexed
    // runs; index 2 into a two-color palette; illegal subencoding; truncated pixel.
    for data in [
        vec![3, 1, 2, 3, 4, 5, 6, 7, 8, 9, 0xc0],
        vec![128, 1, 2, 3, 1],
        vec![128, 1, 2, 3],
        vec![130, 1, 2, 3, 4, 5, 6, 128, 1],
        vec![130, 1, 2, 3, 4, 5, 6, 2],
        vec![129, 1, 2, 3],
        vec![0, 1],
    ] {
        let mut compressor = flate2::Compress::new(flate2::Compression::fast(), true);
        let packet = compress(&mut compressor, &data);
        let mut input = packet.as_slice();
        let result = Decoder::new()
            .decode(
                &PixelFormat::rgba(),
                &Rect {
                    x: 0,
                    y: 0,
                    width: 1,
                    height: 1,
                },
                &mut input,
                &|_| async { Ok(()) },
            )
            .await;
        assert!(result.is_err(), "malformed input accepted: {data:?}");
    }
}

#[tokio::test]
async fn valid_modes_and_persistent_compression_preserve_pixels() {
    let mut compressor = flate2::Compress::new(flate2::Compression::fast(), true);
    let mut decoder = Decoder::new();
    // Raw, solid, packed-palette, plain RLE and palette RLE for a two-pixel tile.
    for (data, expected) in [
        (vec![0, 1, 2, 3, 4, 5, 6], vec![1, 2, 3, 255, 4, 5, 6, 255]),
        (vec![1, 1, 2, 3], vec![1, 2, 3, 255, 1, 2, 3, 255]),
        (
            vec![2, 1, 2, 3, 4, 5, 6, 0x40],
            vec![1, 2, 3, 255, 4, 5, 6, 255],
        ),
        (vec![128, 1, 2, 3, 1], vec![1, 2, 3, 255, 1, 2, 3, 255]),
        (
            vec![130, 1, 2, 3, 4, 5, 6, 128, 1],
            vec![1, 2, 3, 255, 1, 2, 3, 255],
        ),
    ] {
        let packet = compress(&mut compressor, &data);
        let mut input = packet.as_slice();
        let output = Mutex::new(Vec::new());
        decoder
            .decode(
                &PixelFormat::rgba(),
                &Rect {
                    x: 0,
                    y: 0,
                    width: 2,
                    height: 1,
                },
                &mut input,
                &|event| {
                    output.lock().unwrap().push(event);
                    async { Ok(()) }
                },
            )
            .await
            .unwrap();
        let VncEvent::RawImage(_, pixels) = output.into_inner().unwrap().remove(0) else {
            panic!("expected pixels");
        };
        assert_eq!(pixels, expected);
    }
}

#[tokio::test]
async fn runs_cross_rows_and_stop_at_the_next_tile_in_all_pixel_formats() {
    let mut indexed = PixelFormat::default();
    indexed.bits_per_pixel = 8;
    indexed.depth = 8;
    indexed.true_color_flag = 0;
    let mut big = PixelFormat::rgba();
    big.big_endian_flag = 1;
    let rect = Rect {
        x: 0,
        y: 0,
        width: 67,
        height: 5,
    };
    for format in [indexed, PixelFormat::rgb565(), PixelFormat::rgba(), big] {
        let bpp = usize::from(format.bits_per_pixel / 8);
        let wire = bpp.min(3);
        let colors = [[1, 2, 3], [11, 12, 13], [21, 22, 23]];
        let mut data = vec![130];
        for color in &colors[..2] {
            data.extend_from_slice(&color[..wire]);
        }
        // First tile: 267 of index 1, a literal 0 and 52 more of index 1.
        data.extend_from_slice(&[129, 255, 11, 0, 129, 51]);
        data.push(128);
        data.extend_from_slice(&colors[2][..wire]);
        data.push(14); // One true-color run across all five short rows.
        let packet = compress(
            &mut flate2::Compress::new(flate2::Compression::fast(), true),
            &data,
        );
        Decoder::new()
            .decode(&format, &rect, &mut packet.as_slice(), &|event| {
                let VncEvent::RawImage(_, pixels) = event else {
                    panic!("missing pixels")
                };
                let mut expected = Vec::new();
                for y in 0..5 {
                    for x in 0..67 {
                        let index = if x >= 64 {
                            2
                        } else {
                            usize::from(y * 64 + x != 267)
                        };
                        if bpp == 4 && format.big_endian_flag != 0 {
                            expected.push(255);
                        }
                        expected.extend_from_slice(&colors[index][..wire]);
                        if bpp == 4 && format.big_endian_flag == 0 {
                            expected.push(255);
                        }
                    }
                }
                assert_eq!(pixels, expected);
                async { Ok(()) }
            })
            .await
            .unwrap();
    }
}

#[tokio::test]
async fn compact_run_crosses_refill_and_long_run_cannot_overflow_a_tile() {
    let rect = Rect {
        x: 0,
        y: 0,
        width: 192,
        height: 64,
    };
    let mut raw = Vec::new();
    // The last four-byte word of tile two straddles the 32 KiB read buffer.
    for n in [1, 2] {
        raw.push(128);
        raw.extend_from_slice(&[n, 4, 5, 0].repeat(4096));
    }
    raw.extend_from_slice(&[128, 3, 4, 5]);
    raw.extend_from_slice(&[255; 16]);
    // 1 + 16 * 255 + 15 fills exactly one 64x64 tile.
    for last in [15, 16] {
        raw.push(last);
        let packet = compress(
            &mut flate2::Compress::new(flate2::Compression::fast(), true),
            &raw,
        );
        let result = Decoder::new()
            .decode(
                &PixelFormat::rgba(),
                &rect,
                &mut packet.as_slice(),
                &|event| {
                    assert_eq!(last, 15);
                    let VncEvent::RawImage(_, pixels) = event else {
                        panic!("missing pixels")
                    };
                    for (i, px) in pixels.as_chunks::<4>().0.iter().enumerate() {
                        assert_eq!(*px, [(i % 192 / 64 + 1) as u8, 4, 5, 255]);
                    }
                    async { Ok(()) }
                },
            )
            .await;
        if last == 15 {
            result.unwrap();
        } else {
            assert!(matches!(result, Err(VncError::InvalidImageData)));
        }
        raw.pop();
    }
}

#[tokio::test]
async fn indexed_tiles_preserve_row_padding_and_screen_stride_in_all_pixel_widths() {
    let mut indexed = PixelFormat::default();
    indexed.bits_per_pixel = 8;
    indexed.depth = 8;
    indexed.true_color_flag = 0;
    let rect = Rect {
        x: 5,
        y: 3,
        width: 75,
        height: 3,
    };
    for format in [indexed, PixelFormat::rgb565(), PixelFormat::rgba()] {
        let bpp = usize::from(format.bits_per_pixel / 8);
        let mut compressor = flate2::Compress::new(flate2::Compression::fast(), true);
        let mut decoder = Decoder::new();
        for count in 2..=16u8 {
            let bits = match count {
                2 => 1,
                3..=4 => 2,
                _ => 4,
            };
            let mut raw = Vec::new();
            let mut expected = vec![0; 75 * 3 * bpp];
            for (left, width) in [(0, 64usize), (64, 11)] {
                raw.push(count);
                let palette: Vec<_> = (0..count).map(|i| [i, i + 27, i + 64, 255]).collect();
                for color in &palette {
                    raw.extend_from_slice(&color[..bpp.min(3)]);
                }
                for y in 0..3 {
                    // Padding is all ones, including invalid indices for short palettes.
                    let mut row = vec![0xff; (width * bits).div_ceil(8)];
                    for x in 0..width {
                        let index = (left + x + y) % usize::from(count);
                        let shift = 8 - bits - (x * bits) % 8;
                        let byte = &mut row[x * bits / 8];
                        *byte &= !(((1 << bits) - 1) << shift);
                        *byte |= (index as u8) << shift;
                        let dst = (y * 75 + left + x) * bpp;
                        expected[dst..dst + bpp].copy_from_slice(&palette[index][..bpp]);
                    }
                    raw.extend(row);
                }
            }
            let packet = compress(&mut compressor, &raw);
            let result = Mutex::new(None);
            decoder
                .decode(&format, &rect, &mut packet.as_slice(), &|event| {
                    *result.lock().unwrap() = Some(event);
                    async { Ok(()) }
                })
                .await
                .unwrap();
            let Some(VncEvent::RawImage(_, pixels)) = result.into_inner().unwrap() else {
                panic!("expected indexed pixels");
            };
            assert_eq!(pixels, expected, "{count} colors at {bpp} bytes per pixel");
        }
    }
}

#[tokio::test]
async fn deferred_zrle_tiles_preserve_edges_and_inflate_state() {
    let mut compressor = flate2::Compress::new(flate2::Compression::fast(), true);
    let mut decoder = Decoder::with_pool(RectanglePool::default(), true);
    let rect = Rect {
        x: 1,
        y: 1,
        width: 65,
        height: 65,
    };
    let bg = [1, 2, 3, 255];
    for tail in [[1, 1, 2, 3], [1, 9, 8, 7], [0, 9, 8, 7], [1, 1, 2, 3]] {
        let mut tiles = [1, 1, 2, 3].repeat(3);
        tiles.extend(tail);
        let packet = compress(&mut compressor, &tiles);
        let output = Mutex::new(Vec::new());
        decoder
            .decode(
                &PixelFormat::rgba(),
                &rect,
                &mut packet.as_slice(),
                &|event| {
                    output.lock().unwrap().push(event);
                    async { Ok(()) }
                },
            )
            .await
            .unwrap();
        let events = output.into_inner().unwrap();
        if tail[1] == 1 {
            assert!(matches!(events.as_slice(), [VncEvent::Fill(_, c)] if *c == bg));
        } else {
            let mut expected = bg.repeat(65 * 65 - 1);
            expected.extend([9, 8, 7, 255]);
            assert!(matches!(events.as_slice(), [VncEvent::RawImage(_, p)] if *p == expected));
        }
    }
    let packet = compress(&mut compressor, &[1, 1, 2, 3].repeat(5));
    let result = decoder
        .decode(
            &PixelFormat::rgba(),
            &rect,
            &mut packet.as_slice(),
            &|_| async { panic!("trailing data must be rejected before a fill is emitted") },
        )
        .await;
    assert!(result.is_err());
}

#[tokio::test]
async fn multi_tile_zrle_rect_coalesces_into_single_raw_image_with_exact_layout() {
    let mut compressor = flate2::Compress::new(flate2::Compression::fast(), true);
    let mut decoder = Decoder::new();
    // 100x70 spans 2x2 tiles: (64x64), (36x64), (64x6), (36x6), each solid-filled.
    let tile_colors = [[10u8, 20, 30], [40, 50, 60], [70, 80, 90], [100, 110, 120]];
    let mut raw_zrle = Vec::new();
    for color in tile_colors {
        raw_zrle.push(1); // solid fill
        raw_zrle.extend_from_slice(&color);
    }
    let packet = compress(&mut compressor, &raw_zrle);
    let mut input = packet.as_slice();
    let output = Mutex::new(Vec::new());
    decoder
        .decode(
            &PixelFormat::rgba(),
            &Rect {
                x: 8,
                y: 4,
                width: 100,
                height: 70,
            },
            &mut input,
            &|event| {
                output.lock().unwrap().push(event);
                async { Ok(()) }
            },
        )
        .await
        .unwrap();
    let events = output.into_inner().unwrap();
    assert_eq!(events.len(), 1);
    let VncEvent::RawImage(rect, pixels) = &events[0] else {
        panic!("expected coalesced RawImage");
    };
    assert_eq!((rect.x, rect.y, rect.width, rect.height), (8, 4, 100, 70));
    assert_eq!(pixels.len(), 100 * 70 * 4);
    let at = |x: usize, y: usize| &pixels[(y * 100 + x) * 4..(y * 100 + x) * 4 + 4];
    assert_eq!(at(0, 0), &[10, 20, 30, 255]);
    assert_eq!(at(63, 63), &[10, 20, 30, 255]);
    assert_eq!(at(64, 0), &[40, 50, 60, 255]);
    assert_eq!(at(99, 63), &[40, 50, 60, 255]);
    assert_eq!(at(0, 64), &[70, 80, 90, 255]);
    assert_eq!(at(63, 69), &[70, 80, 90, 255]);
    assert_eq!(at(64, 64), &[100, 110, 120, 255]);
    assert_eq!(at(99, 69), &[100, 110, 120, 255]);
}

#[tokio::test]
async fn direct_rows_handle_rgb565_runs_and_big_endian_padding() {
    let mut big_endian = PixelFormat::bgra();
    big_endian.big_endian_flag = 1;
    for (format, data, wanted) in [
        (
            PixelFormat::rgb565(),
            vec![128, 0x1f, 0x00, 5], // Six pixels, crossing the 3-pixel row.
            vec![0x1f, 0x00].repeat(6),
        ),
        (
            big_endian,
            vec![
                0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18,
            ],
            vec![
                255, 1, 2, 3, 255, 4, 5, 6, 255, 7, 8, 9, 255, 10, 11, 12, 255, 13, 14, 15, 255,
                16, 17, 18,
            ],
        ),
    ] {
        let mut compressor = flate2::Compress::new(flate2::Compression::fast(), true);
        let packet = compress(&mut compressor, &data);
        Decoder::new()
            .decode(
                &format,
                &Rect {
                    x: 0,
                    y: 0,
                    width: 3,
                    height: 2,
                },
                &mut packet.as_slice(),
                &|event| {
                    let VncEvent::RawImage(_, pixels) = event else {
                        panic!("expected decoded pixels")
                    };
                    assert_eq!(pixels, wanted);
                    async { Ok(()) }
                },
            )
            .await
            .unwrap();
    }
}

// VNC_ZRLE_BENCH_FIXTURE optionally stores/reuses the exact compressed input
// across backends. Time only decode, including the rectangle buffer handoff.
#[tokio::test]
#[ignore = "synthetic 4K benchmark; run in release mode"]
async fn benchmark_4k_zrle() {
    let rect = Rect {
        x: 0,
        y: 0,
        width: 3840,
        height: 2160,
    };
    let path = std::env::var_os("VNC_ZRLE_BENCH_FIXTURE").map(std::path::PathBuf::from);
    let packet = if let Some(path) = path.as_ref().filter(|path| path.exists()) {
        std::fs::read(path).unwrap()
    } else {
        let mut data = Vec::new();
        for top in (0..usize::from(rect.height)).step_by(64) {
            for left in (0..usize::from(rect.width)).step_by(64) {
                let y_end = (top + 64).min(usize::from(rect.height));
                let x_end = (left + 64).min(usize::from(rect.width));
                if (top / 64 + left / 64) % 4 == 0 {
                    data.extend_from_slice(&[1, 40, 70, 90]); // Solid UI tiles.
                } else {
                    data.push(0);
                    for y in top..y_end {
                        for x in left..x_end {
                            data.extend_from_slice(&[
                                ((x + y) / 4) as u8,
                                ((x ^ y) / 2) as u8,
                                (y * 3 + x * 5) as u8,
                            ]);
                        }
                    }
                }
            }
        }
        let mut compressor = flate2::Compress::new(flate2::Compression::fast(), true);
        let packet = compress(&mut compressor, &data);
        if let Some(path) = path {
            std::fs::write(path, &packet).unwrap();
        }
        packet
    };
    let pool = RectanglePool::default();
    let mut samples = Vec::with_capacity(25);
    for index in 0..27 {
        // The fixture begins a fresh zlib stream on each iteration.
        let mut decoder = Decoder::with_pool(pool.clone(), false);
        let started = std::time::Instant::now();
        decoder
            .decode(
                &PixelFormat::rgba(),
                &rect,
                &mut packet.as_slice(),
                &|event| {
                    let VncEvent::RawImage(_, pixels) = event else {
                        panic!("expected decoded pixels")
                    };
                    assert_eq!(
                        pixels.len(),
                        usize::from(rect.width) * usize::from(rect.height) * 4
                    );
                    std::hint::black_box(&pixels);
                    pool.recycle(pixels);
                    async { Ok(()) }
                },
            )
            .await
            .unwrap();
        if index >= 2 {
            samples.push(started.elapsed().as_secs_f64() * 1000.0);
        }
    }
    samples.sort_by(f64::total_cmp);
    eprintln!(
        "4K ZRLE bytes={} decode_p50_ms={:.2} decode_p95_ms={:.2}",
        packet.len(),
        samples[12],
        samples[23]
    );
}
