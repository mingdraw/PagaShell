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
        let mut decoder = Decoder::with_pool(pool.clone());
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
