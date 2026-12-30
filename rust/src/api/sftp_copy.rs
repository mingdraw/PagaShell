//! Server-to-server copies share the existing SSH sessions, transfer cancellation
//! and progress stream. A direct path is optional. The fallback never uses a local file.
use super::*;

#[path = "sftp_direct.rs"]
mod direct;
pub(super) use direct::Link;

#[path = "sftp_relay.rs"]
pub(super) mod relay;

#[path = "sftp_publish.rs"]
mod publish;

#[derive(Clone)]
pub(super) struct Peer {
    host: String,
    port: u16,
    paga_link_profile: Option<String>,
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

// Keep only public endpoint identity, never a session, password or signer.
#[derive(PartialEq)]
struct Endpoint {
    host: String,
    port: u16,
    paga_link_profile: Option<String>,
    username: String,
    key: PublicKey,
    path: String,
}

impl Endpoint {
    fn new(peer: &Peer, path: &str) -> Self {
        Self {
            host: peer.host.clone(),
            port: peer.port,
            paga_link_profile: peer.paga_link_profile.clone(),
            username: peer.username.clone(),
            key: peer.key.clone(),
            path: path.to_owned(),
        }
    }
}

#[flutter_rust_bridge::frb(ignore)]
#[derive(Default)]
pub(super) struct Recovery {
    endpoints: Option<(Endpoint, Endpoint)>,
    publish: Option<publish::Publication>,
    partial: Option<PartialRelay>,
    unopened: bool,
    retries: u8,
}

// A pre-existing file is not truncated until the copy succeeds. Its length can
// include an old suffix, or a later WRITE can have reached disk before a hole.
struct PartialRelay {
    source: FileAttributes,
    target: FileAttributes,
    closed_target: Option<FileAttributes>,
    route: SftpCopyRoute,
    confirmed: u64,
    submitted: u64,
}

impl PartialRelay {
    fn validate(&self, source: &FileAttributes, target: Option<&FileAttributes>) -> Result<()> {
        anyhow::ensure!(
            !remote_changed(&self.source, source),
            "传输期间文件已变化，请重新发起传输"
        );
        let target = target.ok_or_else(resume_mismatch)?;
        if let Some(closed) = &self.closed_target {
            anyhow::ensure!(!remote_changed(closed, target), resume_mismatch());
        }
        let size = target.size.ok_or_else(resume_mismatch)?;
        let original = self.target.size.ok_or_else(resume_mismatch)?;
        // A disconnect can also lose the acknowledgement for the final truncate.
        let truncated = Some(self.confirmed) == source.size && size == self.confirmed;
        anyhow::ensure!(
            truncated
                || (original.max(self.confirmed)..=original.max(self.submitted)).contains(&size),
            resume_mismatch()
        );
        if self.submitted == 0 && original != 0 {
            anyhow::ensure!(!remote_changed(&self.target, target), resume_mismatch());
        }
        Ok(())
    }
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
        || matches!(
            error.downcast_ref::<russh::Error>(),
            Some(russh::Error::ChannelOpenFailure(
                russh::ChannelOpenFailure::ResourceShortage
            ))
        )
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
        paga_link_profile: Option<String>,
    ) -> Self {
        Self {
            host,
            port,
            paga_link_profile,
            username,
            key,
            signer: signer.map(Arc::new),
            password: None,
        }
    }
}

#[allow(clippy::too_many_arguments)]
pub(super) async fn copy_between(
    (src_id, src_path): (u32, &str),
    (dst_id, dst_path): (u32, &str),
    resume: bool,
    relay_only: bool,
    password: Option<(u32, zeroize::Zeroizing<String>)>,
    checkpoint: Option<&SftpCopyCheckpoint>,
    cancel: &CancellationToken,
    progress: &(impl Fn(TransferProgress) + Sync),
) -> Result<()> {
    anyhow::ensure!(src_id != dst_id, "请选择另一台 SSH 服务");
    let local = SftpCopyCheckpoint {
        state: Mutex::default(),
        publish_replace: None,
    };
    let checkpoint = checkpoint.unwrap_or(&local);
    let mut recovery = checkpoint
        .state
        .try_lock()
        .map_err(|_| anyhow!("传输未完成，请检查连接后重试"))?;
    if let Some(publish) = &recovery.publish {
        // A staged checkpoint is single-use even if the consumer loses the
        // final progress event after a successful RENAME.
        anyhow::ensure!(resume && !publish.attempted, "请核对目标文件后重新发起传输");
    }
    if !resume {
        *recovery = Recovery::default();
    }
    if let Some(replace) = checkpoint.publish_replace {
        anyhow::ensure!(
            relay_only && password.is_none(),
            "PagaLink 文件会话不支持服务器间直连"
        );
        if recovery.publish.is_none() {
            recovery.publish = Some(publish::Publication::new(dst_path, replace)?);
        }
    }
    let plan = {
        let sessions = SESSIONS.lock().await;
        let (Some(Connection::Ready(source)), Some(Connection::Ready(destination))) =
            (sessions.get(&src_id), sessions.get(&dst_id))
        else {
            anyhow::bail!(SSH_CONNECTION_CLOSED);
        };
        let src = &source.peer;
        destination.check_write_target(dst_path)?;
        if let Some(publish) = &recovery.publish {
            destination.check_write_target(&publish.temp)?;
        }
        let dst = &destination.peer;
        if src.paga_link_profile.is_some() || dst.paga_link_profile.is_some() {
            anyhow::ensure!(
                relay_only && password.is_none(),
                "PagaLink 文件会话不支持服务器间直连"
            );
        }
        if src.key.key_data() == dst.key.key_data() && src_path == dst_path {
            anyhow::bail!("源文件与目标文件相同");
        }
        let endpoints = (Endpoint::new(src, src_path), Endpoint::new(dst, dst_path));
        if let Some(previous) = &recovery.endpoints {
            anyhow::ensure!(previous == &endpoints, resume_mismatch());
            recovery.retries = recovery.retries.saturating_add(1);
        } else {
            recovery.endpoints = Some(endpoints);
            // A server at its SSH channel limit may reject the request before
            // any file is opened. Keep the original, explicit overwrite intent.
            recovery.unopened = !resume;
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
        resume && !recovery.unopened,
        &mut recovery,
        cancel,
        progress,
    )
    .await;
    if result.is_ok() {
        if recovery.publish.is_none() {
            *recovery = Recovery::default();
        }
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
    recovery: &mut Recovery,
    cancel: &CancellationToken,
    progress: &(impl Fn(TransferProgress) + Sync),
) -> Result<()> {
    // These are private channels. Window::next enforces 30 s without
    // head-of-queue progress. A queued reply may have up to MAX_WINDOW-1 older
    // requests ahead of it, each making progress within that interval.
    let queue_deadline = relay::QUEUE_DEADLINE;
    src.session.set_timeout(queue_deadline);
    dst.session.set_timeout(queue_deadline);
    let final_path = dst_path;
    let dst_path = recovery
        .publish
        .as_ref()
        .map_or(dst_path, |p| p.temp.as_str());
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
    if let Some(publish) = &recovery.publish {
        // A pre-existing random name without our in-memory checkpoint is
        // never ours to overwrite, including after an ambiguous OPEN.
        anyhow::ensure!(
            before.is_none() || recovery.partial.is_some(),
            resume_mismatch()
        );
        publish.check(dst, final_path, cancel).await?;
    }
    if let Some(partial) = &recovery.partial {
        partial.validate(&initial, before.as_ref())?;
    }
    // Never truncate before reading the source. Different SSH services can
    // point at a shared filesystem or even at the same inode.
    let mut flags = OpenFlags::WRITE;
    if before.is_none() {
        flags |= OpenFlags::CREATE | OpenFlags::EXCLUDE;
    }
    if resume && before.is_some() {
        flags |= OpenFlags::READ;
    }
    let mut create_attrs = FileAttributes::empty();
    if recovery.publish.is_some() && before.is_none() {
        create_attrs.permissions = Some(0o600);
    }
    let (src_open, dst_open) = tokio::join!(
        transfer_io(
            cancel,
            src.session
                .open(src_path, OpenFlags::READ, FileAttributes::empty()),
        ),
        transfer_io(cancel, dst.session.open(dst_path, flags, create_attrs)),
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
    recovery.unopened = false;
    let copy = CopyJob {
        source: &source,
        target: &target,
        total,
        retries: recovery.retries,
        cancel,
        progress,
    };
    let result = copy
        .run(
            plan,
            resume,
            &mut recovery.partial,
            recovery.publish.as_ref(),
        )
        .await;
    let (route, written) = match result {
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
                mark_unconfirmed(dst.ssh_session, dst_path).await;
                if interrupted(&error) {
                    return Err(error.context(UnconfirmedTarget));
                }
            } else if interrupted(&error) && !cancel.is_cancelled() {
                // If only the source went away, pin the target as it was after
                // CLOSE. Never replace this snapshot on a failed verification.
                if let Some(partial) = recovery
                    .partial
                    .as_mut()
                    .filter(|p| p.closed_target.is_none())
                {
                    if let Ok(Ok(meta)) =
                        tokio::time::timeout(TRANSFER_CLEANUP_TIMEOUT, dst.session.lstat(dst_path))
                            .await
                    {
                        partial.closed_target = Some(meta.attrs);
                    }
                }
            }
            return Err(error);
        }
        Ok(verified) => {
            let (dst_close, src_close) = tokio::join!(
                transfer_io(cancel, dst.session.close(&target.handle)),
                transfer_io(cancel, src.session.close(&source.handle)),
            );
            if let Err(error) = dst_close {
                if interrupted(&error) {
                    mark_unconfirmed(dst.ssh_session, dst_path).await;
                    return Err(error.context(UnconfirmedTarget));
                }
                return Err(error).context("关闭远程文件失败");
            }
            src_close.context("关闭远程文件失败")?;
            verified
        }
    };
    if let Some(publish) = &mut recovery.publish {
        let written = written.ok_or_else(resume_mismatch)?;
        publish.finish(dst, final_path, &written, cancel).await?;
    }
    progress(TransferProgress {
        route,
        transferred: total,
        total,
        verifying: false,
        completed: true,
    });
    Ok(())
}

async fn mark_unconfirmed(session: Option<u32>, path: &str) {
    if let Some(id) = session {
        session_data(id, |entry| {
            entry.unconfirmed_copy_targets.insert(path.to_owned())
        })
        .await;
    }
}

struct CopyJob<'a> {
    source: &'a File<'a>,
    target: &'a File<'a>,
    total: u64,
    retries: u8,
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
        self.verify_relay(offset, offset).await.map(|_| ())
    }

    // Only the bytes beyond the contiguous ACK boundary may be repaired.
    // Reuse matching in-flight bytes, but never look past the last issued WRITE.
    async fn verify_relay(&self, confirmed: u64, offset: u64) -> Result<u64> {
        anyhow::ensure!(confirmed <= offset, resume_mismatch());
        anyhow::ensure!(offset <= self.total, resume_mismatch());
        if offset == 0 {
            return Ok(0);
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
        let hashed = check(self.source)
            .verify_pair(check(self.target), confirmed)
            .await?;
        let start = if hashed { confirmed } else { 0 };
        let matched = self
            .compare_prefix(start, confirmed, offset, report)
            .await?;
        tokio::try_join!(
            self.source.unchanged(self.cancel),
            self.target.unchanged(self.cancel)
        )?;
        Ok(matched)
    }

    async fn compare_prefix(
        &self,
        start: u64,
        confirmed: u64,
        offset: u64,
        report: impl Fn(u64),
    ) -> Result<u64> {
        if start == offset {
            return Ok(offset);
        }
        // Only comparison requires equal blocks. A destination's small read
        // limit must not reduce the source's regular transfer window.
        let common = self
            .source
            .transport
            .read_len
            .min(self.target.transport.read_len);
        let mut source = relay::Reader::copy(self.source, start, offset, common, self.retries);
        let mut target = relay::Reader::copy(self.target, start, offset, common, self.retries);
        let mut checked = start;
        let mut last = tokio::time::Instant::now();
        while checked < offset {
            let (a, b) = tokio::try_join!(source.next(self.cancel), target.next(self.cancel))?;
            let bytes = a.ok_or_else(resume_mismatch)?;
            let other = b.ok_or_else(resume_mismatch)?;
            anyhow::ensure!(bytes.len() == other.len(), resume_mismatch());
            if bytes != other {
                let matched =
                    checked + bytes.iter().zip(&other).take_while(|(a, b)| a == b).count() as u64;
                anyhow::ensure!(matched >= confirmed, resume_mismatch());
                return Ok(matched);
            }
            checked += bytes.len() as u64;
            if last.elapsed() >= PROGRESS_EMIT_INTERVAL {
                report(checked);
                last = tokio::time::Instant::now();
            }
        }
        Ok(checked)
    }

    async fn run(
        &self,
        plan: Plan,
        resume: bool,
        partial: &mut Option<PartialRelay>,
        publish: Option<&publish::Publication>,
    ) -> Result<(Option<SftpCopyRoute>, Option<FileAttributes>)> {
        let size = self.target.initial.size.context("无法确认目标文件大小")?;
        if let Some(staged) = publish {
            anyhow::ensure!(size <= self.total, resume_mismatch());
            staged.opened(self.target, self.cancel).await?;
        }
        let (plan, mut offset) = if let Some(previous) = partial.as_ref() {
            let verified = self
                .verify_relay(previous.confirmed, size.min(previous.submitted))
                .await?;
            // The native SFTP client's reput would resume at the old EOF.
            (Plan::Relay(previous.route), verified)
        } else {
            let offset = if resume { size } else { 0 };
            self.verify(offset).await?;
            (plan, offset)
        };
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
                let state = partial.get_or_insert_with(|| PartialRelay {
                    source: self.source.initial.clone(),
                    target: self.target.initial.clone(),
                    closed_target: None,
                    route: selected,
                    confirmed: offset,
                    submitted: offset,
                });
                state.closed_target = None;
                self.relay(offset, state).await?;
            }
        }
        if let Some(staged) = publish {
            // Verify the actual handle in parallel with the source instead
            // of adding a second sequential path lookup over the VPN.
            let (_, written) = tokio::try_join!(
                self.source.unchanged(self.cancel),
                staged.verified(self.target, self.total, self.cancel),
            )?;
            return Ok((route, Some(written)));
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
        Ok((route, None))
    }
}
