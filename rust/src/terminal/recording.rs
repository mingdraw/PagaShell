use std::fs::OpenOptions;
use std::io::{BufWriter, Write};
use std::sync::{
    atomic::{AtomicBool, Ordering},
    Mutex,
};
use std::time::Instant;

use anyhow::{anyhow, ensure, Result};
use tokio::sync::mpsc;

const FAILED: &str = "无法写入录制文件，请检查路径、权限或剩余空间";

#[derive(Default)]
pub(crate) struct Recorder {
    active: AtomicBool,
    writer: Mutex<Option<Writer>>,
}

struct Writer {
    start: Instant,
    tx: mpsc::Sender<(f64, Event)>,
    task: tokio::task::JoinHandle<Result<()>>,
}

enum Event {
    Output(Vec<u8>),
    Resize(u32, u32),
}

impl Recorder {
    pub(crate) fn start(&self, path: String, cols: u32, rows: u32) -> Result<()> {
        let mut slot = self.writer.lock().unwrap();
        ensure!(slot.is_none(), "正在录制");
        let mut options = OpenOptions::new();
        options.write(true).create_new(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            options.mode(0o600);
        }
        let mut file = options
            .open(&path)
            .map_err(|_| anyhow!("无法新建录制文件，请检查终端设置中的保存目录和写入权限"))?;
        let header = serde_json::json!({"version":2, "width":cols, "height":rows});
        if writeln!(file, "{header}").is_err() {
            drop(file);
            let _ = std::fs::remove_file(path);
            return Err(anyhow!(FAILED));
        }
        let (tx, mut rx) = mpsc::channel(4096);
        let task = tokio::task::spawn_blocking(move || {
            let mut file = BufWriter::new(file);
            let mut pending = Vec::new();
            let mut last = 0.0;
            while let Some((time, event)) = rx.blocking_recv() {
                last = time;
                match event {
                    Event::Resize(cols, rows) => {
                        write_event(&mut file, time, "r", &format!("{cols}x{rows}"))?
                    }
                    Event::Output(data) => {
                        pending.extend(data);
                        // PTY reads and parser chunks can end inside a UTF-8 scalar.
                        let valid = std::str::from_utf8(&pending);
                        let split = match valid {
                            Err(error) if error.error_len().is_none() => error.valid_up_to(),
                            Err(_) => {
                                // Preserve even an incomplete suffix after invalid bytes.
                                let start = pending.len().saturating_sub(3);
                                (start..pending.len())
                                    .find(|i| {
                                        std::str::from_utf8(&pending[*i..]).is_err_and(|e| {
                                            e.valid_up_to() == 0 && e.error_len().is_none()
                                        })
                                    })
                                    .unwrap_or(pending.len())
                            }
                            Ok(_) => pending.len(),
                        };
                        if split > 0 {
                            write_event(
                                &mut file,
                                time,
                                "o",
                                &String::from_utf8_lossy(&pending[..split]),
                            )?;
                            pending.drain(..split);
                        }
                    }
                }
            }
            if !pending.is_empty() {
                write_event(&mut file, last, "o", &String::from_utf8_lossy(&pending))?;
            }
            file.flush().map_err(|_| anyhow!(FAILED))
        });
        *slot = Some(Writer {
            tx,
            task,
            start: Instant::now(),
        });
        self.active.store(true, Ordering::Release);
        Ok(())
    }

    fn push(&self, make: impl FnOnce() -> Event) {
        if !self.active.load(Ordering::Acquire) {
            return;
        }
        if let Some(writer) = self.writer.lock().unwrap().as_ref() {
            if writer
                .tx
                .try_send((writer.start.elapsed().as_secs_f64(), make()))
                .is_err()
            {
                // Do not block the SSH reader or silently claim a complete recording.
                self.active.store(false, Ordering::Release);
            }
        }
    }

    pub(crate) fn output(&self, bytes: &[u8]) {
        self.push(|| Event::Output(bytes.to_vec()));
    }

    pub(crate) fn resize(&self, cols: u32, rows: u32) {
        self.push(|| Event::Resize(cols, rows));
    }

    pub(crate) async fn stop(&self) -> Result<()> {
        let writer = self.writer.lock().unwrap().take();
        if let Some(writer) = writer {
            let complete = self.active.swap(false, Ordering::AcqRel);
            drop(writer.tx);
            writer.task.await.map_err(|_| anyhow!(FAILED))??;
            ensure!(complete, FAILED);
        }
        Ok(())
    }
}

fn write_event(file: &mut impl Write, time: f64, kind: &str, text: &str) -> Result<()> {
    serde_json::to_writer(&mut *file, &(time, kind, text)).map_err(|_| anyhow!(FAILED))?;
    writeln!(file).map_err(|_| anyhow!(FAILED))
}
