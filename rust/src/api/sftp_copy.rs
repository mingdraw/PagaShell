//! Server-to-server copies share the existing SSH sessions, transfer cancellation
//! and progress stream. A direct path is optional. The fallback never uses a local file.
use super::*;

#[path = "sftp_direct.rs"]
mod direct;
pub(super) use direct::Link;

#[derive(Clone)]
pub(super) struct Peer {
    host: String,
    port: u16,
    username: String,
    key: PublicKey,
    signer: Option<Arc<sftp_auth::Identity>>,
    // Only populated on the transfer-local clone after explicit authorization.
    password: Option<zeroize::Zeroizing<String>>,
}

pub(super) enum Plan {
    Auto(Option<(u32, Box<Peer>)>),
    Relay(SftpCopyRoute),
}

impl Peer {
    pub(super) fn new(
        host: String,
        port: u16,
        username: String,
        key: PublicKey,
        signer: Option<sftp_auth::Identity>,
    ) -> Self {
        Self {
            host,
            port,
            username,
            key,
            signer: signer.map(Arc::new),
            password: None,
        }
    }
}

pub(super) async fn copy_between(
    (src_id, src_path): (u32, &str),
    (dst_id, dst_path): (u32, &str),
    resume: bool,
    relay_only: bool,
    password: Option<(u32, zeroize::Zeroizing<String>)>,
    cancel: &CancellationToken,
    progress: &(impl Fn(TransferProgress) + Sync),
) -> Result<()> {
    anyhow::ensure!(src_id != dst_id, "请选择另一台 SSH 服务");
    let plan = {
        let sessions = SESSIONS.lock().await;
        let peer = |id| {
            sessions
                .get(&id)
                .map(|s| &s.peer)
                .context(SSH_CONNECTION_CLOSED)
        };
        let (src, dst) = (peer(src_id)?, peer(dst_id)?);
        if src.key.key_data() == dst.key.key_data() && src_path == dst_path {
            anyhow::bail!("源文件与目标文件相同");
        }
        if relay_only {
            Plan::Relay(SftpCopyRoute::RelayManual)
        } else {
            Plan::Auto(password.and_then(|(owner, secret)| {
                let remote = if owner == src_id {
                    src
                } else if owner == dst_id {
                    dst
                } else {
                    return None;
                };
                if remote.signer.is_some()
                    || secret.is_empty()
                    || secret.len() > 1024
                    || secret.contains(['\0', '\n', '\r'])
                {
                    return None;
                }
                let mut peer = Box::new(remote.clone());
                peer.password = Some(secret);
                Some((owner, peer))
            }))
        }
    };
    let (mut src, mut dst) = tokio::try_join!(
        TransferSftp::connect(src_id, cancel),
        TransferSftp::connect(dst_id, cancel),
    )?;
    let result = transfer(
        (&mut src, src_path),
        (&mut dst, dst_path),
        plan,
        resume,
        cancel,
        progress,
    )
    .await;
    let _ = src.session.close_session();
    let _ = dst.session.close_session();
    result
}

struct File<'a> {
    transport: &'a TransferSftp,
    handle: SftpHandle,
    path: &'a str,
    initial: FileAttributes,
}

impl File<'_> {
    async fn stat(&self, cancel: &CancellationToken) -> Result<FileAttributes> {
        Ok(transfer_io(cancel, self.transport.session.stat(self.path))
            .await
            .context("读取远程文件信息失败")?
            .attrs)
    }

    async fn unchanged(&self, cancel: &CancellationToken) -> Result<()> {
        anyhow::ensure!(
            !remote_changed(&self.initial, &self.stat(cancel).await?),
            "传输期间文件已变化，请重新发起传输"
        );
        Ok(())
    }
}

pub(super) async fn transfer(
    (src, src_path): (&mut TransferSftp, &str),
    (dst, dst_path): (&mut TransferSftp, &str),
    plan: Plan,
    resume: bool,
    cancel: &CancellationToken,
    progress: &(impl Fn(TransferProgress) + Sync),
) -> Result<()> {
    // Two equal block sizes make a full prefix comparison independent of the
    // peers' advertised limits and of short reads on either side.
    let common = src.read_len.min(dst.read_len);
    src.read_len = common;
    dst.read_len = common;
    let initial = transfer_io(cancel, src.session.lstat(src_path))
        .await
        .context("读取源文件信息失败")?
        .attrs;
    anyhow::ensure!(
        initial.file_type().is_file(),
        "服务间仅支持复制普通文件和目录"
    );
    let total = initial.size.context("无法确认源文件大小")?;
    let source = File {
        handle: transfer_io(
            cancel,
            src.session
                .open(src_path, OpenFlags::READ, FileAttributes::empty()),
        )
        .await
        .context("打开源文件失败")?
        .handle,
        transport: src,
        path: src_path,
        initial,
    };
    let result = async {
        let before = match transfer_io(cancel, dst.session.lstat(dst_path)).await {
            Ok(meta) => {
                anyhow::ensure!(meta.attrs.file_type().is_file(), "目标路径不是普通文件");
                Some(meta.attrs)
            }
            Err(error) if is_missing_remote_file(&error) => None,
            Err(error) => return Err(error).context("读取目标文件信息失败"),
        };
        // Never truncate before reading the source. Different SSH services can
        // point at a shared filesystem or even at the same inode.
        let mut flags = OpenFlags::WRITE;
        if before.is_none() {
            flags |= OpenFlags::CREATE | OpenFlags::EXCLUDE;
        }
        if resume && before.is_some() {
            flags |= OpenFlags::READ;
        }
        let handle = transfer_io(
            cancel,
            dst.session.open(dst_path, flags, FileAttributes::empty()),
        )
        .await
        .context("打开目标文件失败")?
        .handle;
        let initial = match before {
            Some(attrs) => attrs,
            None => FileAttributes {
                size: Some(0),
                ..FileAttributes::empty()
            },
        };
        let target = File {
            transport: dst,
            handle,
            path: dst_path,
            initial,
        };
        let copy = CopyJob {
            source: &source,
            target: &target,
            total,
            cancel,
            progress,
        };
        let result = copy.run(plan, resume).await;
        if result.is_err() {
            transfer_cleanup(dst.session.close(&target.handle)).await;
        } else {
            transfer_io(cancel, dst.session.close(&target.handle))
                .await
                .context("关闭远程文件失败")?;
        }
        result
    }
    .await;
    let route = match result {
        Ok(route) => route,
        Err(error) => {
            transfer_cleanup(src.session.close(&source.handle)).await;
            return Err(error);
        }
    };
    transfer_io(cancel, src.session.close(&source.handle))
        .await
        .context("关闭远程文件失败")?;
    progress(TransferProgress {
        route,
        transferred: total,
        total,
        verifying: false,
        completed: true,
    });
    Ok(())
}

struct CopyJob<'a> {
    source: &'a File<'a>,
    target: &'a File<'a>,
    total: u64,
    cancel: &'a CancellationToken,
    progress: &'a (dyn Fn(TransferProgress) + Sync),
}

impl<'a> CopyJob<'a> {
    fn report(&self, route: SftpCopyRoute, transferred: u64) {
        (self.progress)(TransferProgress {
            route: Some(route),
            transferred,
            total: self.total,
            verifying: false,
            completed: false,
        });
    }

    async fn verify(&self, offset: u64) -> Result<()> {
        anyhow::ensure!(offset <= self.total, resume_mismatch());
        if offset == 0 {
            return Ok(());
        }
        let report = |transferred| {
            (self.progress)(TransferProgress {
                route: None,
                transferred,
                total: offset,
                verifying: true,
                completed: false,
            })
        };
        report(0);
        let reads = |file: &'a File<'a>| {
            file.transport.read_range(
                self.cancel,
                &file.handle,
                0,
                offset,
                TRANSFER_MAX_CONCURRENT_READS,
            )
        };
        let source = reads(self.source);
        let target = reads(self.target);
        tokio::pin!(source, target);
        let mut checked = 0;
        let mut last = tokio::time::Instant::now();
        while checked < offset {
            let (a, b) = tokio::try_join!(source.try_next(), target.try_next())?;
            let bytes = a.ok_or_else(resume_mismatch)?;
            anyhow::ensure!(b.as_ref() == Some(&bytes), resume_mismatch());
            checked += bytes.len() as u64;
            if last.elapsed() >= PROGRESS_EMIT_INTERVAL {
                report(checked);
                last = tokio::time::Instant::now();
            }
        }
        tokio::try_join!(
            self.source.unchanged(self.cancel),
            self.target.unchanged(self.cancel)
        )?;
        Ok(())
    }

    async fn run(&self, plan: Plan, resume: bool) -> Result<Option<SftpCopyRoute>> {
        let size = self.target.initial.size.context("无法确认目标文件大小")?;
        let mut offset = if resume { size } else { 0 };
        self.verify(offset).await?;
        let mut route = None;
        if offset < self.total {
            let (selected, written) = match plan {
                Plan::Auto(grant) => direct::attempt(self, grant, offset).await?,
                Plan::Relay(route) => (route, offset),
            };
            route = Some(selected);
            offset = written;
            if offset < self.total {
                self.report(selected, offset);
                self.relay(offset, selected).await?;
            }
        }
        self.source.unchanged(self.cancel).await?;
        if size > self.total {
            transfer_io(
                self.cancel,
                self.target.transport.session.fsetstat(
                    &self.target.handle,
                    FileAttributes {
                        size: Some(self.total),
                        ..FileAttributes::empty()
                    },
                ),
            )
            .await
            .context("截断目标文件失败")?;
        }
        anyhow::ensure!(
            self.target.stat(self.cancel).await?.size == Some(self.total),
            "目标文件大小不一致，传输未完成"
        );
        Ok(route)
    }

    async fn relay(&self, mut offset: u64, route: SftpCopyRoute) -> Result<()> {
        let target = self.target.transport;
        let handle = &self.target.handle;
        let chunk = target.write_len.min(
            target
                .packet_len
                .saturating_sub(25 + handle.as_bytes().len() as u64),
        ) as usize;
        anyhow::ensure!(chunk > 0, "SFTP 子系统数据包限制过小");
        let reads = self.source.transport.read_range(
            self.cancel,
            &self.source.handle,
            offset,
            self.total,
            TRANSFER_MAX_CONCURRENT_READS,
        );
        tokio::pin!(reads);
        let mut pending = VecDeque::with_capacity(TRANSFER_MAX_CONCURRENT_WRITES);
        let result: Result<()> = async {
            let mut last_emit = offset;
            let mut last = tokio::time::Instant::now();
            while let Some(block) = reads.try_next().await.context("读取源文件失败")? {
                for data in block.chunks(chunk) {
                    if pending.len() == TRANSFER_MAX_CONCURRENT_WRITES {
                        wait_for_write(self.cancel, &mut pending).await?;
                    }
                    anyhow::ensure!(!self.cancel.is_cancelled(), "传输已取消");
                    let mut write = Box::pin(target.session.write(handle, offset, data.to_vec()));
                    match futures_util::poll!(&mut write) {
                        std::task::Poll::Ready(result) => {
                            result.context("写入远程文件失败")?;
                        }
                        std::task::Poll::Pending => pending.push_back(write),
                    }
                    offset += data.len() as u64;
                }
                if offset - last_emit >= PROGRESS_EMIT_EVERY
                    || last.elapsed() >= PROGRESS_EMIT_INTERVAL
                {
                    self.report(route, offset);
                    last_emit = offset;
                    last = tokio::time::Instant::now();
                }
            }
            while !pending.is_empty() {
                wait_for_write(self.cancel, &mut pending).await?;
            }
            anyhow::ensure!(offset == self.total, "源文件已变化，传输未完成");
            Ok(())
        }
        .await;
        if result.is_err() {
            transfer_cleanup(async {
                for write in pending {
                    let _ = write.await;
                }
            })
            .await;
        }
        result
    }
}
