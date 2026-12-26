//! Server-to-server copies share the existing SSH sessions, transfer cancellation
//! and progress stream. A direct path is optional. The fallback never uses a local file.
use super::*;

#[path = "sftp_direct.rs"]
mod direct;
pub(super) use direct::Link;

#[path = "sftp_relay.rs"]
pub(super) mod relay;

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

#[derive(Debug)]
struct UnconfirmedTarget;

impl std::error::Error for UnconfirmedTarget {}

impl std::fmt::Display for UnconfirmedTarget {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("目标端 SFTP 未确认关闭，请重试")
    }
}

impl SessionEntry {
    pub(super) fn check_write_target(&self, path: &str) -> Result<()> {
        anyhow::ensure!(
            !self.unconfirmed_copy_targets.contains(path),
            UnconfirmedTarget
        );
        Ok(())
    }
}

fn interrupted(error: &anyhow::Error) -> bool {
    error.is::<TransferTimeout>()
        || sftp_channel_failed(error)
        || error.to_string() == SSH_CONNECTION_CLOSED
}

// Do not turn a lost file channel into two lost SSH transports. In particular,
// a permission error, changed file, or an unconfirmed direct client exit must
// never become a retryable network error just because a host also went away.
pub(super) async fn copy_error(src: u32, dst: u32, error: anyhow::Error) -> anyhow::Error {
    let timeout = error.is::<TransferTimeout>()
        || matches!(error.downcast_ref::<SftpError>(), Some(SftpError::Timeout));
    if !interrupted(&error) {
        return error;
    }
    let alive = tokio::join!(ssh_session_is_alive(src), ssh_session_is_alive(dst));
    let reason = match alive {
        (false, false) => "两端 SSH 连接均已断开，请重试",
        (_, true) if error.is::<UnconfirmedTarget>() => return error,
        (false, true) => "源端 SSH 连接已断开，请重试",
        (true, false) => "目标端 SSH 连接已断开，请重试",
        _ if timeout => "SFTP 中转等待响应超时，请重试",
        _ => "SFTP 传输通道已中断，请重试",
    };
    error.context(reason)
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
        let src = &sessions.get(&src_id).context(SSH_CONNECTION_CLOSED)?.peer;
        let destination = sessions.get(&dst_id).context(SSH_CONNECTION_CLOSED)?;
        destination.check_write_target(dst_path)?;
        let dst = &destination.peer;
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
        TransferSftp::acquire(src_id, cancel),
        TransferSftp::acquire(dst_id, cancel),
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
    if result.is_ok() {
        tokio::join!(src.release(), dst.release());
    } else {
        let _ = src.session.close_session();
        let _ = dst.session.close_session();
    }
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

async fn lstat_retry_reused(
    sftp: &mut TransferSftp,
    path: &str,
    queue_deadline: u64,
    cancel: &CancellationToken,
) -> std::result::Result<FileAttributes, anyhow::Error> {
    let first = transfer_io(cancel, sftp.session.lstat(path)).await;
    match first {
        Ok(meta) => Ok(meta.attrs),
        Err(error) if sftp.reused && sftp_channel_failed(&error) => {
            let Some(id) = sftp.ssh_session else {
                return Err(error);
            };
            let _ = sftp.session.close_session();
            *sftp = TransferSftp::connect(id, cancel).await?;
            sftp.session.set_timeout(queue_deadline);
            Ok(transfer_io(cancel, sftp.session.lstat(path)).await?.attrs)
        }
        Err(error) => Err(error),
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
    // These are private channels. Window::next enforces 30 s without
    // head-of-queue progress. A queued reply may have up to MAX_WINDOW-1 older
    // requests ahead of it, each making progress within that interval.
    let queue_deadline = TRANSFER_STALL.as_secs() * relay::MAX_WINDOW as u64;
    src.session.set_timeout(queue_deadline);
    dst.session.set_timeout(queue_deadline);
    let (src_initial, before) = tokio::try_join!(
        async {
            let attrs = lstat_retry_reused(src, src_path, queue_deadline, cancel)
                .await
                .context("读取源文件信息失败")?;
            anyhow::ensure!(
                attrs.file_type().is_file(),
                "服务间仅支持复制普通文件和目录"
            );
            let total = attrs.size.context("无法确认源文件大小")?;
            Ok::<_, anyhow::Error>((attrs, total))
        },
        async {
            match lstat_retry_reused(dst, dst_path, queue_deadline, cancel).await {
                Ok(attrs) => {
                    anyhow::ensure!(attrs.file_type().is_file(), "目标路径不是普通文件");
                    Ok(Some(attrs))
                }
                Err(error) if is_missing_remote_file(&error) => Ok(None),
                Err(error) => Err(error).context("读取目标文件信息失败"),
            }
        }
    )?;
    let (initial, total) = src_initial;
    // Never truncate before reading the source. Different SSH services can
    // point at a shared filesystem or even at the same inode.
    let mut flags = OpenFlags::WRITE;
    if before.is_none() {
        flags |= OpenFlags::CREATE | OpenFlags::EXCLUDE;
    }
    if resume && before.is_some() {
        flags |= OpenFlags::READ;
    }
    let (src_open, dst_open) = tokio::join!(
        transfer_io(
            cancel,
            src.session
                .open(src_path, OpenFlags::READ, FileAttributes::empty()),
        ),
        transfer_io(
            cancel,
            dst.session.open(dst_path, flags, FileAttributes::empty())
        ),
    );
    let (src_handle, dst_handle) = match (src_open, dst_open) {
        (Ok(source), Ok(target)) => (source.handle, target.handle),
        (Err(error), Ok(target)) => {
            transfer_cleanup(async {
                let _ = dst.session.close(&target.handle).await;
                if before.is_none() {
                    let _ = dst.session.remove(dst_path).await;
                }
            })
            .await;
            return Err(error).context("打开源文件失败");
        }
        (Ok(source), Err(error)) => {
            transfer_cleanup(src.session.close(&source.handle)).await;
            return Err(error).context("打开目标文件失败");
        }
        (Err(error), Err(_)) => return Err(error).context("打开源文件失败"),
    };
    let source = File {
        handle: src_handle,
        transport: src,
        path: src_path,
        initial,
    };
    let dst_initial = match before {
        Some(attrs) => attrs,
        None => FileAttributes {
            size: Some(0),
            ..FileAttributes::empty()
        },
    };
    let target = File {
        transport: dst,
        handle: dst_handle,
        path: dst_path,
        initial: dst_initial,
    };
    let copy = CopyJob {
        source: &source,
        target: &target,
        total,
        cancel,
        progress,
    };
    let route = match copy.run(plan, resume).await {
        Err(error) => {
            let (closed, _) = tokio::join!(
                tokio::time::timeout(TRANSFER_CLEANUP_TIMEOUT, dst.session.close(&target.handle),),
                transfer_cleanup(src.session.close(&source.handle)),
            );
            // If the previous writer may still have pending requests, retire
            // this SSH transport before opening a new writer on the same file.
            if !matches!(closed, Ok(Ok(_))) {
                // Cancellation suppresses the error stream, so the next
                // task must also see this even when it uses a new ID.
                if let Some(id) = dst.ssh_session {
                    if let Some(session) = SESSIONS.lock().await.get_mut(&id) {
                        session.unconfirmed_copy_targets.insert(dst_path.to_owned());
                    }
                }
                if interrupted(&error) {
                    return Err(error.context(UnconfirmedTarget));
                }
            }
            return Err(error);
        }
        Ok(route) => {
            let (dst_close, src_close) = tokio::join!(
                transfer_io(cancel, dst.session.close(&target.handle)),
                transfer_io(cancel, src.session.close(&source.handle)),
            );
            if let Err(error) = dst_close {
                if interrupted(&error) {
                    if let Some(id) = dst.ssh_session {
                        if let Some(session) = SESSIONS.lock().await.get_mut(&id) {
                            session.unconfirmed_copy_targets.insert(dst_path.to_owned());
                        }
                    }
                    return Err(error.context(UnconfirmedTarget));
                }
                return Err(error).context("关闭远程文件失败");
            }
            src_close.context("关闭远程文件失败")?;
            route
        }
    };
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
        let check = |file: &'a File<'a>| {
            ResumeCheck::new(
                file.transport,
                self.cancel,
                &file.handle,
                file.path,
                &file.initial,
                self.progress,
            )
        };
        if !check(self.source)
            .verify_pair(check(self.target), offset)
            .await?
        {
            self.compare_prefix(offset, report).await?;
        }
        tokio::try_join!(
            self.source.unchanged(self.cancel),
            self.target.unchanged(self.cancel)
        )?;
        Ok(())
    }

    async fn compare_prefix(&self, offset: u64, report: impl Fn(u64)) -> Result<()> {
        // Only comparison requires equal blocks. A destination's small read
        // limit must not reduce the source's regular transfer window.
        let common = self
            .source
            .transport
            .read_len
            .min(self.target.transport.read_len);
        let mut source = relay::Reader::new(self.source, 0, offset, common);
        let mut target = relay::Reader::new(self.target, 0, offset, common);
        let mut checked = 0;
        let mut last = tokio::time::Instant::now();
        while checked < offset {
            let (a, b) = tokio::try_join!(source.next(self.cancel), target.next(self.cancel))?;
            let bytes = a.ok_or_else(resume_mismatch)?;
            anyhow::ensure!(b.as_ref() == Some(&bytes), resume_mismatch());
            checked += bytes.len() as u64;
            if last.elapsed() >= PROGRESS_EMIT_INTERVAL {
                report(checked);
                last = tokio::time::Instant::now();
            }
        }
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
        if size > self.total {
            self.source.unchanged(self.cancel).await?;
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
            anyhow::ensure!(
                self.target.stat(self.cancel).await?.size == Some(self.total),
                "目标文件大小不一致，传输未完成"
            );
        } else {
            let (_, target_meta) = tokio::try_join!(
                self.source.unchanged(self.cancel),
                self.target.stat(self.cancel),
            )?;
            anyhow::ensure!(
                target_meta.size == Some(self.total),
                "目标文件大小不一致，传输未完成"
            );
        }
        Ok(route)
    }
}
