use super::{Command, Controls, MAX_DELAY};
use cpal::traits::{DeviceTrait, HostTrait, StreamTrait};
use cpal::{FromSample, SampleFormat, SizedSample, Stream, StreamConfig};
use crossbeam_queue::ArrayQueue;
use ironrdp_rdpsnd::codec::AudioDecoder;
use ironrdp_rdpsnd::pdu::AudioFormat;
use ironrdp_rdpsnd::playout::{frames_in, stretch, Period, PlayoutController};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{Receiver, RecvTimeoutError};
use std::sync::Arc;
use std::time::{Duration, Instant};

const TARGET: Duration = Duration::from_millis(60);
const IDLE: Duration = Duration::from_secs(2);

#[cfg(test)]
mod tests;

fn stale(received: Instant, opened: Instant, now: Instant) -> bool {
    // A slow first device open must not swallow a whole short notification.
    // Once it is running, discard stale input to catch up with the desktop.
    now.saturating_duration_since(received.max(opened)) > MAX_DELAY
}

pub(super) fn run(rx: Receiver<Command>, controls: Arc<Controls>) {
    let mut device: Option<Output> = None;
    let mut decoder = Decoder::default();
    let mut retry_at = Instant::now();
    let mut idle = IDLE;
    loop {
        let command = if device.is_some() {
            match rx.recv_timeout(idle) {
                Ok(command) => command,
                Err(RecvTimeoutError::Disconnected) => break,
                Err(RecvTimeoutError::Timeout) => {
                    device = None;
                    decoder = Decoder::default();
                    controls.latency_ms.store(0, Ordering::Relaxed);
                    continue;
                }
            }
        } else {
            let Ok(command) = rx.recv() else { break };
            command
        };
        if controls.stopped.load(Ordering::Acquire) {
            break;
        }
        match command {
            #[cfg(not(target_os = "linux"))]
            Command::Bell => super::bell::ring(),
            Command::End => {
                // Let the device finish the tail of a short sound before closing.
                decoder = Decoder::default();
                idle = MAX_DELAY + TARGET;
            }
            Command::Wave {
                received,
                pending: _pending,
                reset_decoder,
                format,
                data,
            } => {
                idle = IDLE;
                if reset_decoder {
                    decoder.codec = None;
                }
                if device
                    .as_ref()
                    .is_some_and(|d| d.failed.load(Ordering::Acquire))
                {
                    device = None;
                    decoder = Decoder::default();
                    controls.latency_ms.store(0, Ordering::Relaxed);
                    retry_at = Instant::now() + IDLE;
                }
                if device.is_none() {
                    // A missing or disconnected speaker must not tear down the desktop.
                    if Instant::now() < retry_at {
                        continue;
                    }
                    device = Output::open(&controls);
                    if device.is_none() {
                        retry_at = Instant::now() + IDLE;
                        continue;
                    }
                }
                if let Some(out) = &device {
                    if controls.stopped.load(Ordering::Acquire) {
                        break;
                    }
                    if stale(received, out.opened, Instant::now()) {
                        decoder.codec = None;
                        continue;
                    }
                    decoder.push(&format, &data, &out.buffer);
                }
            }
        }
    }
}

// Conversion happens on the producer side. Never allocate, lock or decode
// compressed data on the device callback thread.
#[derive(Default)]
struct Decoder {
    codec: Option<(AudioFormat, AudioDecoder)>,
    decoded: Vec<i16>,
    converted: Vec<i16>,
    remainder: u64,
}

impl Decoder {
    fn push(&mut self, format: &AudioFormat, data: &[u8], buffer: &Buffer) {
        if self
            .codec
            .as_ref()
            .is_none_or(|(current, _)| current != format)
        {
            let Ok(decoder) = AudioDecoder::new(format) else {
                return;
            };
            self.codec = Some((format.clone(), decoder));
            self.remainder = 0;
        }
        let Some((_, decoder)) = &mut self.codec else {
            return;
        };
        self.decoded.clear();
        if decoder.decode(data, &mut self.decoded).is_err() {
            self.codec = None;
            return;
        }
        let channels = usize::from(format.n_channels);
        let rate = format.n_samples_per_sec;
        let count = self.decoded.len() / channels;
        if count == 0 || !self.decoded.len().is_multiple_of(channels) {
            return;
        }
        // Retain only recent complete frames, even in an oversized burst.
        let keep = count.min(frames_in(MAX_DELAY, rate));
        let samples = &self.decoded[(count - keep) * channels..];
        let samples = if rate == buffer.rate {
            samples
        } else {
            let total = keep as u64 * u64::from(buffer.rate) + self.remainder;
            let frames = (total / u64::from(rate)) as usize;
            self.remainder = total % u64::from(rate);
            self.converted.resize(frames * channels, 0);
            stretch(samples, channels, &mut self.converted);
            &self.converted
        };
        for frame in samples.chunks_exact(channels) {
            buffer.frames.force_push([frame[0], frame[channels - 1]]);
        }
        buffer.report_latency();
    }
}

struct Buffer {
    rate: u32,
    frames: ArrayQueue<[i16; 2]>,
    controls: Arc<Controls>,
}

impl Buffer {
    fn new(rate: u32, controls: &Arc<Controls>) -> Self {
        Self {
            rate,
            frames: ArrayQueue::new(frames_in(MAX_DELAY, rate)),
            controls: Arc::clone(controls),
        }
    }

    fn report_latency(&self) {
        let ms = self.frames.len() * 1000 / self.rate as usize;
        self.controls.latency_ms.store(ms as u32, Ordering::Relaxed);
    }
}

struct Output {
    _stream: Stream,
    opened: Instant,
    buffer: Arc<Buffer>,
    failed: Arc<AtomicBool>,
}

impl Output {
    fn open(controls: &Arc<Controls>) -> Option<Self> {
        let device = cpal::default_host().default_output_device()?;
        let supported = device.default_output_config().ok()?;
        let config = supported.config();
        if !(8_000..=384_000).contains(&config.sample_rate) || config.channels == 0 {
            return None;
        }
        let buffer = Arc::new(Buffer::new(config.sample_rate, controls));
        let failed = Arc::new(AtomicBool::new(false));
        let renderer = Renderer::new(Arc::clone(&buffer));
        let stream = match supported.sample_format() {
            SampleFormat::F32 => renderer.build::<f32>(&device, config, &failed),
            SampleFormat::F64 => renderer.build::<f64>(&device, config, &failed),
            SampleFormat::I16 => renderer.build::<i16>(&device, config, &failed),
            SampleFormat::I24 => renderer.build::<cpal::I24>(&device, config, &failed),
            SampleFormat::I32 => renderer.build::<i32>(&device, config, &failed),
            SampleFormat::U16 => renderer.build::<u16>(&device, config, &failed),
            SampleFormat::U8 => renderer.build::<u8>(&device, config, &failed),
            _ => return None,
        }
        .ok()?;
        stream.play().ok()?;
        Some(Self {
            _stream: stream,
            opened: Instant::now(),
            buffer,
            failed,
        })
    }
}

const CHUNK: usize = 2048;
struct Renderer {
    buffer: Arc<Buffer>,
    playout: PlayoutController,
    input: Vec<i16>,
    output: Vec<i16>,
}

impl Renderer {
    fn new(buffer: Arc<Buffer>) -> Self {
        Self {
            playout: PlayoutController::new(buffer.rate, TARGET),
            buffer,
            // PlayoutController can consume up to 0.5% extra for clock drift.
            input: vec![0; 2 * (CHUNK + 16)],
            output: vec![0; 2 * CHUNK],
        }
    }

    fn build<T: SizedSample + FromSample<i16>>(
        mut self,
        device: &cpal::Device,
        config: StreamConfig,
        failed: &Arc<AtomicBool>,
    ) -> Result<Stream, cpal::Error> {
        let channels = usize::from(config.channels);
        let failed = Arc::clone(failed);
        device.build_output_stream(
            config,
            move |samples: &mut [T], _| self.render(samples, channels),
            move |error| {
                use cpal::ErrorKind::{DeviceChanged, RealtimeDenied, Xrun};
                if !matches!(error.kind(), DeviceChanged | RealtimeDenied | Xrun) {
                    failed.store(true, Ordering::Release);
                }
            },
            None,
        )
    }

    fn render<T: SizedSample + FromSample<i16>>(&mut self, samples: &mut [T], channels: usize) {
        samples.fill(T::EQUILIBRIUM);
        if self.buffer.controls.stopped.load(Ordering::Acquire) {
            return;
        }
        let volume = self.buffer.controls.volume.load(Ordering::Relaxed);
        let gains = [volume as u16, (volume >> 16) as u16];
        for chunk in samples.chunks_mut(CHUNK * channels) {
            let requested = chunk.len() / channels;
            if requested == 0 {
                break;
            }
            let (consume, play) = match self
                .playout
                .next_period(self.buffer.frames.len(), requested)
            {
                Period::Silence => continue,
                Period::Underrun { consume } => (consume, consume),
                Period::Play { skip, consume } => {
                    for _ in 0..skip {
                        self.buffer.frames.pop();
                    }
                    (consume, requested)
                }
            };
            let input = &mut self.input[..2 * consume];
            for pair in input.as_chunks_mut::<2>().0 {
                *pair = self.buffer.frames.pop().unwrap_or_default();
            }
            let output = &mut self.output[..2 * play];
            stretch(input, 2, output);
            let (pairs, _) = output.as_chunks::<2>();
            for (frame, pair) in chunk.chunks_exact_mut(channels).zip(pairs) {
                let left = i32::from(pair[0]) * i32::from(gains[0]) / 65535;
                let right = i32::from(pair[1]) * i32::from(gains[1]) / 65535;
                if channels == 1 {
                    frame[0] = T::from_sample(((left + right) / 2) as i16);
                } else {
                    frame[0] = T::from_sample(left as i16);
                    frame[1] = T::from_sample(right as i16);
                }
            }
        }
        self.buffer.report_latency();
    }
}
