//! A bounded in-memory pipe between the two private SFTP channels. Never
//! expose the SSH connections as listeners or open new ports on either host.
use super::*;
use futures_util::future::{maybe_done, BoxFuture, MaybeDone};
use tokio::time::Instant;

// Keep a short queue on a slow uplink. Fast paths can still use the full
// 32 x 128 KiB window. The source and target tune their windows independently.
pub(super) const MAX_WINDOW: usize = 32;
const INITIAL_WINDOW: usize = 4;
const MIN_WINDOW: usize = 2;
const PIPE_BLOCKS: usize = 2;

struct Pending<'a, T> {
    sent: Instant,
    deadline: Option<Instant>,
    reply: MaybeDone<BoxFuture<'a, Result<T>>>,
}

struct Window<'a, T> {
    pending: VecDeque<Pending<'a, T>>,
    limit: usize,
    cap: usize,
    sample: usize,
}

impl<'a, T: Unpin> Window<'a, T> {
    fn new(cap: usize) -> Self {
        Self {
            pending: VecDeque::with_capacity(cap),
            limit: INITIAL_WINDOW.min(cap),
            cap,
            sample: 0,
        }
    }

    fn full(&self) -> bool {
        self.pending.len() >= self.limit
    }

    async fn submit(&mut self, request: impl Future<Output = Result<T>> + Send + 'a) {
        let request: BoxFuture<'a, _> = Box::pin(request);
        let mut reply = maybe_done(request);
        // Dispatch once, in offset order. Never reissue an unacknowledged
        // write when a timer fires or another branch of select wins.
        let _ = futures_util::poll!(&mut reply);
        self.pending.push_back(Pending {
            sent: Instant::now(),
            deadline: None,
            reply,
        });
    }

    async fn next(&mut self, cancel: &CancellationToken) -> Result<T> {
        let front = self.pending.front_mut().expect("nonempty relay window");
        // Receiving more source data can interrupt this await. Keep the same
        // head deadline across select! calls so a dead writer cannot linger.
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
        // Change at most once per batch so a single delayed burst cannot
        // halve the window once for every individual reply in that burst.
        if self.sample == 0 {
            let age = request.sent.elapsed();
            if age >= Duration::from_secs(2) {
                self.limit = (self.limit / 2).max(MIN_WINDOW).min(self.cap);
            } else if age <= Duration::from_millis(500) {
                self.limit = (self.limit * 2).min(self.cap);
            }
            self.sample = self.pending.len();
        } else {
            self.sample -= 1;
        }
        Ok(value)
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
            window: Window::new(MAX_WINDOW),
        }
    }

    pub(super) async fn next(&mut self, cancel: &CancellationToken) -> Result<Option<Vec<u8>>> {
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
        if self.window.pending.is_empty() {
            return Ok(None);
        }
        let (offset, len, data) = self.window.next(cancel).await?;
        file.transport
            .finish_block(cancel, &file.handle, offset, len, data)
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
        let (tx, mut rx) = mpsc::channel(PIPE_BLOCKS);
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
        let mut writes = Window::new(MAX_WINDOW);
        let write = async {
            let mut sent = start;
            let mut confirmed = start;
            let mut last_emit = start;
            let mut last = Instant::now();
            let mut eof = false;
            let mut block = bytes::Bytes::new();
            while !eof || !writes.pending.is_empty() {
                // Continue collecting acknowledgements while waiting for
                // the source. The bounded channel propagates backpressure.
                if block.is_empty() && !eof && !writes.full() {
                    tokio::select! {
                        biased;
                        ack = writes.next(self.cancel), if !writes.pending.is_empty() => {
                            confirmed = ack.context("写入远程文件失败")?;
                        }
                        data = rx.recv() => {
                            match data {
                                Some(data) => block = data.into(),
                                None => eof = true,
                            }
                        }
                    }
                } else {
                    confirmed = writes.next(self.cancel).await.context("写入远程文件失败")?;
                }
                while !block.is_empty() && !writes.full() {
                    anyhow::ensure!(!self.cancel.is_cancelled(), "传输已取消");
                    // Move the read buffer straight into the write request for
                    // the usual case of equal or larger target block limits.
                    let data: Vec<u8> = block.split_to(block.len().min(chunk)).into();
                    let offset = sent;
                    sent += data.len() as u64;
                    let end = sent;
                    writes
                        .submit(async move {
                            target.session.write(handle, offset, data).await?;
                            Ok(end)
                        })
                        .await;
                }
                if confirmed > last_emit
                    && (confirmed - last_emit >= PROGRESS_EMIT_EVERY
                        || last.elapsed() >= PROGRESS_EMIT_INTERVAL)
                {
                    self.report(route, confirmed);
                    last_emit = confirmed;
                    last = Instant::now();
                }
            }
            anyhow::ensure!(confirmed == self.total, "源文件已变化，传输未完成");
            Ok::<_, anyhow::Error>(())
        };
        let result = tokio::try_join!(read, write);
        if result.is_err() {
            transfer_cleanup(async {
                for mut request in writes.pending {
                    (&mut request.reply).await;
                }
            })
            .await;
        }
        result.map(|_| ())
    }
}
