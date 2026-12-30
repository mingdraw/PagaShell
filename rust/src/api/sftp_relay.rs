//! A bounded in-memory pipe between the two private SFTP channels. Never
//! expose the SSH connections as listeners or open new ports on either host.
use super::*;
use futures_util::future::{maybe_done, BoxFuture, MaybeDone};
use russh_sftp::{client::rawsession::PendingWrite, protocol::Status};
use tokio::time::Instant;

// Bound both legs by total in-flight bytes so fast links saturate high-BDP
// WAN paths (up to 16 MiB) while slow uplinks still back off promptly.
const MAX_WINDOW: usize = 64;
pub(in crate::api::ssh) const QUEUE_DEADLINE: u64 =
    TRANSFER_STALL.as_secs().saturating_mul(MAX_WINDOW as u64);
const MAX_INFLIGHT_BYTES: usize = 16 * 1024 * 1024;
const INITIAL_INFLIGHT_BYTES: usize = 2 * 1024 * 1024;
const INITIAL_MIN_WINDOW: usize = 8;
const MIN_WINDOW: usize = 2;
const PIPE_BYTES: usize = 4 * 1024 * 1024;
const MIN_PIPE_BLOCKS: usize = 4;
const MAX_PIPE_BLOCKS: usize = 32;

pub(in crate::api::ssh) fn pipe_blocks(block_size: usize) -> usize {
    (PIPE_BYTES / block_size.max(1)).clamp(MIN_PIPE_BLOCKS, MAX_PIPE_BLOCKS)
}
const GROW_RTT_MAX: Duration = Duration::from_millis(800);
const SHRINK_RTT_MIN: Duration = Duration::from_secs(2);

fn window_bounds(block_size: usize) -> (usize, usize) {
    let block = block_size.max(1);
    let cap = (MAX_INFLIGHT_BYTES / block).clamp(MIN_WINDOW, MAX_WINDOW);
    let initial = (INITIAL_INFLIGHT_BYTES / block).clamp(INITIAL_MIN_WINDOW, cap);
    (initial, cap)
}

struct WindowControl {
    limit: usize,
    cap: usize,
    sample: usize,
    slow_start: bool,
}

impl WindowControl {
    fn new(block_size: usize) -> Self {
        let (initial, cap) = window_bounds(block_size);
        Self {
            limit: initial,
            cap,
            sample: 0,
            slow_start: initial < cap,
        }
    }

    // A fast first reply after reconnect doesn't mean the VPN can accept
    // another burst. Keep the cap for this attempt, including prefix reads.
    fn back_off(&mut self, retries: u8) {
        self.cap = match retries {
            0 => return,
            1 => self.cap.min(4),
            _ => 1,
        };
        self.limit = self.limit.min(self.cap);
        self.slow_start = false;
    }

    fn on_reply(&mut self, sent: Instant, remaining_pending: usize) {
        let age = sent.elapsed();
        if self.slow_start {
            if age >= SHRINK_RTT_MIN {
                self.slow_start = false;
                self.limit = (self.limit / 2).max(MIN_WINDOW).min(self.cap);
                self.sample = remaining_pending;
            } else if age <= GROW_RTT_MAX {
                self.limit = (self.limit + 1).min(self.cap);
                if self.limit == self.cap {
                    self.slow_start = false;
                    self.sample = remaining_pending;
                }
            } else {
                self.slow_start = false;
                self.sample = remaining_pending;
            }
        } else if self.sample == 0 {
            if age >= SHRINK_RTT_MIN {
                self.limit = (self.limit / 2).max(MIN_WINDOW).min(self.cap);
            } else if age <= GROW_RTT_MAX {
                self.limit = (self.limit * 2).min(self.cap);
            }
            self.sample = remaining_pending;
        } else {
            self.sample -= 1;
        }
    }
}

// All pending requests keep their own deadline. A select! which receives
// another block must not reset the wait for the oldest outstanding ACK.
async fn wait_for_head<F: Future>(
    cancel: &CancellationToken,
    deadline: &mut Option<Instant>,
    request: F,
) -> Result<F::Output> {
    let until = *deadline.get_or_insert_with(|| Instant::now() + TRANSFER_STALL);
    cancel
        .run_until_cancelled(tokio::time::timeout_at(until, request))
        .await
        .context("传输已取消")?
        .map_err(|_| TransferTimeout.into())
}

struct PendingRead<'a> {
    offset: u64,
    len: u32,
    sent: Instant,
    deadline: Option<Instant>,
    reply: MaybeDone<BoxFuture<'a, Result<Vec<u8>>>>,
}

pub(in crate::api::ssh) enum ReadMode {
    Download,
    Verify,
    Copy(u32),
}

impl ReadMode {
    fn block_size(&self, sftp: &TransferSftp) -> u32 {
        match self {
            Self::Copy(size) => *size,
            _ => sftp.read_len,
        }
    }

    fn read_error(&self, error: anyhow::Error) -> anyhow::Error {
        match self {
            Self::Copy(_) => error, // The caller distinguishes source and target errors.
            _ => error.context("读取远程文件失败"),
        }
    }
}

pub(in crate::api::ssh) struct Reader<'a> {
    sftp: &'a TransferSftp,
    handle: &'a SftpHandle,
    offset: u64,
    end: u64,
    mode: ReadMode,
    pending: VecDeque<PendingRead<'a>>,
    ctrl: WindowControl,
}

impl<'a> Reader<'a> {
    pub(in crate::api::ssh) fn new(
        sftp: &'a TransferSftp,
        handle: &'a SftpHandle,
        offset: u64,
        end: u64,
        mode: ReadMode,
    ) -> Self {
        let ctrl = WindowControl::new(mode.block_size(sftp) as usize);
        Self {
            sftp,
            handle,
            offset,
            end,
            mode,
            pending: VecDeque::with_capacity(ctrl.cap),
            ctrl,
        }
    }

    pub(super) fn copy(
        file: &'a File<'a>,
        offset: u64,
        end: u64,
        block_size: u32,
        retries: u8,
    ) -> Self {
        let mut reader = Self::new(
            file.transport,
            &file.handle,
            offset,
            end,
            ReadMode::Copy(block_size),
        );
        reader.ctrl.back_off(retries);
        reader
    }

    async fn refill(&mut self, cancel: &CancellationToken) -> Result<()> {
        while self.offset < self.end && self.pending.len() < self.ctrl.limit {
            anyhow::ensure!(!cancel.is_cancelled(), "传输已取消");
            let len =
                (self.end - self.offset).min(u64::from(self.mode.block_size(self.sftp))) as u32;
            let request: BoxFuture<'a, _> = Box::pin(self.sftp.read(self.handle, self.offset, len));
            let mut reply = maybe_done(request);
            // Dispatch once in offset order, including immediately ready reads.
            let _ = futures_util::poll!(&mut reply);
            self.pending.push_back(PendingRead {
                offset: self.offset,
                len,
                sent: Instant::now(),
                deadline: None,
                reply,
            });
            self.offset += u64::from(len);
        }
        Ok(())
    }

    async fn read_head(&mut self, cancel: &CancellationToken) -> Result<(u64, u32, Vec<u8>)> {
        let head = self.pending.front_mut().expect("nonempty read window");
        wait_for_head(cancel, &mut head.deadline, &mut head.reply).await?;
        let mut request = self.pending.pop_front().unwrap();
        let data = Pin::new(&mut request.reply).take_output().unwrap()?;
        self.ctrl.on_reply(request.sent, self.pending.len());
        Ok((request.offset, request.len, data))
    }

    pub(in crate::api::ssh) async fn next(
        &mut self,
        cancel: &CancellationToken,
    ) -> Result<Option<Vec<u8>>> {
        self.refill(cancel).await?;
        if self.pending.is_empty() {
            return Ok(None);
        }
        let (offset, len, data) = self
            .read_head(cancel)
            .await
            .map_err(|error| self.mode.read_error(error))?;
        // Resume verification compares this block before scheduling another.
        if !matches!(self.mode, ReadMode::Verify) {
            self.refill(cancel).await?;
        }
        self.sftp
            .finish_block(cancel, self.handle, offset, len, data)
            .await
            .map(Some)
            .map_err(|error| self.mode.read_error(error))
    }
}

struct PendingWriteEntry {
    end: u64,
    sent: Instant,
    deadline: Option<Instant>,
    ack: PendingWrite,
}

pub(in crate::api::ssh) struct WriteWindow<'a> {
    target: &'a TransferSftp,
    handle: &'a SftpHandle,
    chunk: usize,
    submitted: u64,
    confirmed: u64,
    pending: VecDeque<PendingWriteEntry>,
    ctrl: WindowControl,
}

impl<'a> WriteWindow<'a> {
    pub(in crate::api::ssh) fn new(
        target: &'a TransferSftp,
        handle: &'a SftpHandle,
    ) -> Result<Self> {
        // Length, type, request id, handle, offset and data length precede each WRITE.
        let chunk = target.write_len.min(
            target
                .packet_len
                .saturating_sub(25 + handle.as_bytes().len() as u64),
        ) as usize;
        anyhow::ensure!(chunk > 0, "SFTP 子系统数据包限制过小");
        let ctrl = WindowControl::new(chunk);
        Ok(Self {
            target,
            handle,
            chunk,
            submitted: 0,
            confirmed: 0,
            pending: VecDeque::with_capacity(ctrl.cap),
            ctrl,
        })
    }

    pub(in crate::api::ssh) fn chunk(&self) -> usize {
        self.chunk
    }

    fn full(&self) -> bool {
        self.pending.len() >= self.ctrl.limit
    }

    fn acknowledge(&mut self, result: Result<Status, SftpError>) -> Result<()> {
        let request = self.pending.pop_front().unwrap();
        result.context("写入远程文件失败")?;
        self.ctrl.on_reply(request.sent, self.pending.len());
        self.confirmed = request.end;
        Ok(())
    }

    async fn next(&mut self, cancel: &CancellationToken) -> Result<()> {
        let head = self.pending.front_mut().expect("nonempty write window");
        let result = wait_for_head(cancel, &mut head.deadline, &mut head.ack)
            .await
            .context("写入远程文件失败")?;
        self.acknowledge(result)
    }

    pub(in crate::api::ssh) async fn write_from(
        &mut self,
        rx: &mut mpsc::Receiver<Vec<u8>>,
        cancel: &CancellationToken,
        start: u64,
        total: u64,
        route: Option<SftpCopyRoute>,
        progress: &(dyn Fn(TransferProgress) + Sync),
    ) -> Result<u64> {
        // Keep both boundaries even when try_join! drops this future because
        // the reader disconnected. UI progress is throttled and cannot be used.
        self.submitted = start;
        self.confirmed = start;
        let mut report = progress_reporter(start, total, route, progress);
        let mut eof = false;
        let mut block = Vec::new();
        let mut pos = 0;
        while !eof || pos < block.len() || !self.pending.is_empty() {
            anyhow::ensure!(!cancel.is_cancelled(), "传输已取消");
            while let Some(head) = self.pending.front_mut() {
                let std::task::Poll::Ready(result) = futures_util::poll!(&mut head.ack) else {
                    break;
                };
                self.acknowledge(result)?;
            }
            while !self.full() {
                if pos == block.len() {
                    match rx.try_recv() {
                        Ok(data) if data.is_empty() => continue,
                        Ok(data) => {
                            block = data;
                            pos = 0;
                        }
                        Err(mpsc::error::TryRecvError::Empty) => break,
                        Err(mpsc::error::TryRecvError::Disconnected) => {
                            eof = true;
                            break;
                        }
                    }
                }
                anyhow::ensure!(!cancel.is_cancelled(), "传输已取消");
                let take = (block.len() - pos).min(self.chunk);
                let ack = self
                    .target
                    .session
                    .write_nowait(
                        self.handle.as_bytes(),
                        self.submitted,
                        &block[pos..pos + take],
                    )
                    .context("写入远程文件失败")?;
                self.submitted += take as u64;
                self.pending.push_back(PendingWriteEntry {
                    end: self.submitted,
                    sent: Instant::now(),
                    deadline: None,
                    ack,
                });
                pos += take;
                // Upload progress counts submitted bytes. Relays report only acknowledged data.
                if route.is_none() {
                    report(self.submitted);
                }
            }
            if route.is_some() {
                report(self.confirmed);
            }
            if pos == block.len() && !eof && !self.full() {
                let data = if self.pending.is_empty() {
                    rx.recv().await
                } else {
                    tokio::select! {
                        ack = self.next(cancel) => {
                            ack?;
                            continue;
                        }
                        data = rx.recv() => data,
                    }
                };
                if let Some(data) = data {
                    block = data;
                    pos = 0;
                } else {
                    eof = true;
                }
            } else if !self.pending.is_empty() {
                self.next(cancel).await?;
            }
        }
        Ok(self.confirmed)
    }

    pub(in crate::api::ssh) async fn drain_cleanup_then(self, then: impl Future<Output = ()>) {
        transfer_cleanup(async {
            for request in self.pending {
                let _ = request.ack.await;
            }
            then.await;
        })
        .await;
    }
}

impl CopyJob<'_> {
    pub(super) async fn relay(&self, start: u64, partial: &mut PartialRelay) -> Result<()> {
        let mut writes = WriteWindow::new(self.target.transport, &self.target.handle)?;
        writes.ctrl.back_off(self.retries);
        let capacity = pipe_blocks(self.source.transport.read_len as usize).min(writes.ctrl.cap);
        let (tx, mut rx) = mpsc::channel(capacity);
        let read = async move {
            let mut reader = Reader::copy(
                self.source,
                start,
                self.total,
                self.source.transport.read_len,
                self.retries,
            );
            while let Some(data) = reader.next(self.cancel).await.context("读取源文件失败")?
            {
                tx.send(data).await.context("中转已停止")?;
            }
            Ok::<_, anyhow::Error>(())
        };
        let write = async {
            let confirmed = writes
                .write_from(
                    &mut rx,
                    self.cancel,
                    start,
                    self.total,
                    Some(partial.route),
                    self.progress,
                )
                .await?;
            anyhow::ensure!(confirmed == self.total, "源文件已变化，传输未完成");
            Ok::<_, anyhow::Error>(())
        };
        let result = tokio::try_join!(read, write);
        partial.confirmed = start.max(writes.confirmed);
        partial.submitted = partial.submitted.max(writes.submitted);
        if result.is_err() {
            writes.drain_cleanup_then(async {}).await;
        }
        result.map(|_| ())
    }
}
