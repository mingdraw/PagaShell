//! Remote desktop output only. Decoding and device I/O stay in the session
//! process and never wait on a Flutter frame, a texture or the network loop.
use std::borrow::Cow;
use std::sync::atomic::{AtomicBool, AtomicU32, Ordering};
use std::sync::mpsc::{self, SyncSender, TrySendError};
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::{Duration, Instant};

use ironrdp::connector::{AudioPlaybackMode, ClientConnector};
use ironrdp::dvc::DrdynvcClient;
use ironrdp_rdpsnd::client::{Rdpsnd, RdpsndClientHandler, RdpsndDvcState};
use ironrdp_rdpsnd::codec::AudioDecoder;
use ironrdp_rdpsnd::pdu::{
    AudioFormat, AudioFormatFlags, PitchPdu, QualityMode, VolumePdu, WaveFormat,
};

mod bell;
mod output;
#[cfg(test)]
mod tests;

pub(crate) fn attach(
    connector: &mut ClientConnector,
    channels: DrdynvcClient,
    audio: &SessionAudio,
) -> DrdynvcClient {
    if connector.config.audio_playback_mode() != AudioPlaybackMode::Client {
        return channels;
    }
    // Older servers use RDPSND. Newer servers negotiate on the reliable DVC
    // and may send Wave2 on its companion. Both DVCs share one format list.
    connector.attach_static_channel(
        Rdpsnd::new(Box::new(audio.clone())).with_quality_mode(QualityMode::Dynamic),
    );
    let dvc = RdpsndDvcState::new(Box::new(audio.clone())).with_quality_mode(QualityMode::Dynamic);
    channels
        .with_dynamic_channel(dvc.channel())
        .with_dynamic_channel(dvc.lossy_channel())
}

// Keep the protocol queue bounded even if opening an output device stalls.
const BLOCK_LIMIT: usize = 64 * 1024;
const QUEUE_DEPTH: usize = 24;
const MAX_DELAY: Duration = Duration::from_millis(320);

enum Command {
    Wave {
        received: Instant,
        pending: PendingAudio,
        reset_decoder: bool,
        format: AudioFormat,
        data: Vec<u8>,
    },
    End,
    #[cfg(not(target_os = "linux"))]
    Bell,
}

// RDPSND queries latency immediately after submitting a wave. Account for
// blocks still waiting for device startup or decoding, including this wave.
struct PendingAudio {
    controls: Arc<Controls>,
    ms: u32,
}

impl PendingAudio {
    fn new(controls: &Arc<Controls>, format: &AudioFormat, bytes: usize) -> Self {
        // Each block is bounded by BLOCK_LIMIT. Some compressed formats have
        // no average byte rate, so use the rendered frame count alone for those.
        let ms = (bytes as u32 * 1000)
            .checked_div(format.n_avg_bytes_per_sec)
            .unwrap_or(0)
            .min(MAX_DELAY.as_millis() as u32);
        controls.pending_ms.fetch_add(ms, Ordering::Relaxed);
        Self {
            controls: Arc::clone(controls),
            ms,
        }
    }
}

impl Drop for PendingAudio {
    fn drop(&mut self) {
        self.controls
            .pending_ms
            .fetch_sub(self.ms, Ordering::Relaxed);
    }
}

#[derive(Debug)]
struct Controls {
    volume: AtomicU32,
    latency_ms: AtomicU32,
    pending_ms: AtomicU32,
    stopped: AtomicBool,
}

/// Shared by this session's channel handlers and its toolbar. Device work
/// never takes this lock. Muting invalidates even samples already queued.
#[derive(Debug, Default, Clone)]
pub(crate) struct SessionAudio(Arc<Mutex<Playback>>);

#[derive(Debug, Default)]
struct Playback {
    enabled: bool,
    tx: Option<SyncSender<Command>>,
    controls: Arc<Controls>,
    last_bell: Option<Instant>,
    reset_decoder: bool,
}

impl Default for Controls {
    fn default() -> Self {
        Self {
            volume: AtomicU32::new(u32::MAX),
            latency_ms: AtomicU32::new(0),
            pending_ms: AtomicU32::new(0),
            stopped: AtomicBool::new(false),
        }
    }
}

impl Drop for Playback {
    fn drop(&mut self) {
        self.controls.stopped.store(true, Ordering::Release);
    }
}

impl Playback {
    fn send(&mut self, command: Command) {
        if self.tx.is_none() {
            let (tx, rx) = mpsc::sync_channel(QUEUE_DEPTH);
            let controls = Arc::clone(&self.controls);
            if std::thread::Builder::new()
                .name("desktop-audio".into())
                .spawn(move || output::run(rx, controls))
                .is_err()
            {
                return;
            }
            self.tx = Some(tx);
        }
        if let Some(tx) = &self.tx {
            // Never block a virtual channel (and therefore input/video) on audio.
            match tx.try_send(command) {
                Ok(()) => {}
                Err(TrySendError::Disconnected(_)) => self.tx = None,
                Err(TrySendError::Full(Command::Wave { .. } | Command::End)) => {
                    // A dropped block or close breaks stateful codec continuity.
                    self.reset_decoder = true;
                }
                #[cfg(not(target_os = "linux"))]
                Err(TrySendError::Full(Command::Bell)) => {}
            }
        }
    }
}

impl SessionAudio {
    fn state(&self) -> MutexGuard<'_, Playback> {
        self.0
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
    }

    pub(crate) fn enabled(&self) -> bool {
        self.state().enabled
    }

    #[cfg(test)]
    pub(crate) fn output_started(&self) -> bool {
        self.state().tx.is_some()
    }

    pub(crate) fn set_enabled(&self, enabled: bool) {
        let mut state = self.state();
        if !enabled && state.enabled {
            let volume = state.controls.volume.load(Ordering::Relaxed);
            *state = Playback::default();
            state.controls.volume.store(volume, Ordering::Relaxed);
        }
        state.enabled = enabled;
    }

    pub(crate) fn stereo_pcm(&self, rate: u32, data: Vec<u8>) {
        let format = AudioFormat {
            format: WaveFormat::PCM,
            n_channels: 2,
            n_samples_per_sec: rate,
            n_avg_bytes_per_sec: rate * 4,
            n_block_align: 4,
            bits_per_sample: 16,
            data: None,
        };
        self.submit(&format, Cow::Owned(data));
    }

    fn submit(&self, format: &AudioFormat, data: Cow<'_, [u8]>) {
        if data.is_empty() || data.len() > BLOCK_LIMIT {
            return;
        }
        if format.format == WaveFormat::PCM {
            let frame_size =
                usize::from(format.n_channels) * usize::from(format.bits_per_sample / 8);
            if frame_size == 0 || !data.len().is_multiple_of(frame_size) {
                return;
            }
        }
        let mut state = self.state();
        if state.enabled {
            let pending = PendingAudio::new(&state.controls, format, data.len());
            let reset_decoder = std::mem::take(&mut state.reset_decoder);
            state.send(Command::Wave {
                received: Instant::now(),
                pending,
                reset_decoder,
                format: format.clone(),
                data: data.into_owned(),
            });
        }
    }

    pub(crate) fn end(&self) {
        let mut state = self.state();
        if state.tx.is_some() {
            state.send(Command::End);
        }
    }

    pub(crate) fn bell(&self) {
        let mut state = self.state();
        if !state.enabled
            || state
                .last_bell
                .is_some_and(|last| last.elapsed() < Duration::from_millis(500))
        {
            return;
        }
        state.last_bell = Some(Instant::now());
        #[cfg(target_os = "linux")]
        bell::ring(&state.controls);
        #[cfg(not(target_os = "linux"))]
        state.send(Command::Bell);
    }
}

impl RdpsndClientHandler for SessionAudio {
    fn get_flags(&self) -> AudioFormatFlags {
        AudioFormatFlags::VOLUME
    }

    fn get_formats(&self) -> &[AudioFormat] {
        // Formats are selected from the peer's actual WAVEFORMATEX entries below.
        &[]
    }

    fn choose_formats(&self, offered: &[AudioFormat]) -> Vec<AudioFormat> {
        offered
            .iter()
            .filter(|f| {
                (1..=2).contains(&f.n_channels)
                    && (8_000..=96_000).contains(&f.n_samples_per_sec)
                    && f.data.as_ref().is_none_or(|data| data.len() <= 1024)
                    && AudioDecoder::supports(f)
            })
            .cloned()
            .collect()
    }

    fn wave(&mut self, format: &AudioFormat, _ts: u32, data: Cow<'_, [u8]>) {
        self.submit(format, data);
    }

    fn playback_latency(&self) -> Duration {
        let state = self.state();
        let controls = &state.controls;
        let pending = controls.pending_ms.load(Ordering::Relaxed);
        let buffered = controls.latency_ms.load(Ordering::Relaxed);
        Duration::from_millis(u64::from(pending + buffered)).min(MAX_DELAY)
    }

    fn set_volume(&mut self, volume: VolumePdu) {
        // Scale just this channel. Never change system or other session volume.
        let packed = u32::from(volume.volume_left) | (u32::from(volume.volume_right) << 16);
        self.state()
            .controls
            .volume
            .store(packed, Ordering::Relaxed);
    }

    fn set_pitch(&mut self, _: PitchPdu) {} // PITCH is not advertised.

    fn close(&mut self) {
        self.end();
    }
}
