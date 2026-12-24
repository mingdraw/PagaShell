use super::*;
use crate::desktop_audio::tests::pcm;
use crate::desktop_audio::SessionAudio;

fn buffer(rate: u32) -> Arc<Buffer> {
    Arc::new(Buffer::new(rate, &Arc::default()))
}

#[test]
fn startup_delay_does_not_expire_the_first_sound_but_backlog_expires() {
    let received = Instant::now();
    let opened = received + Duration::from_secs(1);
    assert!(!stale(received, opened, opened + TARGET));
    let later = opened + MAX_DELAY + TARGET;
    assert!(stale(received, opened, later));
    assert!(stale(opened, opened, later));
    assert!(!stale(later - TARGET, opened, later));
}

#[test]
fn pcm_conversion_preserves_channels_and_fractional_rates_across_blocks() {
    let buffer = buffer(48_000);
    let mut decoder = Decoder::default();
    let mono = pcm(44_100, 1);
    for _ in 0..21 {
        decoder.push(&mono, &[0x34, 0x12].repeat(21), &buffer);
    }
    assert_eq!(buffer.frames.len(), 480);
    assert_eq!(buffer.controls.latency_ms.load(Ordering::Relaxed), 10);
    for _ in 0..480 {
        assert_eq!(buffer.frames.pop(), Some([0x1234; 2]));
    }
    let stereo = pcm(48_000, 2);
    decoder.push(&stereo, &[0, 128, 255, 127], &buffer);
    assert_eq!(buffer.frames.pop(), Some([i16::MIN, i16::MAX]));
    let mut g711 = pcm(8_000, 1);
    g711.format = ironrdp_rdpsnd::pdu::WaveFormat::MULAW;
    g711.bits_per_sample = 8;
    g711.n_block_align = 1;
    g711.n_avg_bytes_per_sec = 8_000;
    decoder.push(&g711, &[255; 8], &buffer);
    assert_eq!(buffer.frames.len(), 48);
    assert_eq!(buffer.frames.pop(), Some([0, 0]));
}

#[test]
fn queue_replaces_excess_frames_and_never_leaks_samples_after_stop() {
    let buffer = buffer(8_000);
    let mut decoder = Decoder::default();
    let stereo = pcm(8_000, 2);
    let capacity = buffer.frames.capacity();
    assert_eq!(capacity, 2560);
    decoder.push(&stereo, &[1, 0, 2, 0].repeat(capacity + 100), &buffer);
    decoder.push(&stereo, &[3, 0, 4, 0].repeat(300), &buffer);
    assert_eq!(buffer.frames.len(), capacity);
    assert_eq!(buffer.controls.latency_ms.load(Ordering::Relaxed), 320);
    for _ in 0..capacity - 300 {
        assert_eq!(buffer.frames.pop(), Some([1, 2]));
    }
    assert_eq!(buffer.frames.pop(), Some([3, 4]));
    let mut renderer = Renderer::new(buffer.clone());
    buffer.controls.stopped.store(true, Ordering::Release);
    let mut output = [1i16; 128];
    renderer.render(&mut output, 2);
    assert_eq!(output, [0; 128]);
    assert_eq!(buffer.frames.len(), 299);
}

#[test]
fn renderer_handles_gain_channel_layouts_underrun_and_large_callbacks() {
    for channels in [1, 2, 6] {
        let buffer = buffer(48_000);
        let mut renderer = Renderer::new(buffer.clone());
        let mut output = vec![1i16; 4096 * channels];
        renderer.render(&mut output, channels);
        assert!(output.iter().all(|&s| s == 0));
        buffer.controls.volume.store(0x0000_ffff, Ordering::Relaxed);
        Decoder::default().push(&pcm(48_000, 2), &[4, 0, 8, 0].repeat(3000), &buffer);
        renderer.render(&mut output, channels);
        for (i, frame) in output.chunks_exact(channels).enumerate() {
            let left = if channels == 1 { 2 } else { 4 };
            assert_eq!(frame[0], if i < 3000 { left } else { 0 });
            assert!(frame[1..].iter().all(|&s| s == 0));
        }
        assert_eq!(buffer.controls.latency_ms.load(Ordering::Relaxed), 0);
    }
}

#[test]
fn short_buffers_drain_without_another_network_packet() {
    let buffer = buffer(8_000);
    let mut renderer = Renderer::new(buffer.clone());
    Decoder::default().push(&pcm(8_000, 1), &[0, 64].repeat(5), &buffer);
    let mut samples = [0f32; 256];
    for _ in 0..4 {
        renderer.render(&mut samples, 2);
        assert_eq!(samples, [0.; 256]);
    }
    renderer.render(&mut samples, 2);
    assert_eq!(samples[..10], [0.5; 10]);
    assert!(samples[10..].iter().all(|&s| s == 0.));
    assert!(buffer.frames.is_empty());
}

#[test]
#[ignore = "requires a default audio output device"]
fn default_device_consumes_silent_pcm() {
    let audio = SessionAudio::default();
    let controls = Arc::clone(&audio.state().controls);
    let out = Output::open(&controls).expect("default audio output");
    let mut decoder = Decoder::default();
    decoder.push(&pcm(48_000, 2), &[0; 4800 * 4], &out.buffer);
    let deadline = Instant::now() + Duration::from_secs(3);
    while !out.buffer.frames.is_empty() && Instant::now() < deadline {
        std::thread::sleep(Duration::from_millis(10));
    }
    assert!(!out.failed.load(Ordering::Acquire));
    assert!(out.buffer.frames.is_empty());
}
