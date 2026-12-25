//! One endpoint runs its own OpenSSH sftp client over the other endpoint's
//! existing SSH port. Never send a private key. Only release a password for
//! an expressly authorized direction, or a write command after login succeeds.
use super::*;
use tokio::time::{timeout, timeout_at, Instant};

const PROBE: Duration = Duration::from_secs(10);
const SCRIPT: &str = include_str!("sftp_direct.sh");
const MAX_OUTPUT: usize = 64 * 1024;

#[path = "sftp_link.rs"]
mod link;
pub(in super::super) use link::Link;

#[derive(Debug, Clone, Copy)]
enum Unavailable {
    Unsupported,
    Signing,
    Network,
    Namespace,
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Login {
    Sign,
    Native,
    Password,
}

fn endpoint(peer: &Peer) -> Option<String> {
    fn name(s: &str) -> bool {
        !s.is_empty()
            && s.len() <= 255
            && !s.starts_with('-')
            && s.bytes()
                .all(|b| b.is_ascii_alphanumeric() || b"._-".contains(&b))
    }
    if !name(&peer.username) || peer.port == 0 {
        return None;
    }
    let host = if peer.host.parse::<std::net::Ipv6Addr>().is_ok() {
        format!("[{}]", peer.host)
    } else if name(&peer.host) {
        peer.host.clone()
    } else {
        return None;
    };
    Some(format!("{}@{host}", peer.username))
}

// Batch commands have their own parser including glob expansion and shell
// escapes. Do not send ambiguous names, embedded commands or overlong lines
// to it; raw SFTP handles those names without a command interpreter.
fn batch_paths(source: &str, target: &str) -> Option<String> {
    fn path(p: &str) -> Option<String> {
        if !p.starts_with('/')
            || p.chars().any(char::is_control)
            || p.contains(['\\', '*', '?', '[', ']', '{', '}'])
        {
            return None;
        }
        Some(format!("\"{}\"", p.replace('"', "\\\"")))
    }
    let paths = format!("{} {}", path(source)?, path(target)?);
    (paths.len() + "reput \n".len() < 2048).then_some(paths)
}

enum Event {
    Workspace(String),
    Password,
    Ready,
    Alive,
    Done,
    Skipped,
    Exit(u32),
}

enum Outcome {
    Done,
    Skipped,
    Interrupted,
}

struct Client {
    channel: russh::Channel<client::Msg>,
    line: Vec<u8>,
    error_line: Vec<u8>,
    pin_size: u64,
    received: usize,
}

impl Client {
    // Keep partial lines across progress ticks. Never log stdout/stderr, as the
    // native client may echo a path, account name or authentication diagnostic.
    async fn next(&mut self) -> Result<Event> {
        loop {
            match self.channel.wait().await {
                Some(ChannelMsg::Data { data }) => {
                    self.received += data.len();
                    anyhow::ensure!(self.received <= MAX_OUTPUT, "无效的直连进度");
                    for &byte in data.iter() {
                        if byte != b'\n' {
                            self.line.push(byte);
                            continue;
                        }
                        // Only one request can be outstanding. The next reply
                        // cannot arrive until its command has been written.
                        let event = match self.line.as_slice() {
                            b"PAGA_SFTP_READY" => Some(Event::Ready),
                            b"PAGA_SFTP_ALIVE" => Some(Event::Alive),
                            b"PAGA_SFTP_DONE" => Some(Event::Done),
                            b"PAGA_SFTP_SKIP" => Some(Event::Skipped),
                            _ => None,
                        };
                        if let Some(suffix) = self.line.strip_prefix(b"PAGA_SFTP_WORK ") {
                            if suffix.len() == 10 && suffix.iter().all(u8::is_ascii_alphanumeric) {
                                let path = format!(
                                    "/tmp/pagashell-sftp.{}",
                                    String::from_utf8_lossy(suffix)
                                );
                                self.line.clear();
                                return Ok(Event::Workspace(path));
                            }
                        }
                        self.line.clear();
                        if let Some(event) = event {
                            return Ok(event);
                        }
                    }
                }
                Some(ChannelMsg::ExtendedData { data, .. }) => {
                    self.received += data.len();
                    anyhow::ensure!(self.received <= MAX_OUTPUT, "无效的直连进度");
                    for &byte in data.iter() {
                        if byte == b'\n' {
                            let ask = self.error_line == b"PAGA_SFTP_ASK";
                            self.error_line.clear();
                            if ask {
                                return Ok(Event::Password);
                            }
                        } else {
                            self.error_line.push(byte);
                        }
                    }
                }
                Some(ChannelMsg::ExitStatus { exit_status }) => {
                    return Ok(Event::Exit(exit_status))
                }
                Some(ChannelMsg::Close | ChannelMsg::Failure | ChannelMsg::ExitSignal { .. })
                | None => {
                    anyhow::bail!("直连控制通道已断开")
                }
                _ => {}
            }
        }
    }

    async fn stop(&mut self) -> bool {
        // EOF wakes the remote guard, which terminates the sftp client. Wait
        // for the wrapper to reap it before releasing the task's target lock.
        let stopped = timeout(TRANSFER_CLEANUP_TIMEOUT, async {
            let _ = self.channel.eof().await;
            loop {
                match self.next().await {
                    Ok(Event::Exit(_)) => return true,
                    Ok(_) => continue,
                    Err(_) => return false,
                }
            }
        })
        .await
        .unwrap_or(false);
        let _ = timeout(SSH_CLEANUP_TIMEOUT, self.channel.close()).await;
        stopped
    }

    async fn login(
        &mut self,
        header: &str,
        initiator: u32,
        remote: &Peer,
        login: Login,
    ) -> std::result::Result<(), Unavailable> {
        use Unavailable::*;
        let script = SCRIPT.replace("\r\n", "\n").replace('\'', "'\\''");
        self.channel
            .exec(true, format!("exec sh -c '{script}'"))
            .await
            .map_err(|_| Unsupported)?;
        loop {
            match self.channel.wait().await {
                Some(ChannelMsg::WindowAdjusted { .. }) => continue,
                Some(ChannelMsg::Success) => break,
                _ => return Err(Unsupported),
            }
        }
        self.channel
            .data(header.as_bytes())
            .await
            .map_err(|_| Unsupported)?;
        let work = match self.next().await {
            Ok(Event::Workspace(work)) => work,
            _ => return Err(Unsupported),
        };
        // Validate a fresh pin through SFTP before enabling any credentials.
        // A matching size/mtime alone cannot establish the shell's root.
        let pin = format!("{work}/peer");
        let attrs = with_metadata_sftp(initiator, false, |sftp| async move {
            Ok(sftp.symlink_metadata(&pin).await?)
        })
        .await
        .map_err(|_| Namespace)?;
        if !attrs.file_type().is_file() || attrs.size != Some(self.pin_size) {
            return Err(Namespace);
        }
        match login {
            Login::Sign => {
                let signer = remote.signer.as_deref().ok_or(Signing)?;
                let mut socket = sftp_auth::Socket::open(initiator, &work)
                    .await
                    .ok_or(Signing)?;
                self.channel
                    .data(format!("{}\n", socket.path()).as_bytes())
                    .await
                    .map_err(|_| Network)?;
                // The signer lives only while waiting for READY. Dropping
                // this future on timeout or cancellation also revokes it.
                let login = self.ready(None);
                tokio::pin!(login);
                tokio::select! {
                    result = &mut login => result,
                    _ = socket.serve(signer, &remote.key, &remote.username) => login.await,
                }
            }
            Login::Native => {
                self.channel
                    .data(&b"native\n"[..])
                    .await
                    .map_err(|_| Network)?;
                self.ready(None).await
            }
            Login::Password => {
                let password = remote.password.as_ref().ok_or(Unsupported)?;
                self.channel
                    .data(&b"password\n"[..])
                    .await
                    .map_err(|_| Network)?;
                self.ready(Some(password)).await
            }
        }
    }

    async fn ready(&mut self, mut password: Option<&str>) -> std::result::Result<(), Unavailable> {
        use Unavailable::*;
        loop {
            match self.next().await {
                Ok(Event::Ready) => return Ok(()),
                Ok(Event::Password) => {
                    let secret = password.take().ok_or(Unsupported)?;
                    let message = zeroize::Zeroizing::new(format!(
                        "PAGA_SFTP_REPLY {}\n{secret}\n",
                        secret.len() + 1
                    ));
                    self.channel
                        .data(message.as_bytes())
                        .await
                        .map_err(|_| Network)?;
                }
                Ok(Event::Exit(125..=127)) => return Err(Unsupported),
                Ok(Event::Exit(_)) => return Err(Network),
                _ => return Err(Unsupported),
            }
        }
    }

    async fn ping(&mut self) -> bool {
        self.received = 0;
        self.channel.data(&b"PAGA_SFTP_PING\n"[..]).await.is_ok()
            && matches!(self.next().await, Ok(Event::Alive))
    }

    async fn copy(
        &mut self,
        job: &CopyJob<'_>,
        route: SftpCopyRoute,
        start: u64,
        request: &str,
    ) -> Result<Outcome> {
        job.report(route, start);
        // Start timing before releasing the batch. A fast server can already
        // be blocked on the first write when the first progress tick runs.
        let mut last = Instant::now();
        self.received = 0;
        transfer_io(job.cancel, self.channel.data(request.as_bytes()))
            .await
            .context("直连控制通道已断开")?;
        let period = Duration::from_millis(300);
        let mut tick = tokio::time::interval_at(last + period, period);
        tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
        let mut observed = start;
        loop {
            tokio::select! {
                biased;
                result = self.next() => match result? {
                    Event::Done => return Ok(Outcome::Done),
                    Event::Skipped => return Ok(Outcome::Skipped),
                    Event::Exit(_) => return Ok(Outcome::Interrupted),
                    _ => anyhow::bail!("无效的直连进度"),
                },
                _ = tick.tick() => {
                    let attrs = transfer_io(job.cancel, job.target.transport.session.fstat(&job.target.handle))
                        .await.context("读取目标文件信息失败")?.attrs;
                    if let Some(n) = attrs.size {
                        if n != observed {
                            last = Instant::now();
                            observed = n;
                            if n >= start && n < job.total {
                                job.report(route, n);
                            }
                        }
                    }
                    if last.elapsed() >= TRANSFER_IO_TIMEOUT * 3 {
                        anyhow::ensure!(self.stop().await, "直连控制通道超时");
                        return Ok(Outcome::Interrupted);
                    }
                }
            }
        }
    }
}

// Validate after waiting for the previous batch command. A file that has
// changed or disappeared must not invalidate a healthy shared client.
async fn checked_request(
    job: &CopyJob<'_>,
    route: SftpCopyRoute,
    offset: u64,
    paths: &str,
) -> Result<Option<String>> {
    async fn check(file: &File<'_>, cancel: &CancellationToken) -> Result<()> {
        let attrs = transfer_io(cancel, file.transport.session.lstat(file.path))
            .await
            .context("读取远程文件信息失败")?
            .attrs;
        anyhow::ensure!(
            attrs.file_type().is_file()
                && attrs.size == file.initial.size
                && file.initial.mtime.is_none_or(|t| attrs.mtime == Some(t)),
            "传输期间文件已变化，请重新发起传输"
        );
        Ok(())
    }
    let (local, verb) = if route == SftpCopyRoute::DirectPush {
        (job.source, "put")
    } else {
        (job.target, "get")
    };
    let prefix = if offset > 0 { "re" } else { "" };
    let line = format!("{prefix}{verb} {paths}\n");
    let (_, _, request) = tokio::try_join!(
        check(job.source, job.cancel),
        check(job.target, job.cancel),
        async { Ok::<_, anyhow::Error>(file_command(local, &line, job.cancel).await) }
    )?;
    anyhow::ensure!(!job.cancel.is_cancelled(), "传输已取消");
    Ok(request)
}

async fn file_command(
    file: &File<'_>,
    operation: &str,
    cancel: &CancellationToken,
) -> Option<String> {
    let session = &file.transport.session;
    let (meta, resolved) = tokio::try_join!(
        transfer_io(cancel, session.fstat(&file.handle)),
        transfer_io(cancel, session.realpath(file.path))
    )
    .ok()?;
    let [path] = resolved.files.as_slice() else {
        return None;
    };
    let canonical = &path.filename;
    if !canonical.starts_with('/') || canonical.chars().any(char::is_control) {
        return None;
    }
    Some(format!(
        "{}\n{canonical}\n{} {}\n{operation}",
        file.path, meta.attrs.size?, meta.attrs.mtime?
    ))
}

async fn prepare(
    initiator: u32,
    remote: &Peer,
) -> std::result::Result<(Client, String), Unavailable> {
    use Unavailable::*;
    let login = endpoint(remote).ok_or(Unsupported)?;
    let mut key = remote.key.clone();
    key.set_comment("");
    let public = key.to_openssh().map_err(|_| Unsupported)?;
    if public.chars().any(char::is_control) {
        return Err(Unsupported);
    }
    let header = format!("{login}\n{}\n{public}\n", remote.port);
    let channel = open_agent_channel(initiator)
        .await
        .map_err(|_| Unsupported)?;
    let client = Client {
        channel,
        line: Vec::new(),
        error_line: Vec::new(),
        pin_size: ("pagashell-peer \n".len() + public.len()) as u64,
        received: 0,
    };
    Ok((client, header))
}

async fn connect(
    initiator: u32,
    remote: &Peer,
    login: Login,
    cancel: &CancellationToken,
    deadline: Instant,
) -> std::result::Result<Client, Unavailable> {
    let (mut client, header) = cancel
        .run_until_cancelled(timeout_at(deadline, prepare(initiator, remote)))
        .await
        .and_then(|result| result.ok())
        .ok_or(Unavailable::Network)??;
    // Keep the channel outside the timed future. Even before authentication
    // succeeds the client may already be running and waiting on the network.
    match cancel
        .run_until_cancelled(timeout_at(
            deadline,
            client.login(&header, initiator, remote, login),
        ))
        .await
    {
        Some(Ok(Ok(()))) => Ok(client),
        Some(Ok(Err(reason))) => {
            if matches!(reason, Unavailable::Namespace | Unavailable::Signing) {
                client.stop().await;
            } else {
                let _ = timeout(SSH_CLEANUP_TIMEOUT, client.channel.close()).await;
            }
            Err(reason)
        }
        _ => {
            client.stop().await;
            Err(Unavailable::Network)
        }
    }
}

// A failed sftp batch can have issued multiple writes out of order. File size
// alone is not a safe resume position. Reopen for reading only after the client
// has exited and verify the complete prefix over the two pinned SFTP sessions.
async fn confirmed_prefix(job: &CopyJob<'_>, start: u64) -> Result<u64> {
    job.source.unchanged(job.cancel).await?;
    let file = job.target;
    let initial = transfer_io(job.cancel, file.transport.session.lstat(file.path))
        .await
        .context("读取目标文件信息失败")?
        .attrs;
    anyhow::ensure!(initial.file_type().is_file(), "目标路径不是普通文件");
    let size = initial.size.context("无法确认目标文件大小")?;
    if start == 0 && (size == 0 || !remote_changed(&file.initial, &initial)) {
        return Ok(0);
    }
    anyhow::ensure!(size >= start && size <= job.total, resume_mismatch());
    let session = &file.transport.session;
    let handle = transfer_io(
        job.cancel,
        session.open(file.path, OpenFlags::READ, FileAttributes::empty()),
    )
    .await
    .context("打开目标文件失败")?
    .handle;
    let target = File {
        transport: file.transport,
        path: file.path,
        handle,
        initial,
    };
    let check = CopyJob {
        target: &target,
        ..*job
    };
    let result = check.verify(size).await;
    transfer_cleanup(session.close(&target.handle)).await;
    result?;
    Ok(size)
}

pub(super) async fn attempt(
    job: &CopyJob<'_>,
    grant: Option<(u32, Box<Peer>)>,
    offset: u64,
) -> Result<(SftpCopyRoute, u64)> {
    use SftpCopyRoute::*;
    // The CLI truncates on a new transfer. Two SSH aliases or a shared
    // filesystem can point at one inode. Never truncate a possible alias.
    if offset == 0 && !remote_changed(&job.source.initial, &job.target.initial) {
        return Ok((RelayUnsupported, offset));
    }
    let source = job.source.transport.ssh_session.context("缺少 SSH 会话")?;
    let destination = job.target.transport.ssh_session.context("缺少 SSH 会话")?;
    let Some(paths) = batch_paths(job.source.path, job.target.path) else {
        return Ok((RelayUnsupported, offset));
    };
    let (link, selected) = Link::ready(source, destination, job.cancel).await?;
    let (route, outcome) = if matches!(selected, DirectPush | DirectPull) {
        (selected, link.execute(job, selected, offset, &paths).await?)
    } else if let Some((owner, peer)) = grant {
        // Password delegation is always one-shot and never populates the
        // reusable link, even after successful authentication.
        let (initiator, route) = if owner == destination {
            (source, DirectPush)
        } else {
            (destination, DirectPull)
        };
        let Ok(mut client) = connect(
            initiator,
            &peer,
            Login::Password,
            job.cancel,
            Instant::now() + PROBE,
        )
        .await
        else {
            anyhow::ensure!(!job.cancel.is_cancelled(), "传输已取消");
            return Ok((selected, offset));
        };
        drop(peer);
        let result = job
            .cancel
            .run_until_cancelled(async {
                let Some(request) = checked_request(job, route, offset, &paths).await? else {
                    return Ok(Outcome::Skipped);
                };
                client.copy(job, route, offset, &request).await
            })
            .await;
        if !matches!(result, Some(Ok(Outcome::Interrupted))) {
            client.stop().await;
        }
        (route, result.context("传输已取消")??)
    } else {
        return Ok((selected, offset));
    };
    match outcome {
        Outcome::Done => Ok((route, job.total)),
        Outcome::Skipped => Ok((RelayUnsupported, offset)),
        Outcome::Interrupted => Ok((RelayInterrupted, confirmed_prefix(job, offset).await?)),
    }
}
