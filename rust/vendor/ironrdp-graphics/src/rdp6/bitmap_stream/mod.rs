mod decoder;
mod encoder;

pub use decoder::*;
pub use encoder::*;

#[cfg(test)]
mod tests {
    use super::*;

    fn buffer_from_bmp(bmp_image: &[u8], width: usize, height: usize) -> Vec<u8> {
        let expected_bmp = bmp::from_reader(&mut std::io::Cursor::new(bmp_image)).unwrap();

        let mut expected_buffer = vec![0; width * height * 3];
        for (idx, (x, y)) in expected_bmp.coordinates().enumerate() {
            let pixel = expected_bmp.get_pixel(x, y);

            let offset = idx * 3;
            expected_buffer[offset] = pixel.r;
            expected_buffer[offset + 1] = pixel.g;
            expected_buffer[offset + 2] = pixel.b;
        }

        expected_buffer
    }

    fn assert_decoded_image(pdu: &[u8], expected_bmp: &[u8], width: usize, height: usize) {
        let expected_buffer = buffer_from_bmp(expected_bmp, width, height);

        let mut actual = Vec::new();
        BitmapStreamDecoder::default()
            .decode_bitmap_stream_to_rgb24(pdu, &mut actual, width, height)
            .unwrap();

        assert_eq!(actual.as_slice(), expected_buffer.as_slice());

        // The session and EGFX read the same color planes in opposite row orders.
        let mut decoder = BitmapStreamDecoder::default();
        for flip in [false, true] {
            let mut rgba = vec![123];
            decoder
                .decode_bitmap_stream_to_rgba32(pdu, &mut rgba, width, height, flip)
                .unwrap();
            assert_eq!(rgba[0], 123);
            assert_eq!(rgba.len(), 1 + width * height * 4);
            for (idx, pixel) in rgba[1..].as_chunks::<4>().0.iter().enumerate() {
                let row = if flip { height - 1 - idx / width } else { idx / width };
                let start = (row * width + idx % width) * 3;
                assert_eq!(&pixel[..3], &expected_buffer[start..start + 3]);
                assert_eq!(pixel[3], 255);
            }
            if flip {
                // Unaligned start, crop the last source column, and end at
                // the last visible byte rather than a full stride.
                let row_bytes = (width - 1) * 4;
                let stride = row_bytes + 9;
                let mut target = vec![73; (height - 1) * stride + row_bytes + 1];
                decoder
                    .decode_bottom_up_rgba(pdu, (width, height), &mut target[1..], stride, width - 1)
                    .unwrap();
                assert_eq!(target[0], 73);
                for (src, dst) in rgba[1..].chunks_exact(width * 4).zip(target[1..].chunks(stride)) {
                    assert_eq!(&dst[..row_bytes], &src[..row_bytes]);
                    assert!(dst[row_bytes..].iter().all(|&b| b == 73));
                }
            }
        }
    }

    #[test]
    fn invalid_plane_or_stride_does_not_partially_paint_the_desktop() {
        let pdu = include_bytes!("../test_assets/64x24_argb_rle.bin");
        let mut decoder = BitmapStreamDecoder::default();
        let mut image = [37; 64 * 24 * 4];
        for (data, pitch, cols) in [
            (&pdu[..pdu.len() / 2], 256, 64),
            (&pdu[..], 256, 65),
            (pdu, 255, 64),
            (pdu, 257, 64),
            (pdu, usize::MAX, 64),
            (pdu, 256, 0),
        ] {
            assert!(
                decoder
                    .decode_bottom_up_rgba(data, (64, 24), &mut image, pitch, cols)
                    .is_err()
            );
            assert_eq!(image, [37; 64 * 24 * 4]);
        }
    }

    #[test]
    fn decode_32x64_rgb_raw() {
        // RGB (No alpha), no RLE
        assert_decoded_image(
            include_bytes!("../test_assets/32x64_rgb_raw.bin"),
            include_bytes!("../test_assets/32x64_rgb_raw.bmp"),
            32,
            64,
        );
    }

    #[test]
    fn decode_64x24_argb_rle() {
        // ARGB (With alpha), RLE
        assert_decoded_image(
            include_bytes!("../test_assets/64x24_argb_rle.bin"),
            include_bytes!("../test_assets/64x24_argb_rle.bmp"),
            64,
            24,
        );
    }

    #[test]
    fn decode_64x64_aycocg_rle() {
        // AYCoCg (With alpha), RLE, no chroma subsampling
        assert_decoded_image(
            include_bytes!("../test_assets/64x64_aycocg_rle.bin"),
            include_bytes!("../test_assets/64x64_aycocg_rle.bmp"),
            64,
            64,
        );
    }

    #[test]
    fn decode_64x64_ycocg_rle_ss() {
        // AYCoCg (No alpha), RLE, with chroma subsampling
        assert_decoded_image(
            include_bytes!("../test_assets/64x64_ycocg_rle_ss.bin"),
            include_bytes!("../test_assets/64x64_ycocg_rle_ss.bmp"),
            64,
            64,
        );
    }

    #[test]
    fn decode_64x35_ycocg_rle_ss() {
        // AYCoCg (No alpha), RLE, with chroma subsampling + odd resolution
        assert_decoded_image(
            include_bytes!("../test_assets/64x35_ycocg_rle_ss.bin"),
            include_bytes!("../test_assets/64x35_ycocg_rle_ss.bmp"),
            64,
            35,
        );
    }

    #[test]
    fn decode_64x64_ycocg_raw_ss() {
        // AYCoCg (No alpha), no RLE, with chroma subsampling
        assert_decoded_image(
            include_bytes!("../test_assets/64x64_ycocg_raw_ss.bin"),
            include_bytes!("../test_assets/64x64_ycocg_raw_ss.bmp"),
            64,
            64,
        );
    }

    fn assert_encoded_image(expected_pdu: &[u8], bmp: &[u8], width: usize, height: usize, rle: bool) {
        let image = buffer_from_bmp(bmp, width, height);

        let mut pdu = vec![0; width * height * 4 + 2];
        let written = BitmapStreamEncoder::new(width, height)
            .encode_bitmap::<RgbChannels>(&image, &mut pdu, rle)
            .unwrap();

        // last byte is padding when !rle
        assert_eq!(&pdu[0..written - 1], &expected_pdu[0..written - 1]);
    }

    fn encode_decode_test(bmp: &[u8], width: usize, height: usize, rle: bool) {
        let image = buffer_from_bmp(bmp, width, height);

        let mut pdu = vec![0; width * height * 4 + 2];
        let written = BitmapStreamEncoder::new(width, height)
            .encode_bitmap::<RgbChannels>(&image, &mut pdu, rle)
            .unwrap();

        let mut actual = Vec::new();
        BitmapStreamDecoder::default()
            .decode_bitmap_stream_to_rgb24(&pdu[..written], &mut actual, width, height)
            .unwrap();

        assert_eq!(&image.as_slice(), &actual.as_slice());
    }

    #[test]
    fn encode_32x64_rgb_raw() {
        // RGB (No alpha), no RLE
        assert_encoded_image(
            include_bytes!("../test_assets/32x64_rgb_raw.bin"),
            include_bytes!("../test_assets/32x64_rgb_raw.bmp"),
            32,
            64,
            false,
        );
    }

    #[test]
    fn encode_decode_32x64_rgb_raw() {
        // RGB (No alpha), no RLE
        encode_decode_test(include_bytes!("../test_assets/32x64_rgb_raw.bmp"), 32, 64, false);
    }

    #[test]
    fn encode_decode_32x64_rgb_rle() {
        // RGB (No alpha), with RLE
        encode_decode_test(include_bytes!("../test_assets/32x64_rgb_raw.bmp"), 32, 64, true);
    }

    #[test]
    fn encode_decode_64x24_rgb_raw() {
        // RGB (No alpha), no RLE
        encode_decode_test(include_bytes!("../test_assets/64x24_argb_rle.bmp"), 32, 64, false);
    }

    #[test]
    fn encode_decode_64x24_rgb_rle() {
        // RGB (No alpha), with RLE
        encode_decode_test(include_bytes!("../test_assets/64x24_argb_rle.bmp"), 32, 64, true);
    }

    #[test]
    fn encode_decode_64x64_rgb_raw() {
        // RGB (No alpha), no RLE
        encode_decode_test(include_bytes!("../test_assets/64x64_aycocg_rle.bmp"), 64, 64, false);
    }

    #[test]
    fn encode_decode_64x64_rgb_rle() {
        // RGB (No alpha), with RLE
        encode_decode_test(include_bytes!("../test_assets/64x64_aycocg_rle.bmp"), 64, 64, true);
    }
}
