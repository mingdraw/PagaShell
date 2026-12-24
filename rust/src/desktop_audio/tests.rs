use super::*;
use crate::api::desktop::DesktopDriveMapping;
use crate::rdp::ClientPreferences;
use ironrdp::core::{decode, encode_vec};
use ironrdp::dvc::DvcProcessor;
use ironrdp::svc::SvcProcessor;
use ironrdp_rdpsnd::client::{DVC_CHANNEL_NAME, LOSSY_DVC_CHANNEL_NAME};
use ironrdp_rdpsnd::pdu::{
    ClientAudioOutputPdu, ServerAudioFormatPdu, ServerAudioOutputPdu, TrainingPdu, Version,
    Wave2Pdu,
};

pub(super) fn pcm(rate: u32, channels: u16) -> AudioFormat {
    AudioFormat {
        format: WaveFormat::PCM,
        n_channels: channels,
        n_samples_per_sec: rate,
        n_avg_bytes_per_sec: rate * 2 * u32::from(channels),
        n_block_align: 2 * channels,
        bits_per_sample: 16,
        data: None,
    }
}

fn recording_sink(audio: &SessionAudio) -> mpsc::Receiver<Command> {
    let (tx, rx) = mpsc::sync_channel(QUEUE_DEPTH);
    audio.state().tx = Some(tx);
    rx
}

impl SessionAudio {
    /// Capture actual RFB payloads without opening the system output device.
    pub(crate) fn record_pcm(&self) -> impl Fn() -> Vec<Vec<u8>> {
        let rx = recording_sink(self);
        move || {
            rx.try_iter()
                .filter_map(|cmd| match cmd {
                    Command::Wave { data, .. } => Some(data),
                    _ => None,
                })
                .collect()
        }
    }
}

fn formats() -> Vec<u8> {
    encode_vec(&ServerAudioOutputPdu::AudioFormat(ServerAudioFormatPdu {
        version: Version::V8,
        formats: vec![
            pcm(48_000, 6),
            pcm(192_000, 2),
            AudioFormat {
                bits_per_sample: 24,
                ..pcm(48_000, 2)
            },
            pcm(48_000, 2),
            pcm(16_000, 1),
        ],
    }))
    .unwrap()
}

fn training() -> Vec<u8> {
    encode_vec(&ServerAudioOutputPdu::Training(TrainingPdu {
        timestamp: 42,
        data: vec![0; 128],
    }))
    .unwrap()
}

fn wave() -> Vec<u8> {
    encode_vec(&ServerAudioOutputPdu::Wave2(Wave2Pdu {
        timestamp: 120,
        format_no: 0,
        block_no: 23,
        audio_timestamp: 400,
        data: Cow::Borrowed(&[1, 2, 3, 4, 5, 6, 7, 8]),
    }))
    .unwrap()
}

#[test]
fn audio_negotiation_is_independent_of_drive_mapping_and_capture() {
    let dir = tempfile::tempdir().unwrap();
    let mapping = DesktopDriveMapping {
        name: "share".into(),
        local_path: dir.path().to_str().unwrap().into(),
    };
    for enabled in [false, true] {
        for drives in [false, true] {
            let mut connector =
                ClientConnector::new(crate::rdp::config(), "127.0.0.1:0".parse().unwrap());
            ClientPreferences {
                audio_playback: enabled,
                ..Default::default()
            }
            .apply_to(&mut connector.config);
            let mode = if enabled {
                AudioPlaybackMode::Client
            } else {
                AudioPlaybackMode::Disabled
            };
            assert_eq!(connector.config.audio_playback_mode(), mode);
            assert!(!connector.config.enable_audio_capture);
            let mappings = if drives {
                std::slice::from_ref(&mapping)
            } else {
                &[]
            };
            crate::desktop_drive::attach(&mut connector, mappings).unwrap();
            let audio = SessionAudio::default();
            audio.set_enabled(enabled);
            let dynamic = attach(&mut connector, DrdynvcClient::new(), &audio);
            assert_eq!(dynamic.has_channel_name(DVC_CHANNEL_NAME), enabled);
            assert_eq!(dynamic.has_channel_name(LOSSY_DVC_CHANNEL_NAME), enabled);
            let channel = connector.get_static_channel_processor_mut::<Rdpsnd>();
            assert_eq!(channel.is_some(), enabled || drives);
            let Some(channel) = channel else { continue };
            let response = channel.process(&formats()).unwrap();
            let bytes = response[0].encode_unframed_pdu().unwrap();
            let ClientAudioOutputPdu::AudioFormat(reply) = decode(&bytes).unwrap() else {
                panic!("missing format response")
            };
            if enabled {
                assert_eq!(reply.formats, [pcm(48_000, 2), pcm(16_000, 1)]);
                assert!(reply
                    .flags
                    .contains(AudioFormatFlags::VOLUME | AudioFormatFlags::ALIVE));
                assert!(!reply.flags.contains(AudioFormatFlags::PITCH));
            } else {
                // RDPDR still needs the static channel, with no playable formats.
                assert!(reply.formats.is_empty());
            }
            assert!(!audio.output_started());
        }
    }
}

#[test]
fn static_channel_keeps_acknowledging_while_muted_and_drops_stale_samples() {
    let audio = SessionAudio::default();
    audio.set_enabled(true);
    let mut channel = Rdpsnd::new(Box::new(audio.clone()));
    assert_eq!(channel.process(&formats()).unwrap().len(), 2);
    assert_eq!(channel.process(&training()).unwrap().len(), 1);
    assert!(!audio.output_started());
    let rx = recording_sink(&audio);
    let volume = ServerAudioOutputPdu::Volume(VolumePdu {
        volume_left: 2,
        volume_right: 3,
    });
    channel.process(&encode_vec(&volume).unwrap()).unwrap();
    let controls = Arc::clone(&audio.state().controls);
    assert_eq!(controls.volume.load(Ordering::Relaxed), 0x0003_0002);
    controls.latency_ms.store(23, Ordering::Relaxed);
    for (enabled, expected_ts) in [(true, 143), (false, 120)] {
        audio.set_enabled(enabled);
        let response = channel.process(&wave()).unwrap();
        let bytes = response[0].encode_unframed_pdu().unwrap();
        let ClientAudioOutputPdu::WaveConfirm(confirm) = decode(&bytes).unwrap() else {
            panic!("expected a wave confirmation");
        };
        assert_eq!(confirm.block_no, 23);
        assert_eq!(confirm.timestamp, expected_ts);
        if enabled {
            let Command::Wave { format, data, .. } = rx.try_recv().unwrap() else {
                panic!()
            };
            assert_eq!(format, pcm(48_000, 2));
            assert_eq!(data, [1, 2, 3, 4, 5, 6, 7, 8]);
        }
    }
    assert!(controls.stopped.load(Ordering::Acquire));
    assert!(!audio.output_started());
    assert!(rx.try_recv().is_err());
    audio.set_enabled(true);
    let fresh = recording_sink(&audio);
    assert_eq!(
        audio.state().controls.volume.load(Ordering::Relaxed),
        0x0003_0002
    );
    channel.process(&wave()).unwrap();
    assert!(matches!(fresh.try_recv(), Ok(Command::Wave { .. })));
    channel
        .process(&encode_vec(&ServerAudioOutputPdu::Close).unwrap())
        .unwrap();
    assert!(matches!(fresh.try_recv(), Ok(Command::End)));
}

#[test]
fn dynamic_channels_share_negotiated_formats_and_per_session_state() {
    let audio = SessionAudio::default();
    audio.set_enabled(true);
    let dvc = RdpsndDvcState::new(Box::new(audio.clone()));
    let mut reliable = dvc.channel();
    let mut lossy = dvc.lossy_channel();
    reliable.start(7).unwrap();
    lossy.start(8).unwrap();
    assert_eq!(reliable.process(7, &formats()).unwrap().len(), 2);
    assert_eq!(reliable.process(7, &training()).unwrap().len(), 1);
    assert!(!audio.output_started());
    let rx = recording_sink(&audio);
    assert!(lossy.process(8, &wave()).unwrap().is_empty());
    assert_eq!(reliable.process(7, &wave()).unwrap().len(), 1);
    for _ in 0..2 {
        let Command::Wave { format, .. } = rx.try_recv().unwrap() else {
            panic!()
        };
        assert_eq!(format, pcm(48_000, 2));
    }
    audio.set_enabled(false);
    lossy.process(8, &wave()).unwrap();
    assert!(!audio.output_started());
}

#[test]
fn disabled_and_invalid_input_never_opens_a_device_and_queue_is_bounded() {
    let audio = SessionAudio::default();
    audio.bell();
    audio.stereo_pcm(48_000, vec![0; 4]);
    audio.end();
    assert!(!audio.output_started());
    audio.set_enabled(true);
    for size in [0, 2, 5, BLOCK_LIMIT + 4] {
        audio.stereo_pcm(48_000, vec![0; size]);
    }
    assert!(!audio.output_started());
    let rx = recording_sink(&audio);
    audio.bell();
    let first = audio.state().last_bell;
    audio.bell();
    assert!(first.is_some());
    assert_eq!(first, audio.state().last_bell);
    #[cfg(not(target_os = "linux"))]
    assert!(matches!(rx.try_recv(), Ok(Command::Bell)));
    assert!(rx.try_recv().is_err());
    for _ in 0..QUEUE_DEPTH + 5 {
        audio.stereo_pcm(48_000, vec![0; 4]);
    }
    audio.end();
    assert_eq!(rx.try_iter().count(), QUEUE_DEPTH);
    for expected_reset in [true, false] {
        audio.stereo_pcm(48_000, vec![0; 4]);
        let Command::Wave { reset_decoder, .. } = rx.try_recv().unwrap() else {
            panic!("expected PCM after queue overflow")
        };
        assert_eq!(reset_decoder, expected_reset);
    }
    let controls = Arc::clone(&audio.state().controls);
    drop(audio);
    assert!(controls.stopped.load(Ordering::Acquire));
}

#[test]
fn latency_includes_pending_waves_and_releases_dropped_blocks() {
    let audio = SessionAudio::default();
    audio.set_enabled(true);
    let rx = recording_sink(&audio);
    let controls = Arc::clone(&audio.state().controls);
    controls.latency_ms.store(23, Ordering::Relaxed);
    for _ in 0..QUEUE_DEPTH + 3 {
        audio.stereo_pcm(48_000, vec![0; 1920]); // 10 ms
    }
    let pending_ms = QUEUE_DEPTH as u64 * 10;
    assert_eq!(
        audio.playback_latency(),
        Duration::from_millis(23 + pending_ms)
    );
    drop(rx.try_recv().unwrap());
    assert_eq!(
        audio.playback_latency(),
        Duration::from_millis(13 + pending_ms)
    );
    audio.stereo_pcm(48_000, vec![0; BLOCK_LIMIT]);
    assert_eq!(audio.playback_latency(), MAX_DELAY);
    audio.set_enabled(false);
    assert_eq!(audio.playback_latency(), Duration::ZERO);
    drop(rx);
    assert_eq!(controls.pending_ms.load(Ordering::Relaxed), 0);
}
