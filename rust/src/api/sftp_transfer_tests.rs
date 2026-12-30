//! 使用真实 SFTP 编解码和内存通道核验分块、限额及写入确认。
//! 延迟测试是可重复的协议等待模拟，不代表真实 SSH/磁盘吞吐。

use super::*;
use russh_sftp::protocol::{
    Attrs, Data, ExtendedReply, FileAttributes, Handle, OpenFlags, Packet, Status, StatusCode,
    Version,
};
use std::sync::atomic::{AtomicBool, AtomicUsize};
use std::sync::Mutex as StdMutex;

#[path = "sftp_copy_tests.rs"]
mod sftp_copy_tests;

#[derive(Clone, Copy, PartialEq, Eq, Default)]
enum PublishCase {
    #[default]
    Regular,
    SharedMode,
    LooseTemp,
    ChangedTemp,
    ChangedFinal,
    LostReply,
}

#[derive(Clone, Default)]
struct Options {
    reject_channel_once: Option<russh::ChannelOpenFailure>,
    delay: Duration,
    openssh_limits: bool,
    hash_path: Option<String>,
    limited: bool,
    fail_write: bool,
    fail_write_flag: Option<Arc<AtomicBool>>,
    fail_close: bool,
    fail_open: bool,
    file_missing: bool,
    omit_size: bool,
    fail_read_after: Option<usize>,
    short_read: Option<usize>,
    fail_write_after: Option<usize>,
    lost_write_at: Option<usize>,
    read_gate: Option<Arc<Notify>>,
    change_on_stat: Option<usize>,
    // Separate the staged bytes from the final name for publication tests.
    publish_replace: Option<bool>,
    publish_case: PublishCase,
    no_posix_rename: bool,
    fail_publish: bool,
    write_gate: Option<Arc<Notify>>,
    write_started: Option<Arc<Notify>>,
}

#[derive(Default)]
struct FileState {
    bytes: StdMutex<Vec<u8>>,
    read_bytes: AtomicUsize,
    reads: AtomicUsize,
    writes: AtomicUsize,
    max_read: AtomicUsize,
    max_write: AtomicUsize,
    closes: AtomicUsize,
    publications: AtomicUsize,
    mode: AtomicUsize,
    removes: AtomicUsize,
    exists: AtomicBool,
    write_offsets: StdMutex<Vec<u64>>,
    stats: AtomicUsize,
    change_on_stat: Option<usize>,
}

#[derive(Clone)]
struct FileServer {
    state: Arc<FileState>,
    options: Options,
}

// SFTP handles are opaque bytes and may contain NUL and non-UTF-8 data.
const FILE_HANDLE: &[u8] = &[0xff, 0, b'f'];

fn ok_status(id: u32) -> Status {
    Status {
        id,
        status_code: StatusCode::Ok,
        error_message: String::new(),
        language_tag: String::new(),
    }
}

impl russh_sftp::server::Handler for FileServer {
    type Error = StatusCode;

    fn unimplemented(&self) -> Self::Error {
        StatusCode::OpUnsupported
    }

    async fn init(&mut self, _: u32, _: HashMap<String, String>) -> Result<Version, Self::Error> {
        let mut version = Version::new();
        if self.options.limited || self.options.openssh_limits {
            version
                .extensions
                .insert("limits@openssh.com".into(), "1".into());
        }
        if self.options.publish_replace.is_some() && !self.options.no_posix_rename {
            version
                .extensions
                .insert("posix-rename@openssh.com".into(), "1".into());
        }
        Ok(version)
    }

    async fn extended(
        &mut self,
        id: u32,
        request: String,
        data: Vec<u8>,
    ) -> Result<Packet, Self::Error> {
        if request == "posix-rename@openssh.com" {
            assert_eq!(self.options.publish_replace, Some(true));
            assert!(data.ends_with(b"/target"));
            assert!(self.state.closes.load(Ordering::Relaxed) > 0);
            if self.options.publish_case == PublishCase::SharedMode {
                assert_eq!(self.state.mode.load(Ordering::Relaxed), 0o640);
            }
            self.state.publications.fetch_add(1, Ordering::Relaxed);
            return Ok(ok_status(id).into());
        }
        if request != "limits@openssh.com" {
            return Err(StatusCode::OpUnsupported);
        }
        let limits = if self.options.openssh_limits {
            [262144_u64, 261120, 261120, 64]
        } else {
            [32768_u64, 8192, 4096, 16]
        };
        Ok(ExtendedReply {
            id,
            data: limits.into_iter().flat_map(u64::to_be_bytes).collect(),
        }
        .into())
    }

    async fn open(
        &mut self,
        id: u32,
        path: String,
        flags: OpenFlags,
        attrs: FileAttributes,
    ) -> Result<Handle, Self::Error> {
        if self.options.publish_replace.is_some() {
            assert!(path.starts_with("/.pagashell-") && path.ends_with(".part"));
            if flags.contains(OpenFlags::CREATE) {
                assert!(flags.contains(OpenFlags::EXCLUDE));
                assert_eq!(attrs.permissions, Some(0o600));
                self.state.mode.store(
                    if self.options.publish_case == PublishCase::LooseTemp {
                        0o644
                    } else {
                        0o600
                    },
                    Ordering::Relaxed,
                );
            }
        }
        if self.options.fail_open {
            return Err(StatusCode::PermissionDenied);
        }
        if !self.state.exists.load(Ordering::Relaxed) && !flags.contains(OpenFlags::CREATE) {
            return Err(StatusCode::NoSuchFile);
        }
        if self.state.exists.load(Ordering::Relaxed)
            && flags.contains(OpenFlags::CREATE | OpenFlags::EXCLUDE)
        {
            return Err(StatusCode::Failure);
        }
        if flags.contains(OpenFlags::CREATE) {
            self.state.exists.store(true, Ordering::Relaxed);
        }
        if flags.contains(OpenFlags::TRUNCATE) {
            self.state.bytes.lock().unwrap().clear();
        }
        Ok(Handle {
            id,
            handle: FILE_HANDLE.into(),
        })
    }

    async fn read(
        &mut self,
        id: u32,
        handle: SftpHandle,
        offset: u64,
        len: u32,
    ) -> Result<Data, Self::Error> {
        assert_eq!(handle.as_bytes(), FILE_HANDLE);
        self.state.reads.fetch_add(1, Ordering::Relaxed);
        if let Some(gate) = self.options.read_gate.take() {
            gate.notified().await;
        }
        if self
            .options
            .fail_read_after
            .is_some_and(|limit| offset as usize >= limit)
        {
            return Err(StatusCode::Failure);
        }
        self.state
            .max_read
            .fetch_max(len as usize, Ordering::Relaxed);
        if self.options.limited && len > 8192 {
            return Err(StatusCode::BadMessage);
        }
        if !self.options.delay.is_zero() {
            tokio::time::sleep(self.options.delay).await;
        }
        let bytes = self.state.bytes.lock().unwrap();
        let offset = offset as usize;
        if offset >= bytes.len() {
            return Err(StatusCode::Eof);
        }
        let len = (len as usize).min(self.options.short_read.unwrap_or(usize::MAX));
        let end = (offset + len).min(bytes.len());
        self.state
            .read_bytes
            .fetch_add(end - offset, Ordering::Relaxed);
        Ok(Data {
            id,
            data: bytes[offset..end].to_vec(),
        })
    }

    async fn write(
        &mut self,
        id: u32,
        handle: SftpHandle,
        offset: u64,
        data: Vec<u8>,
    ) -> Result<Status, Self::Error> {
        assert_eq!(handle.as_bytes(), FILE_HANDLE);
        if let Some(started) = self.options.write_started.take() {
            started.notify_one();
        }
        if let Some(gate) = self.options.write_gate.take() {
            gate.notified().await;
        }
        self.state.writes.fetch_add(1, Ordering::Relaxed);
        self.state.write_offsets.lock().unwrap().push(offset);
        self.state
            .max_write
            .fetch_max(data.len(), Ordering::Relaxed);
        // Drop this WRITE but let already pipelined later offsets reach disk.
        if self.options.lost_write_at == Some(offset as usize) {
            tokio::time::sleep(self.options.delay).await;
            return Err(StatusCode::ConnectionLost);
        }
        if self.options.fail_write
            || self
                .options
                .fail_write_flag
                .as_ref()
                .is_some_and(|flag| flag.load(Ordering::SeqCst))
            || self
                .options
                .fail_write_after
                .is_some_and(|limit| offset as usize >= limit)
        {
            return Err(StatusCode::PermissionDenied);
        }
        if self.options.limited && data.len() > 4096 {
            return Err(StatusCode::BadMessage);
        }
        if !self.options.delay.is_zero() {
            tokio::time::sleep(self.options.delay).await;
        }
        let mut bytes = self.state.bytes.lock().unwrap();
        let offset = offset as usize;
        let size = bytes.len().max(offset + data.len());
        bytes.resize(size, 0);
        bytes[offset..offset + data.len()].copy_from_slice(&data);
        Ok(ok_status(id))
    }

    async fn stat(&mut self, id: u32, _: String) -> Result<Attrs, Self::Error> {
        if !self.state.exists.load(Ordering::Relaxed) {
            return Err(StatusCode::NoSuchFile);
        }
        let index = self.state.stats.fetch_add(1, Ordering::Relaxed);
        Ok(Attrs {
            id,
            attrs: FileAttributes {
                size: (!self.options.omit_size)
                    .then(|| self.state.bytes.lock().unwrap().len() as u64),
                permissions: Some(if self.options.publish_replace.is_some() {
                    0o100000 | self.state.mode.load(Ordering::Relaxed) as u32
                } else {
                    0o100600
                }),
                mtime: Some(u32::from(
                    self.state
                        .change_on_stat
                        .is_some_and(|count| index >= count),
                )),
                ..FileAttributes::default()
            },
        })
    }

    async fn lstat(&mut self, id: u32, path: String) -> Result<Attrs, Self::Error> {
        if path == "/target"
            && self.options.publish_replace.is_some()
            && self.state.publications.load(Ordering::Relaxed) == 0
        {
            if self.options.publish_replace == Some(false) {
                return Err(StatusCode::NoSuchFile);
            }
            return Ok(Attrs {
                id,
                attrs: FileAttributes {
                    size: Some(79),
                    permissions: Some(if self.options.publish_case == PublishCase::SharedMode {
                        0o100640
                    } else {
                        0o100600
                    }),
                    mtime: Some(
                        if self.options.publish_case == PublishCase::ChangedFinal
                            && self.state.closes.load(Ordering::Relaxed) > 0
                        {
                            11
                        } else {
                            10
                        },
                    ),
                    ..FileAttributes::default()
                },
            });
        }
        let mut meta = self.stat(id, path).await?;
        if self.options.publish_case == PublishCase::ChangedTemp
            && self.state.closes.load(Ordering::Relaxed) > 0
        {
            meta.attrs.permissions = Some(0o120600);
        }
        Ok(meta)
    }

    async fn rename(&mut self, id: u32, old: String, new: String) -> Result<Status, Self::Error> {
        assert_eq!(self.options.publish_replace, Some(false));
        assert_eq!(new, "/target");
        assert!(old.starts_with("/.pagashell-") && old.ends_with(".part"));
        assert!(self.state.closes.load(Ordering::Relaxed) > 0);
        if self.options.fail_publish {
            return Err(StatusCode::Failure);
        }
        self.state.publications.fetch_add(1, Ordering::Relaxed);
        if self.options.publish_case == PublishCase::LostReply {
            return Err(StatusCode::ConnectionLost);
        }
        Ok(ok_status(id))
    }

    async fn fstat(&mut self, id: u32, handle: SftpHandle) -> Result<Attrs, Self::Error> {
        assert_eq!(handle.as_bytes(), FILE_HANDLE);
        self.stat(id, String::new()).await
    }

    async fn readlink(
        &mut self,
        id: u32,
        path: String,
    ) -> Result<russh_sftp::protocol::Name, Self::Error> {
        assert_eq!(path, "/proc/12345/fd/3");
        let file = self
            .options
            .hash_path
            .clone()
            .ok_or(StatusCode::NoSuchFile)?;
        Ok(russh_sftp::protocol::Name {
            id,
            files: vec![russh_sftp::protocol::File::dummy(file)],
        })
    }

    async fn fsetstat(
        &mut self,
        id: u32,
        handle: SftpHandle,
        attrs: FileAttributes,
    ) -> Result<Status, Self::Error> {
        assert_eq!(handle.as_bytes(), FILE_HANDLE);
        if let Some(size) = attrs.size {
            self.state.bytes.lock().unwrap().resize(size as usize, 0);
        }
        if let Some(mode) = attrs.permissions {
            self.state.mode.store(mode as usize, Ordering::Relaxed);
        }
        Ok(ok_status(id))
    }

    async fn remove(&mut self, id: u32, _: String) -> Result<Status, Self::Error> {
        self.state.removes.fetch_add(1, Ordering::Relaxed);
        self.state.exists.store(false, Ordering::Relaxed);
        self.state.bytes.lock().unwrap().clear();
        Ok(ok_status(id))
    }

    async fn close(&mut self, id: u32, handle: SftpHandle) -> Result<Status, Self::Error> {
        assert_eq!(handle.as_bytes(), FILE_HANDLE);
        self.state.closes.fetch_add(1, Ordering::Relaxed);
        if self.options.fail_close {
            return Err(StatusCode::Failure);
        }
        Ok(ok_status(id))
    }
}

async fn fixture(
    config: SftpConfig,
    options: Options,
    initial: Vec<u8>,
) -> (SftpSession, Arc<FileState>) {
    let (client, state) = transfer_fixture(options, initial).await;
    let session = SftpSession::new_with_config(client, config).await.unwrap();
    (session, state)
}

async fn transfer_fixture(
    options: Options,
    initial: Vec<u8>,
) -> (tokio::io::DuplexStream, Arc<FileState>) {
    let state = Arc::new(FileState {
        bytes: StdMutex::new(initial),
        exists: AtomicBool::new(!options.file_missing),
        change_on_stat: options.change_on_stat,
        ..FileState::default()
    });
    // 足以容纳完整写入窗口，使测试测量协议等待而不是内存通道容量。
    let (client, server) = tokio::io::duplex(4 * 1024 * 1024);
    russh_sftp::server::run(
        server,
        FileServer {
            state: state.clone(),
            options,
        },
    )
    .await;
    (client, state)
}

async fn transfer_file(
    stream: tokio::io::DuplexStream,
    cancel: &CancellationToken,
    local_path: &str,
    remote_path: &str,
    mode: TransferMode,
    progress: &(impl Fn(TransferProgress) + Sync),
) -> Result<()> {
    transfer_connected(
        TransferSftp::new(stream).await?,
        cancel,
        local_path,
        remote_path,
        mode,
        progress,
    )
    .await
}

async fn transfer_connected(
    mut session: TransferSftp,
    cancel: &CancellationToken,
    local_path: &str,
    remote_path: &str,
    mode: TransferMode,
    progress: &(impl Fn(TransferProgress) + Sync),
) -> Result<()> {
    let result = mode
        .run(&mut session, cancel, local_path, remote_path, progress)
        .await;
    let _ = session.session.close_session();
    result
}

fn payload(len: usize) -> Vec<u8> {
    (0..len).map(|index| (index % 251) as u8).collect()
}

const HASH_PATH: &str = "/data/一 ' $USER file.bin";

#[cfg(target_os = "linux")]
#[test]
fn resume_helper_hashes_only_the_requested_prefix_on_linux() {
    use sha2::{Digest, Sha256};
    use std::io::Write;
    use std::process::{Command, Stdio};
    let directory = tempfile::tempdir().unwrap();
    let path = directory.path().join("一 ' $USER file.bin");
    let bytes = payload(1024 * 1024 + 111);
    std::fs::write(&path, &bytes).unwrap();
    let mut helper = Command::new("sh")
        .args(["-c", &server_status_command(include_str!("sftp_resume.sh"))])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
        .unwrap();
    let offset = bytes.len() - 37;
    let block = 256 * 1024;
    writeln!(
        helper.stdin.take().unwrap(),
        "{}\n{offset} {block}",
        path.display()
    )
    .unwrap();
    let output = helper.wait_with_output().unwrap();
    assert!(output.status.success());
    let text = String::from_utf8(output.stdout).unwrap();
    let mut lines = text.lines();
    assert_eq!(lines.next(), Some("PAGA_HASH_1"));
    let fields: Vec<_> = lines.next().unwrap().split_whitespace().collect();
    assert_eq!(fields.len(), 3);
    assert_eq!(fields[1], bytes.len().to_string());
    for chunk in bytes[..offset].chunks(block) {
        assert_eq!(
            lines.next().unwrap(),
            format!("{}  -", hex::encode(Sha256::digest(chunk)))
        );
    }
    assert_eq!(lines.next(), Some("PAGA_OK"));
    assert_eq!(lines.next(), None);
}

// The SSH exec side simulates the Linux helper protocol. SFTP and exec use distinct
// channels on the same authenticated loopback connection, as in the application.
struct HashServer {
    channels: HashMap<russh::ChannelId, russh::Channel<russh::server::Msg>>,
    files: Option<FileServer>,
    size: usize,
    prefix: usize,
    expected_path: &'static str,
    hashes: String,
    received_path: bool,
    deny_exec: bool,
    fixture_secret: Option<String>,
}

impl russh::server::Handler for HashServer {
    type Error = russh::Error;

    async fn auth_password(
        &mut self,
        user: &str,
        password: &str,
    ) -> Result<russh::server::Auth, Self::Error> {
        if let Some(secret) = &self.fixture_secret {
            if user != "fixture" || password != secret {
                return Ok(russh::server::Auth::reject());
            }
        }
        Ok(russh::server::Auth::Accept)
    }

    async fn channel_open_session(
        &mut self,
        channel: russh::Channel<russh::server::Msg>,
        reply: russh::server::ChannelOpenHandle,
        _: &mut russh::server::Session,
    ) -> Result<(), Self::Error> {
        if let Some(reason) = self
            .files
            .as_mut()
            .and_then(|f| f.options.reject_channel_once.take())
        {
            reply.reject(reason).await;
            return Ok(());
        }
        self.channels.insert(channel.id(), channel);
        reply.accept().await;
        Ok(())
    }

    async fn subsystem_request(
        &mut self,
        id: russh::ChannelId,
        name: &str,
        session: &mut russh::server::Session,
    ) -> Result<(), Self::Error> {
        assert_eq!(name, "sftp");
        let channel = self.channels.remove(&id).unwrap();
        session.channel_success(id)?;
        // A healthy SSH leg may open a fresh SFTP channel after its peer drops.
        let file = self.files.as_ref().unwrap().clone();
        tokio::spawn(russh_sftp::server::run(channel.into_stream(), file));
        Ok(())
    }

    async fn exec_request(
        &mut self,
        id: russh::ChannelId,
        command: &[u8],
        session: &mut russh::server::Session,
    ) -> Result<(), Self::Error> {
        if self.deny_exec {
            session.channel_failure(id)?;
            return Ok(());
        }
        assert_eq!(
            command,
            server_status_command(include_str!("sftp_resume.sh")).as_bytes()
        );
        session.channel_success(id)?;
        session.data(id, b"PAGA_HASH_1\n".to_vec())?;
        Ok(())
    }

    async fn data(
        &mut self,
        id: russh::ChannelId,
        data: &[u8],
        session: &mut russh::server::Session,
    ) -> Result<(), Self::Error> {
        if !self.channels.contains_key(&id) {
            return Ok(());
        }
        if !self.received_path {
            assert_eq!(data, format!("{}\n", self.expected_path).as_bytes());
            self.received_path = true;
            session.data(id, format!("12345 {} 0\n", self.size).into_bytes())?;
        } else {
            assert_eq!(
                data,
                format!("{} {}\n", self.prefix, sftp_resume::HASH_BLOCK).as_bytes()
            );
            session.data(id, self.hashes.as_bytes()[..17].to_vec())?;
            session.data(id, self.hashes.as_bytes()[17..].to_vec())?;
            session.exit_status_request(id, 0)?;
            session.eof(id)?;
            session.close(id)?;
        }
        Ok(())
    }
}

#[tokio::test]
async fn resume_hash_covers_every_block_and_falls_back_on_untrusted_results() {
    use sha2::{Digest, Sha256};
    let offset = sftp_resume::HASH_BLOCK as usize + 113;
    let bytes = payload(offset + 71);
    let digest = |prefix: &[u8]| {
        prefix
            .chunks(sftp_resume::HASH_BLOCK as usize)
            .map(|block| format!("{}  -\n", hex::encode(Sha256::digest(block))))
            .collect::<String>()
    };
    let hashes = digest(&bytes[..offset]);
    let directory = tempfile::tempdir().unwrap();
    let path = directory.path().join("hash.bin");
    for (upload, mode) in [
        (true, "ok"),
        (false, "ok"),
        (true, "corrupt"),
        (false, "wrong-root"),
        (true, "truncated"),
        (false, "denied"),
        (false, "changed"),
    ] {
        let mut remote = if upload {
            bytes[..offset].to_vec()
        } else {
            bytes.clone()
        };
        if matches!(mode, "corrupt" | "wrong-root") {
            remote[offset / 2] ^= 1;
        }
        let local = if upload { &bytes[..] } else { &bytes[..offset] };
        tokio::fs::write(&path, local).await.unwrap();
        let output = match mode {
            "corrupt" => format!("{}PAGA_OK\n", digest(&remote)),
            "changed" => format!("{hashes}PAGA_CHANGED\n"),
            "truncated" => hashes.clone(),
            _ => format!("{hashes}PAGA_OK\n"),
        };
        let state = Arc::new(FileState {
            bytes: StdMutex::new(remote.clone()),
            exists: AtomicBool::new(true),
            ..Default::default()
        });
        let options = Options {
            hash_path: Some(
                if mode == "wrong-root" {
                    "/other/file"
                } else {
                    HASH_PATH
                }
                .to_string(),
            ),
            openssh_limits: true,
            ..Default::default()
        };
        let (id, server) = tests::process_test_connection(HashServer {
            channels: HashMap::new(),
            files: Some(FileServer {
                state: state.clone(),
                options,
            }),
            size: remote.len(),
            prefix: offset,
            expected_path: HASH_PATH,
            hashes: output,
            received_path: false,
            deny_exec: mode == "denied",
            fixture_secret: None,
        })
        .await;
        let cancel = CancellationToken::new();
        let session = TransferSftp::connect(id, &cancel).await.unwrap();
        let events = StdMutex::new(Vec::new());
        let progress = |event| events.lock().unwrap().push(event);
        let result = transfer_connected(
            session,
            &cancel,
            path.to_str().unwrap(),
            HASH_PATH,
            TransferMode {
                upload,
                resume: true,
            },
            &progress,
        )
        .await;
        ssh_disconnect(id).await.unwrap();
        server.await.unwrap();
        let reads = state.read_bytes.load(Ordering::Relaxed);
        match mode {
            "ok" | "truncated" | "denied" => {
                result.unwrap();
                let verified_by_reading = if mode == "ok" { 0 } else { offset };
                assert_eq!(reads, verified_by_reading + if upload { 0 } else { 71 });
                assert_eq!(*state.bytes.lock().unwrap(), bytes);
                assert_eq!(tokio::fs::read(&path).await.unwrap(), bytes);
                assert!(events.lock().unwrap().last().unwrap().completed);
            }
            _ => {
                let error = result.unwrap_err().to_string();
                assert_eq!(
                    error,
                    if mode == "changed" {
                        "续传期间文件已变化，请重新发起传输".to_string()
                    } else {
                        resume_mismatch().to_string()
                    }
                );
                assert_eq!(reads > 0, mode == "wrong-root");
                assert_eq!(state.writes.load(Ordering::Relaxed), 0);
                assert_eq!(tokio::fs::read(&path).await.unwrap(), local);
                assert_eq!(*state.bytes.lock().unwrap(), remote);
            }
        }
    }
}

// Delay packets in transit, not the server handler: independent READs can overlap.
fn delayed_requests(
    stream: impl tokio::io::AsyncRead + tokio::io::AsyncWrite + Unpin + Send + 'static,
    delay: Duration,
) -> tokio::io::DuplexStream {
    let (client, proxy) = tokio::io::duplex(20 * 1024 * 1024);
    let (mut requests, mut responses) = tokio::io::split(proxy);
    let (mut incoming, mut outgoing) = tokio::io::split(stream);
    let (tx, mut rx) = mpsc::channel(256);
    tokio::spawn(async move {
        while let Ok(size) = requests.read_u32().await {
            let mut data = vec![0u8; size as usize + 4];
            data[..4].copy_from_slice(&size.to_be_bytes());
            if requests.read_exact(&mut data[4..]).await.is_err()
                || tx
                    .send((tokio::time::Instant::now() + delay, data))
                    .await
                    .is_err()
            {
                break;
            }
        }
    });
    tokio::spawn(async move {
        while let Some((deadline, data)) = rx.recv().await {
            tokio::time::sleep_until(deadline).await;
            if outgoing.write_all(&data).await.is_err() {
                break;
            }
        }
        let _ = outgoing.shutdown().await;
    });
    tokio::spawn(async move {
        let _ = tokio::io::copy(&mut incoming, &mut responses).await;
    });
    client
}

#[tokio::test]
#[ignore = "manual SFTP resume latency benchmark"]
async fn measure_resume_verification() {
    let offset = 16 * 1024 * 1024;
    let bytes = payload(offset + 123);
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("benchmark.bin");
    for upload in [true, false] {
        for _ in 0..3 {
            let (session, state) = transfer_fixture(
                Options {
                    openssh_limits: true,
                    ..Default::default()
                },
                if upload {
                    bytes[..offset].to_vec()
                } else {
                    bytes.clone()
                },
            )
            .await;
            tokio::fs::write(&path, if upload { &bytes } else { &bytes[..offset] })
                .await
                .unwrap();
            let session = delayed_requests(session, Duration::from_millis(20));
            let started = std::time::Instant::now();
            let verified = std::sync::OnceLock::new();
            transfer_file(
                session,
                &CancellationToken::new(),
                path.to_str().unwrap(),
                "file",
                TransferMode {
                    upload,
                    resume: true,
                },
                &|event| {
                    if !event.verifying && event.transferred == offset as u64 {
                        verified.get_or_init(|| started.elapsed());
                    }
                },
            )
            .await
            .unwrap();
            eprintln!(
                "16 MiB resume upload={upload}: {:?}, reads={}, bytes={}",
                verified.get().unwrap(),
                state.reads.load(Ordering::Relaxed),
                state.read_bytes.load(Ordering::Relaxed)
            );
            assert_eq!(*state.bytes.lock().unwrap(), bytes);
            assert_eq!(tokio::fs::read(&path).await.unwrap(), bytes);
        }
    }
}

#[tokio::test]
async fn read_window_accepts_out_of_order_replies_and_retries_short_reads() {
    use hyper::body::Bytes;
    use russh_sftp::protocol::Read;
    use tokio::io::DuplexStream;

    async fn receive(peer: &mut DuplexStream) -> Packet {
        let size = peer.read_u32().await.unwrap() as usize;
        assert!(size <= 128);
        let mut bytes = vec![0; size];
        peer.read_exact(&mut bytes).await.unwrap();
        Packet::try_from(&mut Bytes::from(bytes)).unwrap()
    }
    async fn respond(peer: &mut DuplexStream, packet: Packet) {
        peer.write_all(&Bytes::try_from(packet).unwrap())
            .await
            .unwrap();
    }
    async fn request(peer: &mut DuplexStream) -> Read {
        let Packet::Read(read) = receive(peer).await else {
            panic!("expected a read request");
        };
        read
    }

    let (client, mut peer) = tokio::io::duplex(256 * 1024);
    let bytes = payload(SFTP_DEFAULT_READ_LEN as usize * 3 + 11);
    let server_bytes = bytes.clone();
    let server = tokio::spawn(async move {
        assert!(matches!(receive(&mut peer).await, Packet::Init(_)));
        respond(&mut peer, Version::new().into()).await;
        // No replies until four distinct offsets are in flight.
        let mut reads = Vec::new();
        for index in 0..4 {
            let read = request(&mut peer).await;
            assert_eq!(read.handle.as_bytes(), FILE_HANDLE);
            assert_eq!(read.offset, index * u64::from(SFTP_DEFAULT_READ_LEN));
            reads.push(read);
        }
        for read in reads.into_iter().rev() {
            let len = if read.offset == 0 {
                read.len / 2
            } else {
                read.len
            };
            let start = read.offset as usize;
            respond(
                &mut peer,
                Data {
                    id: read.id,
                    data: server_bytes[start..start + len as usize].to_vec(),
                }
                .into(),
            )
            .await;
        }
        let remainder = request(&mut peer).await;
        assert_eq!(remainder.offset, u64::from(SFTP_DEFAULT_READ_LEN / 2));
        assert_eq!(remainder.len, SFTP_DEFAULT_READ_LEN / 2);
        respond(
            &mut peer,
            Data {
                id: remainder.id,
                data: server_bytes[remainder.offset as usize..SFTP_DEFAULT_READ_LEN as usize]
                    .to_vec(),
            }
            .into(),
        )
        .await;
    });
    let joined = async {
        let session = TransferSftp::new(client).await.unwrap();
        let cancel = CancellationToken::new();
        let handle = FILE_HANDLE.into();
        let mut reads = session.read_range(
            &cancel,
            &handle,
            0,
            bytes.len() as u64,
            TRANSFER_MAX_CONCURRENT_READS,
        );
        let mut output = Vec::new();
        while let Some(chunk) = reads.next().await {
            output.extend(chunk.unwrap());
        }
        assert_eq!(output, bytes);
        server.await.unwrap();
    };
    tokio::time::timeout(Duration::from_secs(3), joined)
        .await
        .unwrap();
}

async fn download(session: &SftpSession, chunk: usize) -> Vec<u8> {
    let mut remote = session.open("file").await.unwrap();
    let mut buffer = vec![0; chunk];
    let mut bytes = Vec::new();
    let cancel = CancellationToken::new();
    loop {
        let len = transfer_io(&cancel, remote.read(&mut buffer))
            .await
            .unwrap();
        if len == 0 {
            break;
        }
        bytes.extend_from_slice(&buffer[..len]);
    }
    bytes
}

async fn upload(session: &SftpSession, bytes: &[u8], chunk: usize) {
    let mut remote = session.create("file").await.unwrap();
    let cancel = CancellationToken::new();
    for part in bytes.chunks(chunk) {
        transfer_io(&cancel, remote.write_all(part)).await.unwrap();
    }
    transfer_io(&cancel, remote.flush()).await.unwrap();
    transfer_io(&cancel, remote.shutdown()).await.unwrap();
}

#[tokio::test(start_paused = true)]
async fn small_text_edit_preserves_utf8_and_removes_the_old_tail() {
    let text = "\u{feff}名称=反向代理\r\n端口=8080\r\n";
    let edited = "\u{feff}端口=9000\r\n";
    let (session, state) = fixture(
        sftp_client_config(),
        Options::default(),
        text.as_bytes().to_vec(),
    )
    .await;
    let original = read_small_text(&session, "file").await.unwrap();
    assert_eq!(original.text, text);
    assert_eq!(original.modified_unix, Some(0));
    save_small_text(&session, "file", &original, edited)
        .await
        .unwrap();
    assert_eq!(*state.bytes.lock().unwrap(), edited.as_bytes());
    session.close().await.unwrap();
}

#[tokio::test(start_paused = true)]
async fn small_text_edit_refuses_new_content_with_identical_size_and_mtime() {
    let (session, state) = fixture(
        sftp_client_config(),
        Options::default(),
        b"port=8080\n".to_vec(),
    )
    .await;
    let original = read_small_text(&session, "file").await.unwrap();
    *state.bytes.lock().unwrap() = b"port=8081\n".to_vec();
    let error = save_small_text(&session, "file", &original, "port=9000\n")
        .await
        .unwrap_err();
    assert_eq!(error.to_string(), "文件已被修改，请重新打开");
    assert_eq!(*state.bytes.lock().unwrap(), b"port=8081\n");
    assert_eq!(state.writes.load(Ordering::Relaxed), 0);
    session.close().await.unwrap();
}

#[tokio::test(start_paused = true)]
async fn larger_chunks_reduce_delayed_sftp_requests_without_corrupting_data() {
    let bytes = payload(2 * 1024 * 1024);
    for uploading in [false, true] {
        let mut measurements = Vec::new();
        for chunk in [64 * 1024, TRANSFER_CHUNK] {
            let mut config = sftp_client_config();
            if !uploading {
                // v4 sizes READ from the framed packet limit, independently of the caller's
                // buffer. DATA has three u32 fields and a one-byte packet type.
                config.max_packet_len = chunk as u32 + 13;
            }
            let (session, state) = fixture(
                config,
                Options {
                    delay: Duration::from_millis(4),
                    ..Options::default()
                },
                if uploading { Vec::new() } else { bytes.clone() },
            )
            .await;
            let started = tokio::time::Instant::now();
            if uploading {
                upload(&session, &bytes, chunk).await;
                assert_eq!(*state.bytes.lock().unwrap(), bytes);
                assert_eq!(state.max_write.load(Ordering::Relaxed), chunk);
            } else {
                assert_eq!(download(&session, chunk).await, bytes);
                assert_eq!(state.max_read.load(Ordering::Relaxed), chunk);
            }
            measurements.push((
                started.elapsed(),
                if uploading {
                    state.writes.load(Ordering::Relaxed)
                } else {
                    state.reads.load(Ordering::Relaxed)
                },
            ));
            session.close().await.unwrap();
        }
        let (before, after) = (measurements[0], measurements[1]);
        eprintln!("SFTP simulated 4ms response delay, upload={uploading}: 64KiB={before:?}, 128KiB={after:?}");
        assert!(
            after.0 < before.0,
            "fewer round trips must reduce simulated waiting"
        );
        assert!(after.1 <= before.1 / 2 + 1);
    }
}

#[tokio::test(start_paused = true)]
async fn larger_chunks_respect_advertised_server_limits_and_partial_final_blocks() {
    let bytes = payload(TRANSFER_CHUNK * 2 + 17);
    let (session, state) = fixture(
        sftp_client_config(),
        Options {
            limited: true,
            ..Options::default()
        },
        bytes.clone(),
    )
    .await;
    assert_eq!(download(&session, TRANSFER_CHUNK).await, bytes);
    upload(&session, &bytes, TRANSFER_CHUNK).await;
    assert_eq!(*state.bytes.lock().unwrap(), bytes);
    assert!(state.max_read.load(Ordering::Relaxed) <= 8192);
    assert!(state.max_write.load(Ordering::Relaxed) <= 4096);
    session.close().await.unwrap();
}

#[tokio::test(start_paused = true)]
async fn write_pipeline_is_bounded_and_flush_waits_for_acks() {
    let gate = Arc::new(Notify::new());
    let (session, state) = fixture(
        sftp_client_config(),
        Options {
            write_gate: Some(gate.clone()),
            ..Options::default()
        },
        Vec::new(),
    )
    .await;
    let mut remote = session.create("file").await.unwrap();
    let chunk = payload(TRANSFER_CHUNK);
    for _ in 0..TRANSFER_MAX_CONCURRENT_WRITES {
        remote.write_all(&chunk).await.unwrap();
    }
    assert!(
        tokio::time::timeout(Duration::from_millis(1), remote.write_all(&chunk))
            .await
            .is_err()
    );
    assert!(
        tokio::time::timeout(Duration::from_millis(1), remote.flush())
            .await
            .is_err()
    );
    gate.notify_one();
    transfer_io(&CancellationToken::new(), remote.flush())
        .await
        .unwrap();
    remote.shutdown().await.unwrap();
    assert_eq!(
        state.writes.load(Ordering::Relaxed),
        TRANSFER_MAX_CONCURRENT_WRITES
    );
    assert_eq!(
        state.bytes.lock().unwrap().len(),
        TRANSFER_CHUNK * TRANSFER_MAX_CONCURRENT_WRITES
    );
    session.close().await.unwrap();
}

#[tokio::test(start_paused = true)]
async fn buffered_write_and_close_errors_are_not_reported_as_success() {
    for fail_write in [true, false] {
        let (session, _) = fixture(
            sftp_client_config(),
            Options {
                fail_write,
                fail_close: !fail_write,
                ..Options::default()
            },
            Vec::new(),
        )
        .await;
        let mut remote = session.create("file").await.unwrap();
        remote.write_all(&payload(TRANSFER_CHUNK)).await.unwrap();
        if fail_write {
            assert!(transfer_io(&CancellationToken::new(), remote.flush())
                .await
                .is_err());
        } else {
            remote.flush().await.unwrap();
            assert!(transfer_io(&CancellationToken::new(), remote.shutdown())
                .await
                .is_err());
        }
        session.close().await.unwrap();
    }
}

#[tokio::test]
async fn download_retains_partial_file_after_read_failure() {
    let bytes = payload(TRANSFER_CHUNK * 2 + 17);
    let (session, _) = transfer_fixture(
        Options {
            fail_read_after: Some(TRANSFER_CHUNK),
            ..Options::default()
        },
        bytes.clone(),
    )
    .await;
    let directory = tempfile::tempdir().unwrap();
    let path = directory.path().join("download.bin");
    let result = transfer_file(
        session,
        &CancellationToken::new(),
        path.to_str().unwrap(),
        "file",
        TransferMode {
            upload: false,
            resume: false,
        },
        &|event| assert!(!event.completed),
    )
    .await;
    assert!(result.is_err());
    assert_eq!(
        tokio::fs::read(path).await.unwrap(),
        bytes[..TRANSFER_CHUNK]
    );
}

#[tokio::test]
async fn upload_retains_written_file_after_write_or_close_failure() {
    for fail_write in [true, false] {
        let bytes = payload(TRANSFER_CHUNK * 2 + 17);
        let (session, state) = transfer_fixture(
            Options {
                fail_write_after: fail_write.then_some(TRANSFER_CHUNK),
                fail_close: !fail_write,
                ..Options::default()
            },
            Vec::new(),
        )
        .await;
        let directory = tempfile::tempdir().unwrap();
        let path = directory.path().join("upload.bin");
        tokio::fs::write(&path, &bytes).await.unwrap();
        let result = transfer_file(
            session,
            &CancellationToken::new(),
            path.to_str().unwrap(),
            "file",
            TransferMode {
                upload: true,
                resume: false,
            },
            &|event| assert!(!event.completed),
        )
        .await;
        assert!(result.is_err());
        assert_eq!(state.removes.load(Ordering::Relaxed), 0);
        let expected = if fail_write {
            &bytes[..TRANSFER_CHUNK]
        } else {
            &bytes
        };
        assert_eq!(&*state.bytes.lock().unwrap(), expected);
        assert_eq!(tokio::fs::read(path).await.unwrap(), bytes);
    }
}

#[tokio::test]
async fn transfer_retains_existing_files_when_open_fails() {
    for upload in [true, false] {
        let bytes = b"original file".to_vec();
        let (session, state) = transfer_fixture(
            Options {
                fail_open: true,
                ..Options::default()
            },
            bytes.clone(),
        )
        .await;
        let directory = tempfile::tempdir().unwrap();
        let path = directory.path().join("original.bin");
        tokio::fs::write(&path, &bytes).await.unwrap();
        let result = transfer_file(
            session,
            &CancellationToken::new(),
            path.to_str().unwrap(),
            "file",
            TransferMode {
                upload,
                resume: false,
            },
            &|_| panic!("failed open must not report progress"),
        )
        .await;
        assert!(result.is_err());
        assert_eq!(tokio::fs::read(path).await.unwrap(), bytes);
        assert_eq!(*state.bytes.lock().unwrap(), bytes);
        assert_eq!(state.removes.load(Ordering::Relaxed), 0);
    }
}

#[tokio::test]
async fn download_retains_written_file_after_cancellation() {
    let bytes = payload(PROGRESS_EMIT_EVERY as usize + TRANSFER_CHUNK);
    let (session, _) = transfer_fixture(Options::default(), bytes.clone()).await;
    let directory = tempfile::tempdir().unwrap();
    let path = directory.path().join("cancelled.bin");
    let cancel = CancellationToken::new();
    let reported = AtomicUsize::new(0);
    let result = transfer_file(
        session,
        &cancel,
        path.to_str().unwrap(),
        "file",
        TransferMode {
            upload: false,
            resume: false,
        },
        &|event| {
            assert!(!event.completed);
            reported.store(event.transferred as usize, Ordering::Relaxed);
            cancel.cancel();
        },
    )
    .await;
    assert_eq!(result.unwrap_err().to_string(), "传输已取消");
    // Progress can be reported on elapsed time before the byte threshold.
    let expected = reported.load(Ordering::Relaxed);
    assert!((1..bytes.len()).contains(&expected));
    let persisted = tokio::fs::read(path).await.unwrap();
    assert_eq!(persisted.len(), expected);
    assert!(persisted == bytes[..expected], "persisted prefix changed");
}

#[tokio::test(start_paused = true)]
async fn cancelled_upload_waits_for_queued_writes_with_a_bounded_timeout() {
    let bytes = payload(PROGRESS_EMIT_EVERY as usize + TRANSFER_CHUNK + 17);
    let directory = tempfile::tempdir().unwrap();
    let path = directory.path().join("cancelled.bin");
    tokio::fs::write(&path, &bytes).await.unwrap();
    for (offset, responds) in [(0, true), (17, true), (0, false)] {
        let gate = Arc::new(Notify::new());
        let (session, state) = transfer_fixture(
            Options {
                write_gate: Some(gate.clone()),
                ..Options::default()
            },
            bytes[..offset].to_vec(),
        )
        .await;
        let cancel = CancellationToken::new();
        let reported = AtomicUsize::new(0);
        let cancelled_at = std::sync::OnceLock::new();
        let result = transfer_file(
            session,
            &cancel,
            path.to_str().unwrap(),
            "file",
            TransferMode {
                upload: true,
                resume: offset > 0,
            },
            &|event| {
                assert!(!event.completed);
                if event.transferred as usize > offset {
                    reported.store(event.transferred as usize, Ordering::Relaxed);
                    cancelled_at.set(tokio::time::Instant::now()).unwrap();
                    cancel.cancel();
                    if responds {
                        gate.notify_one();
                    }
                }
            },
        )
        .await;
        assert_eq!(result.unwrap_err().to_string(), "传输已取消");
        let expected = reported.load(Ordering::Relaxed);
        assert!((offset + 1..bytes.len()).contains(&expected));
        if !responds {
            assert_eq!(
                cancelled_at.get().unwrap().elapsed(),
                TRANSFER_CLEANUP_TIMEOUT
            );
            assert_eq!(state.writes.load(Ordering::Relaxed), 0);
            continue;
        }
        assert_eq!(state.closes.load(Ordering::Relaxed), 1);
        assert_eq!(state.bytes.lock().unwrap().as_slice(), &bytes[..expected]);
    }
}

#[tokio::test]
async fn download_without_advertised_size_accepts_short_reads_until_eof() {
    let bytes = payload(PROGRESS_EMIT_EVERY as usize + 17);
    let (session, state) = transfer_fixture(
        Options {
            omit_size: true,
            short_read: Some(8191),
            ..Options::default()
        },
        bytes.clone(),
    )
    .await;
    let directory = tempfile::tempdir().unwrap();
    let path = directory.path().join("unknown-size.bin");
    let events = StdMutex::new(Vec::new());
    transfer_file(
        session,
        &CancellationToken::new(),
        path.to_str().unwrap(),
        "file",
        TransferMode {
            upload: false,
            resume: false,
        },
        &|event| events.lock().unwrap().push(event),
    )
    .await
    .unwrap();
    assert_eq!(tokio::fs::read(path).await.unwrap(), bytes);
    assert_eq!(
        state.reads.load(Ordering::Relaxed),
        bytes.len().div_ceil(8191) + 1
    );
    assert_eq!(state.closes.load(Ordering::Relaxed), 1);
    let events = events.lock().unwrap();
    assert!(events.len() >= 2);
    assert!(events
        .iter()
        .all(|event| event.total == 0 && event.route.is_none() && !event.verifying));
    let (last, previous) = events.split_last().unwrap();
    assert!(previous.iter().all(|event| !event.completed));
    assert_eq!(last.transferred, bytes.len() as u64);
    assert!(last.completed);
}

#[tokio::test]
async fn single_file_transfer_completes_and_reports_final_progress() {
    for upload in [true, false] {
        let bytes = payload(TRANSFER_CHUNK + 17);
        let (session, state) = transfer_fixture(
            Options::default(),
            if upload { Vec::new() } else { bytes.clone() },
        )
        .await;
        let directory = tempfile::tempdir().unwrap();
        let path = directory.path().join("complete.bin");
        if upload {
            tokio::fs::write(&path, &bytes).await.unwrap();
        }
        let events = StdMutex::new(Vec::new());
        transfer_file(
            session,
            &CancellationToken::new(),
            path.to_str().unwrap(),
            "file",
            TransferMode {
                upload,
                resume: false,
            },
            &|event| events.lock().unwrap().push(event),
        )
        .await
        .unwrap();
        assert_eq!(tokio::fs::read(path).await.unwrap(), bytes);
        assert_eq!(*state.bytes.lock().unwrap(), bytes);
        let events = events.lock().unwrap();
        let finished = events.last().unwrap();
        assert!(finished.completed);
        assert_eq!(finished.transferred, bytes.len() as u64);
        assert_eq!(finished.total, bytes.len() as u64);
    }
}

#[tokio::test]
async fn resumed_transfers_verify_prefix_and_write_only_the_remainder() {
    let bytes = payload(TRANSFER_CHUNK * 2 + 17);
    let offset = TRANSFER_CHUNK + 19;
    for (upload, limited) in [(true, false), (false, false), (true, true), (false, true)] {
        let (session, state) = transfer_fixture(
            Options {
                limited,
                ..Options::default()
            },
            if upload {
                bytes[..offset].to_vec()
            } else {
                bytes.clone()
            },
        )
        .await;
        let directory = tempfile::tempdir().unwrap();
        let path = directory.path().join("resumed.bin");
        tokio::fs::write(&path, if upload { &bytes } else { &bytes[..offset] })
            .await
            .unwrap();
        let events = StdMutex::new(Vec::new());
        transfer_file(
            session,
            &CancellationToken::new(),
            path.to_str().unwrap(),
            "file",
            TransferMode {
                upload,
                resume: true,
            },
            &|event| events.lock().unwrap().push(event),
        )
        .await
        .unwrap();
        assert_eq!(tokio::fs::read(path).await.unwrap(), bytes);
        assert_eq!(*state.bytes.lock().unwrap(), bytes);
        if limited {
            assert_eq!(state.max_read.load(Ordering::Relaxed), 8192);
            assert_eq!(
                state.max_write.load(Ordering::Relaxed),
                if upload { 4096 } else { 0 }
            );
        }
        if upload {
            let offsets = state.write_offsets.lock().unwrap();
            assert_eq!(offsets.first().copied(), Some(offset as u64));
            assert!(offsets.iter().all(|&position| position >= offset as u64));
        }
        let events = events.lock().unwrap();
        assert!(events
            .iter()
            .any(|event| event.transferred == offset as u64));
        assert!(events.last().unwrap().completed);
    }
}

#[tokio::test]
async fn cancelling_resume_progress_leaves_both_files_untouched() {
    let offset = 512 * 1024;
    let bytes = payload(offset + 23);
    let directory = tempfile::tempdir().unwrap();
    let path = directory.path().join("cancel.bin");
    for upload in [true, false] {
        let (local, remote) = if upload {
            (&bytes[..], &bytes[..offset])
        } else {
            (&bytes[..offset], &bytes[..])
        };
        let (session, state) = transfer_fixture(
            Options {
                limited: true,
                delay: Duration::from_millis(6),
                ..Options::default()
            },
            remote.to_vec(),
        )
        .await;
        tokio::fs::write(&path, local).await.unwrap();
        let cancel = CancellationToken::new();
        let error = transfer_file(
            session,
            &cancel,
            path.to_str().unwrap(),
            "file",
            TransferMode {
                upload,
                resume: true,
            },
            &|event| {
                assert!(event.verifying && !event.completed);
                assert_eq!(event.total, offset as u64);
                assert!(event.transferred > 0 && event.transferred < event.total);
                cancel.cancel();
            },
        )
        .await
        .unwrap_err();
        assert!(cancel.is_cancelled());
        assert_eq!(error.root_cause().to_string(), "传输已取消");
        assert_eq!(state.writes.load(Ordering::Relaxed), 0);
        assert_eq!(*state.bytes.lock().unwrap(), remote);
        assert_eq!(tokio::fs::read(&path).await.unwrap(), local);
    }
}

#[tokio::test]
async fn resumed_transfers_reject_mismatched_or_longer_targets_without_writing() {
    let bytes = payload(TRANSFER_CHUNK + 17);
    for upload in [true, false] {
        for too_long in [true, false] {
            let mut partial = if too_long {
                vec![123; bytes.len() + 1]
            } else {
                bytes[..TRANSFER_CHUNK].to_vec()
            };
            partial[0] ^= 0xff;
            let (session, state) = transfer_fixture(
                Options::default(),
                if upload {
                    partial.clone()
                } else {
                    bytes.clone()
                },
            )
            .await;
            let directory = tempfile::tempdir().unwrap();
            let path = directory.path().join("mismatch.bin");
            tokio::fs::write(&path, if upload { &bytes } else { &partial })
                .await
                .unwrap();
            let result = transfer_file(
                session,
                &CancellationToken::new(),
                path.to_str().unwrap(),
                "file",
                TransferMode {
                    upload,
                    resume: true,
                },
                &|_| {},
            )
            .await;
            assert_eq!(
                result.unwrap_err().to_string(),
                resume_mismatch().to_string()
            );
            assert_eq!(
                tokio::fs::read(path).await.unwrap().as_slice(),
                if upload {
                    bytes.as_slice()
                } else {
                    partial.as_slice()
                }
            );
            assert_eq!(
                *state.bytes.lock().unwrap(),
                if upload { partial } else { bytes.clone() }
            );
            assert_eq!(state.writes.load(Ordering::Relaxed), 0);
            assert_eq!(state.removes.load(Ordering::Relaxed), 0);
        }
    }
}

#[tokio::test]
async fn resumed_transfers_create_missing_targets_without_truncating_other_files() {
    let bytes = payload(TRANSFER_CHUNK + 17);
    for upload in [true, false] {
        let (session, state) = transfer_fixture(
            Options {
                file_missing: upload,
                ..Options::default()
            },
            if upload { Vec::new() } else { bytes.clone() },
        )
        .await;
        let directory = tempfile::tempdir().unwrap();
        let path = directory.path().join("new.bin");
        if upload {
            tokio::fs::write(&path, &bytes).await.unwrap();
        }
        transfer_file(
            session,
            &CancellationToken::new(),
            path.to_str().unwrap(),
            "file",
            TransferMode {
                upload,
                resume: true,
            },
            &|_| {},
        )
        .await
        .unwrap();
        assert_eq!(tokio::fs::read(path).await.unwrap(), bytes);
        assert_eq!(*state.bytes.lock().unwrap(), bytes);
    }
}

#[tokio::test]
async fn interrupted_transfers_resume_using_the_actual_preserved_bytes() {
    let checkpoint = PROGRESS_EMIT_EVERY as usize * 2;
    let bytes = payload(checkpoint + TRANSFER_CHUNK + 17);
    for upload in [true, false] {
        let directory = tempfile::tempdir().unwrap();
        let path = directory.path().join("interrupted.bin");
        if upload {
            tokio::fs::write(&path, &bytes).await.unwrap();
        }
        let (first, state) = transfer_fixture(
            Options {
                fail_write_after: upload.then_some(checkpoint),
                fail_read_after: (!upload).then_some(checkpoint),
                ..Options::default()
            },
            if upload { Vec::new() } else { bytes.clone() },
        )
        .await;
        assert!(transfer_file(
            first,
            &CancellationToken::new(),
            path.to_str().unwrap(),
            "file",
            TransferMode {
                upload,
                resume: false
            },
            &|_| {},
        )
        .await
        .is_err());
        let partial = if upload {
            state.bytes.lock().unwrap().clone()
        } else {
            tokio::fs::read(&path).await.unwrap()
        };
        assert_eq!(partial, bytes[..checkpoint]);
        let (second, state) = transfer_fixture(
            Options::default(),
            if upload { partial } else { bytes.clone() },
        )
        .await;
        let progress = StdMutex::new(Vec::new());
        transfer_file(
            second,
            &CancellationToken::new(),
            path.to_str().unwrap(),
            "file",
            TransferMode {
                upload,
                resume: true,
            },
            &|event| progress.lock().unwrap().push(event),
        )
        .await
        .unwrap();
        assert_eq!(
            progress
                .lock()
                .unwrap()
                .iter()
                .find(|event| !event.verifying)
                .unwrap()
                .transferred,
            checkpoint as u64,
        );
        assert_eq!(tokio::fs::read(path).await.unwrap(), bytes);
        assert_eq!(*state.bytes.lock().unwrap(), bytes);
        if upload {
            assert!(state
                .write_offsets
                .lock()
                .unwrap()
                .iter()
                .all(|&offset| offset >= checkpoint as u64));
        }
    }
}

#[tokio::test]
async fn resume_rejects_remote_metadata_changes_before_writing() {
    let bytes = payload(TRANSFER_CHUNK * 2);
    for upload in [true, false] {
        let partial = bytes[..TRANSFER_CHUNK].to_vec();
        let (session, state) = transfer_fixture(
            Options {
                change_on_stat: Some(1),
                ..Options::default()
            },
            if upload {
                partial.clone()
            } else {
                bytes.clone()
            },
        )
        .await;
        let directory = tempfile::tempdir().unwrap();
        let path = directory.path().join("changed.bin");
        tokio::fs::write(&path, if upload { &bytes } else { &partial })
            .await
            .unwrap();
        let error = transfer_file(
            session,
            &CancellationToken::new(),
            path.to_str().unwrap(),
            "file",
            TransferMode {
                upload,
                resume: true,
            },
            &|_| {},
        )
        .await
        .unwrap_err();
        assert_eq!(error.to_string(), "续传期间文件已变化，请重新发起传输");
        assert_eq!(state.writes.load(Ordering::Relaxed), 0);
        assert_eq!(
            tokio::fs::read(path).await.unwrap(),
            if upload {
                bytes.as_slice()
            } else {
                partial.as_slice()
            }
        );
    }
}

#[tokio::test]
async fn resume_rejects_local_file_changes_during_prefix_verification() {
    let bytes = payload(TRANSFER_CHUNK * 2);
    for upload in [true, false] {
        let partial = bytes[..TRANSFER_CHUNK].to_vec();
        let gate = Arc::new(Notify::new());
        let (session, state) = transfer_fixture(
            Options {
                read_gate: Some(gate.clone()),
                ..Options::default()
            },
            if upload {
                partial.clone()
            } else {
                bytes.clone()
            },
        )
        .await;
        let directory = tempfile::tempdir().unwrap();
        let path = directory.path().join("changed-local.bin");
        tokio::fs::write(&path, if upload { &bytes } else { &partial })
            .await
            .unwrap();
        let task_path = path.clone();
        let transfer = tokio::spawn(async move {
            transfer_file(
                session,
                &CancellationToken::new(),
                task_path.to_str().unwrap(),
                "file",
                TransferMode {
                    upload,
                    resume: true,
                },
                &|_| {},
            )
            .await
        });
        tokio::time::timeout(Duration::from_secs(2), async {
            while state.reads.load(Ordering::Relaxed) == 0 {
                tokio::task::yield_now().await;
            }
        })
        .await
        .unwrap();
        let mut modified = if upload {
            bytes.clone()
        } else {
            partial.clone()
        };
        modified.push(42);
        tokio::fs::write(&path, &modified).await.unwrap();
        gate.notify_one();
        let error = transfer.await.unwrap().unwrap_err();
        assert_eq!(error.to_string(), "续传期间文件已变化，请重新发起传输");
        assert_eq!(tokio::fs::read(path).await.unwrap(), modified);
        assert_eq!(state.writes.load(Ordering::Relaxed), 0);
    }
}

#[tokio::test]
async fn upload_body_sends_full_chunks_without_runt_packets() {
    let chunk = 261120usize;
    let bytes = payload(chunk * 4);
    let (stream, state) = transfer_fixture(
        Options {
            openssh_limits: true,
            ..Options::default()
        },
        Vec::new(),
    )
    .await;
    let dir = tempfile::tempdir().unwrap();
    let local = dir.path().join("full-chunks.bin");
    tokio::fs::write(&local, &bytes).await.unwrap();
    let sftp = TransferSftp::new(stream).await.unwrap();
    assert_eq!(sftp.write_len as usize, chunk);
    transfer_connected(
        sftp,
        &CancellationToken::new(),
        local.to_str().unwrap(),
        "remote.bin",
        TransferMode {
            upload: true,
            resume: false,
        },
        &|_| {},
    )
    .await
    .unwrap();
    assert_eq!(state.max_write.load(Ordering::Relaxed), chunk);
    assert_eq!(state.writes.load(Ordering::Relaxed), 4);
    assert_eq!(*state.bytes.lock().unwrap(), bytes);
}

#[tokio::test]
async fn pooled_open_retry_surfaces_errors_for_fresh_or_unowned_channels() {
    let (stream, _) = transfer_fixture(
        Options {
            fail_open: true,
            ..Options::default()
        },
        Vec::new(),
    )
    .await;
    let mut sftp = TransferSftp::new(stream).await.unwrap();
    let err = open_download(&mut sftp, "file", &CancellationToken::new())
        .await
        .unwrap_err();
    assert!(err.to_string().contains("打开远程文件失败") || err.to_string().contains("Permission"));

    let (stream2, _) = transfer_fixture(
        Options {
            fail_open: true,
            ..Options::default()
        },
        Vec::new(),
    )
    .await;
    let mut reused = TransferSftp::new(stream2).await.unwrap();
    reused.reused = true;
    reused.ssh_session = None;
    assert!(
        open_upload(&mut reused, "file", false, &CancellationToken::new())
            .await
            .is_err()
    );
}
