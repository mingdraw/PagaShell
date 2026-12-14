use std::io::Read;
use std::sync::Arc;

use anyhow::{anyhow, ensure, Context, Result};
use serde::Deserialize;

use super::terminal::TerminalFrame;
use crate::terminal::{recording::Recorder, TerminalCore};

async fn recorder(id: u32, ssh: bool) -> Result<Arc<Recorder>> {
    if ssh {
        super::ssh::recorder(id).await
    } else {
        super::local_terminal::recorder(id).await
    }
}

pub async fn start_cast(id: u32, ssh: bool, path: String, cols: u32, rows: u32) -> Result<()> {
    let recorder = recorder(id, ssh).await?;
    tokio::task::spawn_blocking(move || recorder.start(path, cols, rows)).await?
}

pub async fn stop_cast(id: u32, ssh: bool) -> Result<()> {
    if let Ok(recorder) = recorder(id, ssh).await {
        recorder.stop().await?;
    }
    Ok(())
}

const INVALID: &str = "无法读取录制文件，请选择有效的 asciicast v2 文件";
const LIMIT: u64 = 128 * 1024 * 1024;

#[derive(Deserialize)]
struct Header {
    version: u32,
    width: u32,
    height: u32,
}

enum Action {
    Output(String),
    Resize(u32, u32),
}

fn check_size(cols: u32, rows: u32) -> Result<()> {
    ensure!(
        (2..=4096).contains(&cols) && (1..=1024).contains(&rows) && cols * rows <= 512 * 1024,
        INVALID
    );
    Ok(())
}

/// Offline only. No terminal replies, input, titles or commands go to a live session.
#[flutter_rust_bridge::frb(opaque)]
pub struct CastPlayer {
    header: Header,
    events: Vec<(f64, Action)>,
    next: usize,
    screen: TerminalCore,
}

impl CastPlayer {
    pub fn open(path: String) -> Result<Self> {
        let file = std::fs::File::open(path).map_err(|_| anyhow!(INVALID))?;
        let metadata = file.metadata().map_err(|_| anyhow!(INVALID))?;
        ensure!(metadata.is_file() && metadata.len() <= LIMIT, INVALID);
        let mut data = String::new();
        file.take(LIMIT + 1)
            .read_to_string(&mut data)
            .map_err(|_| anyhow!(INVALID))?;
        ensure!(data.len() as u64 <= LIMIT, INVALID);
        Self::parse(&data)
    }

    fn parse(data: &str) -> Result<Self> {
        let mut lines = data.lines();
        let header: Header =
            serde_json::from_str(lines.next().context(INVALID)?).map_err(|_| anyhow!(INVALID))?;
        ensure!(header.version == 2, INVALID);
        check_size(header.width, header.height)?;
        let mut events = Vec::new();
        let mut previous = 0.0;
        for line in lines.filter(|line| !line.trim().is_empty()) {
            let (time, kind, value): (f64, String, String) =
                serde_json::from_str(line).map_err(|_| anyhow!(INVALID))?;
            ensure!(
                time >= previous && time <= 31_536_000.0 && events.len() < 2_000_000,
                INVALID
            );
            previous = time;
            let action = match kind.as_str() {
                "o" => Action::Output(value),
                "r" => {
                    let (cols, rows) = value.split_once('x').context(INVALID)?;
                    let cols = cols.parse().map_err(|_| anyhow!(INVALID))?;
                    let rows = rows.parse().map_err(|_| anyhow!(INVALID))?;
                    check_size(cols, rows)?;
                    Action::Resize(cols, rows)
                }
                _ => continue,
            };
            events.push((time, action));
        }
        let screen = TerminalCore::new(header.width, header.height, 0);
        Ok(Self {
            header,
            events,
            next: 0,
            screen,
        })
    }

    pub fn duration_seconds(&self) -> f64 {
        self.events.last().map_or(0.0, |event| event.0)
    }

    pub fn render(&mut self, seconds: f64, restart: bool) -> Option<TerminalFrame> {
        if restart {
            self.next = 0;
            self.screen = TerminalCore::new(self.header.width, self.header.height, 0);
        }
        while let Some((time, event)) = self.events.get(self.next) {
            if *time > seconds {
                break;
            }
            match event {
                Action::Output(value) => {
                    for bytes in value.as_bytes().chunks(8192) {
                        self.screen.feed(bytes);
                    }
                }
                Action::Resize(cols, rows) => self.screen.resize(*cols, *rows),
            }
            self.next += 1;
        }
        if self.next == self.events.len() {
            self.screen.finish();
        } else {
            self.screen.expire_sync();
        }
        self.screen.frame().map(Into::into)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[tokio::test]
    async fn records_unicode_and_resizes_without_overwriting() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("test.cast").to_str().unwrap().to_owned();
        let writer = Recorder::default();
        writer.start(path.clone(), 80, 24).unwrap();
        let text = "中文".as_bytes();
        writer.output(&text[..2]);
        writer.output(&text[2..]);
        writer.resize(90, 30);
        writer.stop().await.unwrap();
        assert!(writer.start(path.clone(), 80, 24).is_err());
        assert!(std::fs::read_to_string(&path).unwrap().contains("中文"));
        let mut player = CastPlayer::open(path).unwrap();
        let frame = player.render(player.duration_seconds(), false).unwrap();
        assert_eq!((frame.columns, frame.rows), (90, 30));
    }

    #[test]
    fn playback_ignores_input_and_can_rewind() {
        let mut player = CastPlayer::parse(
            r#"{"version":2,"width":80,"height":24}
[0,"o","A"]
[1,"i","password"]
[2,"r","90x30"]
[3,"o","B"]"#,
        )
        .unwrap();
        assert_eq!(player.render(1.0, false).unwrap().cursor_x, 1);
        assert_eq!(player.render(3.0, false).unwrap().columns, 90);
        assert_eq!(player.render(0.0, true).unwrap().columns, 80);
        assert!(CastPlayer::parse(r#"{"version":2,"width":65535,"height":100}"#).is_err());
        assert!(CastPlayer::parse("{bad").is_err());
    }
}
