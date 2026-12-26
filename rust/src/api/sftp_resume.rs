//! Verify all bytes before the first resumed write, without trusting the length or
//! timestamps alone. An optional read-only SSH channel saves a second WAN transfer.

use super::*;
use sha2::{Digest, Sha256};
use tokio::io::AsyncBufReadExt;

pub(super) const HASH_BLOCK: u64 = 8 * 1024 * 1024;
const PROBE_TIMEOUT: Duration = Duration::from_secs(3);

pub(super) struct ResumeCheck<'a> {
    sftp: &'a TransferSftp,
    cancel: &'a CancellationToken,
    handle: &'a SftpHandle,
    path: &'a str,
    attrs: &'a FileAttributes,
    progress: &'a (dyn Fn(TransferProgress) + Sync),
    last: tokio::time::Instant,
}

impl<'a> ResumeCheck<'a> {
    pub(super) fn new(
        sftp: &'a TransferSftp,
        cancel: &'a CancellationToken,
        handle: &'a SftpHandle,
        path: &'a str,
        attrs: &'a FileAttributes,
        progress: &'a (dyn Fn(TransferProgress) + Sync),
    ) -> Self {
        Self {
            sftp,
            cancel,
            handle,
            path,
            attrs,
            progress,
            last: tokio::time::Instant::now(),
        }
    }

    fn report(&mut self, checked: u64, total: u64) {
        if checked < total && (checked == 0 || self.last.elapsed() >= PROGRESS_EMIT_INTERVAL) {
            self.last = tokio::time::Instant::now();
            (self.progress)(TransferProgress {
                route: None,
                transferred: checked,
                total,
                verifying: true,
                completed: false,
            });
        }
    }

    pub(super) async fn verify(mut self, local: &mut tokio::fs::File, offset: u64) -> Result<()> {
        if offset == 0 {
            return Ok(());
        }
        if let Some(id) = self.sftp.ssh_session.filter(|_| self.can_hash(offset)) {
            self.report(0, offset);
            let opening = tokio::time::timeout(PROBE_TIMEOUT, open_agent_channel(id));
            let opened = self
                .cancel
                .run_until_cancelled(opening)
                .await
                .ok_or_else(|| anyhow!("传输已取消"))?;
            if let Ok(Ok(mut channel)) = opened {
                let result = self
                    .cancel
                    .run_until_cancelled(self.hash_prefix(&mut channel, local, offset))
                    .await;
                let _ = tokio::time::timeout(SSH_CLEANUP_TIMEOUT, channel.close()).await;
                let verified = result.ok_or_else(|| anyhow!("传输已取消"))??;
                if verified {
                    return Ok(());
                }
                // An unavailable command, a namespace difference or an incomplete reply
                // requires a full comparison from zero on the original SFTP handle.
                if local.stream_position().await? != 0 {
                    local.rewind().await.context("读取本地文件失败")?;
                    self.report(0, offset);
                }
            }
        }
        self.compare_bytes(local, offset).await
    }

    async fn compare_bytes(&mut self, local: &mut tokio::fs::File, offset: u64) -> Result<()> {
        let queue_deadline = TRANSFER_STALL
            .as_secs()
            .saturating_mul(sftp_copy::relay::MAX_WINDOW as u64);
        self.sftp.session.set_timeout(queue_deadline);
        // Cap read-ahead at the breakpoint so upload continues at exactly this byte.
        let mut reader = BufReader::with_capacity(TRANSFER_FILE_BUFFER, local.take(offset));
        let mut buf = vec![0; self.sftp.read_len as usize];
        let mut window = sftp_copy::relay::Window::new(self.sftp.read_len as usize);
        let mut next_offset = 0u64;
        let mut checked = 0u64;
        loop {
            while next_offset < offset && !window.full() {
                anyhow::ensure!(!self.cancel.is_cancelled(), "传输已取消");
                let len = (offset - next_offset).min(u64::from(self.sftp.read_len)) as u32;
                let sftp = self.sftp;
                let handle = self.handle;
                let req_offset = next_offset;
                window
                    .submit(async move {
                        Ok((req_offset, len, sftp.read(handle, req_offset, len).await?))
                    })
                    .await;
                next_offset += u64::from(len);
            }
            if window.is_empty() {
                break;
            }
            let (req_offset, len, data) =
                window.next(self.cancel).await.context("读取远程文件失败")?;
            let bytes = self
                .sftp
                .finish_block(self.cancel, self.handle, req_offset, len, data)
                .await
                .context("读取远程文件失败")?;
            transfer_io(self.cancel, reader.read_exact(&mut buf[..bytes.len()]))
                .await
                .context("读取本地文件失败")?;
            anyhow::ensure!(bytes == buf[..bytes.len()], resume_mismatch());
            checked += bytes.len() as u64;
            self.report(checked, offset);
        }
        anyhow::ensure!(checked == offset, resume_mismatch());
        Ok(())
    }

    fn can_hash(&self, offset: u64) -> bool {
        offset >= HASH_BLOCK
            && self.attrs.file_type().is_file()
            && self.attrs.size.is_some_and(|size| size >= offset)
            && self.attrs.mtime.is_some()
            && self.path.starts_with('/')
            && self.path.len() <= 4096
            && !self.path.chars().any(char::is_control)
            && !self.path.split('/').any(|part| matches!(part, "." | ".."))
    }

    /// Compare the complete prefix on the two authenticated hosts, transferring
    /// only per-block digests. Missing or unverified helpers use SFTP instead.
    pub(super) async fn verify_pair(mut self, target: Self, offset: u64) -> Result<bool> {
        let (Some(src), Some(dst)) = (self.sftp.ssh_session, target.sftp.ssh_session) else {
            return Ok(false);
        };
        if !self.can_hash(offset) || !target.can_hash(offset) {
            return Ok(false);
        }
        let open = |id| async move {
            tokio::time::timeout(PROBE_TIMEOUT, open_agent_channel(id))
                .await
                .ok()?
                .ok()
        };
        let (mut source, mut destination) = self
            .cancel
            .run_until_cancelled(async { tokio::join!(open(src), open(dst)) })
            .await
            .context("传输已取消")?;
        let cancel = self.cancel;
        let verify = async {
            let (Some(a), Some(b)) = (&mut source, &mut destination) else {
                return Ok(false);
            };
            let ready = tokio::join!(self.start_hash(a, offset), target.start_hash(b, offset));
            if ready != (true, true) {
                return Ok(false);
            }
            let mut first = BufReader::new(a.make_reader());
            let mut second = BufReader::new(b.make_reader());
            let mut checked = 0;
            while checked < offset {
                let (Some(left), Some(right)) =
                    tokio::join!(next_digest(&mut first), next_digest(&mut second))
                else {
                    return Ok(false);
                };
                anyhow::ensure!(left.eq_ignore_ascii_case(&right), resume_mismatch());
                checked += HASH_BLOCK.min(offset - checked);
                self.report(checked, offset);
            }
            let (left, right) = tokio::try_join!(trailer(&mut first), trailer(&mut second))?;
            Ok(left && right)
        };
        let result = cancel.run_until_cancelled(verify).await;
        let close = |channel: Option<russh::Channel<client::Msg>>| async move {
            if let Some(channel) = channel {
                let _ = tokio::time::timeout(SSH_CLEANUP_TIMEOUT, channel.close()).await;
            }
        };
        tokio::join!(close(source), close(destination));
        result.context("传输已取消")?
    }

    async fn start_hash(&self, channel: &mut russh::Channel<client::Msg>, offset: u64) -> bool {
        let probe = async {
            let command = server_status_command(include_str!("sftp_resume.sh"));
            channel.exec(true, command).await.ok()?;
            // SFTP-only accounts may reject exec and keep the channel open.
            loop {
                match channel.wait().await? {
                    ChannelMsg::WindowAdjusted { .. } => continue,
                    ChannelMsg::Success => break,
                    _ => return None,
                }
            }
            // Never interpolate a path into a command or send it to an unsupported shell.
            let mut reader = BufReader::new(channel.make_reader());
            if line(&mut reader).await? != "PAGA_HASH_1" {
                return None;
            }
            drop(reader);
            channel
                .data(format!("{}\n", self.path).as_bytes())
                .await
                .ok()?;
            let mut reader = BufReader::new(channel.make_reader());
            let identity = line(&mut reader).await?;
            let mut fields = identity.split_ascii_whitespace();
            let pid = fields.next()?.parse::<u32>().ok()?;
            let size = fields.next()?.parse::<u64>().ok()?;
            let mtime = fields.next()?.parse::<u32>().ok()?;
            if fields.next().is_some()
                || Some(size) != self.attrs.size
                || Some(mtime) != self.attrs.mtime
            {
                return None;
            }
            // A shell and the SFTP subsystem can have different roots. Require SFTP to
            // resolve the helper's actual open descriptor back to this same absolute path.
            let session = &self.sftp.session;
            let fd = format!("/proc/{pid}/fd/3");
            let (link, attrs) =
                tokio::try_join!(session.readlink(fd), session.fstat(self.handle)).ok()?;
            if link.files.len() != 1
                || link.files[0].filename != self.path
                || remote_changed(self.attrs, &attrs.attrs)
            {
                return None;
            }
            drop(reader);
            channel
                .data(format!("{offset} {HASH_BLOCK}\n").as_bytes())
                .await
                .ok()?;
            channel.eof().await.ok()?;
            Some(())
        };
        matches!(
            tokio::time::timeout(PROBE_TIMEOUT, probe).await,
            Ok(Some(()))
        )
    }

    async fn hash_prefix(
        &mut self,
        channel: &mut russh::Channel<client::Msg>,
        local: &mut tokio::fs::File,
        offset: u64,
    ) -> Result<bool> {
        if !self.start_hash(channel, offset).await {
            return Ok(false);
        }
        let mut reader = BufReader::new(channel.make_reader());
        let mut buffer = vec![0; HASH_BLOCK as usize];
        let mut checked = 0;
        while checked < offset {
            let len = HASH_BLOCK.min(offset - checked) as usize;
            transfer_io(self.cancel, local.read_exact(&mut buffer[..len]))
                .await
                .context("读取本地文件失败")?;
            let (buf, digest) = tokio::task::spawn_blocking(move || {
                let digest = hex::encode(Sha256::digest(&buffer[..len]));
                (buffer, digest)
            })
            .await?;
            buffer = buf;
            let Some(hash) = next_digest(&mut reader).await else {
                return Ok(false);
            };
            anyhow::ensure!(digest.eq_ignore_ascii_case(&hash), resume_mismatch());
            checked += len as u64;
            self.report(checked, offset);
        }
        trailer(&mut reader).await
    }
}

async fn next_digest(reader: &mut (impl tokio::io::AsyncBufRead + Unpin)) -> Option<String> {
    let mut reply = tokio::time::timeout(TRANSFER_IO_TIMEOUT, line(reader))
        .await
        .ok()??;
    let hash = reply.strip_suffix("  -")?;
    if hash.len() != 64 || !hash.bytes().all(|c| c.is_ascii_hexdigit()) {
        return None;
    }
    reply.truncate(64);
    Some(reply)
}

// A complete trailer is mandatory, even after receiving every digest.
async fn trailer(reader: &mut (impl tokio::io::AsyncBufRead + Unpin)) -> Result<bool> {
    match tokio::time::timeout(PROBE_TIMEOUT, line(reader)).await {
        Ok(Some(line)) if line == "PAGA_OK" => Ok(true),
        Ok(Some(line)) if line == "PAGA_CHANGED" => {
            anyhow::bail!("续传期间文件已变化，请重新发起传输")
        }
        _ => Ok(false),
    }
}

async fn line(reader: &mut (impl tokio::io::AsyncBufRead + Unpin)) -> Option<String> {
    let mut text = String::new();
    reader.take(128).read_line(&mut text).await.ok()?;
    text.strip_suffix('\n').map(str::to_owned)
}
