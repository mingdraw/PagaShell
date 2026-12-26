//! A bounded in-memory pipe between the two private SFTP channels. Never
//! expose the SSH connections as listeners or open new ports on either host.
use super::*;
use futures_util::future::{maybe_done, BoxFuture, MaybeDone};
use russh_sftp::client::rawsession::PendingWrite;
use tokio::time::Instant;

// Bound both legs by total in-flight bytes so fast links saturate high-BDP
// WAN paths (up to 16 MiB) while slow uplinks still back off promptly.
pub(in crate::api::ssh) const MAX_WINDOW: usize = 64;
const MAX_INFLIGHT_BYTES: usize = 16 * 1024 * 1024;
const INITIAL_INFLIGHT_BYTES: usize = 2 * 1024 * 1024;
const INITIAL_MIN_WINDOW: usize = 8;
const MIN_WINDOW: usize = 2;
pub(in crate::api::ssh) const PIPE_BYTES: usize = 4 * 1024 * 1024;
pub(in crate::api::ssh) const MIN_PIPE_BLOCKS: usize = 4;
pub(in crate::api::ssh) const MAX_PIPE_BLOCKS: usize = 32;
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

struct Pending<'a, T> {
    sent: Instant,
    deadline: Option<Instant>,
    reply: MaybeDone<BoxFuture<'a, Result<T>>>,
}

pub(in crate::api::ssh) struct Window<'a, T> {
    pending: VecDeque<Pending<'a, T>>,
    ctrl: WindowControl,
}

impl<'a, T: Unpin> Window<'a, T> {
    pub(in crate::api::ssh) fn new(block_size: usize) -> Self {
        let ctrl = WindowControl::new(block_size);
        Self {
            pending: VecDeque::with_capacity(ctrl.cap),
            ctrl,
        }
    }

    pub(in crate::api::ssh) fn full(&self) -> bool {
        self.pending.len() >= self.ctrl.limit
    }

    pub(in crate::api::ssh) fn is_empty(&self) -> bool {
        self.pending.is_empty()
    }

    pub(in crate::api::ssh) async fn submit(
        &mut self,
        request: impl Future<Output = Result<T>> + Send + 'a,
    ) {
        let request: BoxFuture<'a, _> = Box::pin(request);
        let mut reply = maybe_done(request);
        // Dispatch once, in offset order. Never reissue an unacknowledged
        // request when a timer fires or another branch of select wins.
        let _ = futures_util::poll!(&mut reply);
        self.pending.push_back(Pending {
            sent: Instant::now(),
            deadline: None,
            reply,
        });
    }

    pub(in crate::api::ssh) async fn next(&mut self, cancel: &CancellationToken) -> Result<T> {
        let front = self.pending.front_mut().expect("nonempty relay window");
        let deadline = *front
            .deadline
            .get_or_insert_with(|| Instant::now() + TRANSFER_STALL);
        cancel
            .run_until_cancelled(tokio::time::timeout_at(deadline, &mut front.reply))
            .await
            .context("传输已取消")?
            .map_err(|_| TransferTimeout)?;
        let mut request = self.pending.pop_front().unwrap();
        let value = Pin::new(&mut request.reply).take_output().unwrap()?;
        self.ctrl.on_reply(request.sent, self.pending.len());
        Ok(value)
    }
}

struct PendingWriteEntry {
    end: u64,
    sent: Instant,
    deadline: Option<Instant>,
    ack: PendingWrite,
}

pub(in crate::api::ssh) struct WriteWindow {
    pending: VecDeque<PendingWriteEntry>,
    ctrl: WindowControl,
}

impl WriteWindow {
    pub(in crate::api::ssh) fn new(block_size: usize) -> Self {
        let ctrl = WindowControl::new(block_size);
        Self {
            pending: VecDeque::with_capacity(ctrl.cap),
            ctrl,
        }
    }

    pub(in crate::api::ssh) fn full(&self) -> bool {
        self.pending.len() >= self.ctrl.limit
    }

    pub(in crate::api::ssh) fn is_empty(&self) -> bool {
        self.pending.is_empty()
    }

    pub(in crate::api::ssh) fn submit(&mut self, ack: PendingWrite, end: u64) {
        self.pending.push_back(PendingWriteEntry {
            end,
            sent: Instant::now(),
            deadline: None,
            ack,
        });
    }

    pub(in crate::api::ssh) async fn try_next(&mut self) -> Result<Option<u64>> {
        if self.pending.is_empty() {
            return Ok(None);
        }
        let ready = std::future::poll_fn(|cx| {
            let front = self
                .pending
                .front_mut()
                .expect("nonempty relay write window");
            match Pin::new(&mut front.ack).poll(cx) {
                std::task::Poll::Ready(result) => std::task::Poll::Ready(Some(result)),
                std::task::Poll::Pending => std::task::Poll::Ready(None),
            }
        })
        .await;
        let Some(result) = ready else {
            return Ok(None);
        };
        let request = self.pending.pop_front().unwrap();
        result?;
        self.ctrl.on_reply(request.sent, self.pending.len());
        Ok(Some(request.end))
    }

    pub(in crate::api::ssh) async fn next(&mut self, cancel: &CancellationToken) -> Result<u64> {
        let front = self
            .pending
            .front_mut()
            .expect("nonempty relay write window");
        // Receiving more source data can interrupt this await. Keep the same
        // head deadline across select! calls so a dead writer cannot linger.
        let deadline = *front
            .deadline
            .get_or_insert_with(|| Instant::now() + TRANSFER_STALL);
        let result = cancel
            .run_until_cancelled(tokio::time::timeout_at(deadline, &mut front.ack))
            .await
            .context("传输已取消")?
            .map_err(|_| TransferTimeout)?;
        let request = self.pending.pop_front().unwrap();
        result?;
        self.ctrl.on_reply(request.sent, self.pending.len());
        Ok(request.end)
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

pub(super) struct Reader<'a> {
    file: &'a File<'a>,
    block_size: u32,
    offset: u64,
    end: u64,
    window: Window<'a, (u64, u32, Vec<u8>)>,
}

impl<'a> Reader<'a> {
    pub(super) fn new(file: &'a File<'a>, offset: u64, end: u64, block_size: u32) -> Self {
        Self {
            file,
            block_size,
            offset,
            end,
            window: Window::new(block_size as usize),
        }
    }

    async fn refill(&mut self, cancel: &CancellationToken) -> Result<()> {
        let file = self.file;
        while self.offset < self.end && !self.window.full() {
            anyhow::ensure!(!cancel.is_cancelled(), "传输已取消");
            let len = (self.end - self.offset).min(u64::from(self.block_size)) as u32;
            let offset = self.offset;
            self.window
                .submit(async move {
                    Ok((
                        offset,
                        len,
                        file.transport.read(&file.handle, offset, len).await?,
                    ))
                })
                .await;
            self.offset += u64::from(len);
        }
        Ok(())
    }

    pub(super) async fn next(&mut self, cancel: &CancellationToken) -> Result<Option<Vec<u8>>> {
        self.refill(cancel).await?;
        if self.window.pending.is_empty() {
            return Ok(None);
        }
        let (offset, len, data) = self.window.next(cancel).await?;
        self.refill(cancel).await?;
        self.file
            .transport
            .finish_block(cancel, &self.file.handle, offset, len, data)
            .await
            .map(Some)
    }
}

impl CopyJob<'_> {
    pub(super) async fn relay(&self, start: u64, route: SftpCopyRoute) -> Result<()> {
        let target = self.target.transport;
        let handle = &self.target.handle;
        let chunk = target.write_len.min(
            target
                .packet_len
                .saturating_sub(25 + handle.as_bytes().len() as u64),
        ) as usize;
        anyhow::ensure!(chunk > 0, "SFTP 子系统数据包限制过小");
        let pipe_blocks = (PIPE_BYTES / (self.source.transport.read_len as usize).max(1))
            .clamp(MIN_PIPE_BLOCKS, MAX_PIPE_BLOCKS);
        let (tx, mut rx) = mpsc::channel(pipe_blocks);
        let read = async move {
            let mut reader = Reader::new(
                self.source,
                start,
                self.total,
                self.source.transport.read_len,
            );
            while let Some(data) = reader.next(self.cancel).await.context("读取源文件失败")?
            {
                tx.send(data).await.context("中转已停止")?;
            }
            Ok::<_, anyhow::Error>(())
        };
        let mut writes = WriteWindow::new(chunk);
        let write = async {
            let mut sent = start;
            let mut confirmed = start;
            let mut last_emit = start;
            let mut last = Instant::now();
            let mut eof = false;
            let mut block = Vec::<u8>::new();
            let mut pos = 0usize;
            while !eof || pos < block.len() || !writes.pending.is_empty() {
                anyhow::ensure!(!self.cancel.is_cancelled(), "传输已取消");
                while let Some(ack) = writes.try_next().await.context("写入远程文件失败")? {
                    confirmed = ack;
                }
                while !writes.full() {
                    while pos >= block.len() {
                        match rx.try_recv() {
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
                    if pos >= block.len() {
                        break;
                    }
                    anyhow::ensure!(!self.cancel.is_cancelled(), "传输已取消");
                    let take = (block.len() - pos).min(chunk);
                    let end = sent + take as u64;
                    let ack = target
                        .session
                        .write_nowait(handle.as_bytes(), sent, &block[pos..pos + take])
                        .context("写入远程文件失败")?;
                    writes.submit(ack, end);
                    sent = end;
                    pos += take;
                }
                if confirmed > last_emit
                    && (last.elapsed() >= PROGRESS_EMIT_INTERVAL
                        || (last_emit == start && confirmed - last_emit >= PROGRESS_EMIT_EVERY))
                {
                    self.report(route, confirmed);
                    last_emit = confirmed;
                    last = Instant::now();
                }
                if eof && pos >= block.len() && writes.pending.is_empty() {
                    break;
                }
                if pos >= block.len() && !eof && !writes.full() {
                    if writes.pending.is_empty() {
                        match rx.recv().await {
                            Some(data) => {
                                block = data;
                                pos = 0;
                            }
                            None => eof = true,
                        }
                    } else {
                        tokio::select! {
                            ack = writes.next(self.cancel) => {
                                confirmed = ack.context("写入远程文件失败")?;
                            }
                            data = rx.recv() => {
                                match data {
                                    Some(data) => {
                                        block = data;
                                        pos = 0;
                                    }
                                    None => eof = true,
                                }
                            }
                        }
                    }
                } else if !writes.pending.is_empty() {
                    confirmed = writes.next(self.cancel).await.context("写入远程文件失败")?;
                }
            }
            anyhow::ensure!(confirmed == self.total, "源文件已变化，传输未完成");
            Ok::<_, anyhow::Error>(())
        };
        let result = tokio::try_join!(read, write);
        if result.is_err() {
            transfer_cleanup(async {
                for request in writes.pending {
                    let _ = request.ack.await;
                }
            })
            .await;
        }
        result.map(|_| ())
    }
}
