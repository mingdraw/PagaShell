//! Two real loopback SSH servers. The native OpenSSH client uses an isolated
//! test agent. Its session and the application's session have separate counters.
use super::tests::ssh_agent_auth::TestAgent;
use super::*;
use russh::{
    keys::ssh_key::private::{Ed25519Keypair, KeypairData},
    server,
};
use russh_sftp::protocol::{File, Name};
use std::os::unix::fs::FileExt;
use std::path::{Path, PathBuf};
use std::process::Stdio;

pub(super) fn ephemeral_key() -> PrivateKey {
    let mut seed = [0; 32];
    getrandom::fill(&mut seed).unwrap();
    PrivateKey::new(
        KeypairData::Ed25519(Ed25519Keypair::from_seed(&seed)),
        "fixture",
    )
    .unwrap()
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Mode {
    Normal,
    Denied,
    ChangedKey,
    Interrupted,
    Stalled,
    StalledLogin,
    NoExec,
    NoSocket,
    Hostbound,
    Password,
    IsolatedRoot,
    ChangedBeforeCommand,
}

#[derive(Default)]
struct Stats {
    execs: AtomicUsize,
    clients: AtomicUsize,
    transports: AtomicUsize,
    subsystems: AtomicUsize,
    path_checks: AtomicUsize,
    disconnect: Notify,
    dropped: Notify,
    forwards: AtomicUsize,
    revocations: AtomicUsize,
    password_logins: AtomicUsize,
    blocked: Notify,
    direct: StdMutex<Vec<u64>>,
    app_reads: AtomicUsize,
    app_writes: StdMutex<Vec<u64>>,
}

#[derive(Clone)]
struct Endpoint {
    path: PathBuf,
    user: String,
    mode: Mode,
    stats: Arc<Stats>,
    key: PublicKey,
    agent: Arc<TestAgent>,
}

struct Files {
    end: Endpoint,
    direct: bool,
}

impl russh_sftp::server::Handler for Files {
    type Error = StatusCode;

    fn unimplemented(&self) -> StatusCode {
        StatusCode::OpUnsupported
    }

    async fn open(
        &mut self,
        id: u32,
        path: String,
        flags: OpenFlags,
        _: FileAttributes,
    ) -> Result<Handle, StatusCode> {
        if self.end.path != Path::new(&path) {
            return Err(StatusCode::PermissionDenied);
        }
        if flags.contains(OpenFlags::TRUNCATE) {
            std::fs::write(&self.end.path, []).unwrap();
        }
        Ok(Handle {
            id,
            handle: FILE_HANDLE.into(),
        })
    }

    async fn stat(&mut self, id: u32, path: String) -> Result<Attrs, StatusCode> {
        let pin = !self.direct
            && self.end.mode != Mode::IsolatedRoot
            && path
                .strip_prefix("/tmp/pagashell-sftp.")
                .and_then(|name| name.strip_suffix("/peer"))
                .is_some_and(|suffix| {
                    suffix.len() == 10 && suffix.bytes().all(|b| b.is_ascii_alphanumeric())
                });
        if !pin && self.end.path != Path::new(&path) {
            return Err(StatusCode::NoSuchFile);
        }
        let md = std::fs::symlink_metadata(&path).map_err(|_| StatusCode::NoSuchFile)?;
        let modified = md
            .modified()
            .unwrap()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap();
        Ok(Attrs {
            id,
            attrs: FileAttributes {
                size: Some(md.len()),
                permissions: Some(0o100600),
                atime: Some(modified.as_secs() as u32),
                mtime: Some(modified.as_secs() as u32),
                ..FileAttributes::empty()
            },
        })
    }

    async fn lstat(&mut self, id: u32, path: String) -> Result<Attrs, StatusCode> {
        let changed = !self.direct
            && self.end.mode == Mode::ChangedBeforeCommand
            && self.end.path == Path::new(&path)
            && self.end.stats.path_checks.fetch_add(1, Ordering::SeqCst) == 1;
        let mut meta = self.stat(id, path).await?;
        if changed {
            meta.attrs.size = meta.attrs.size.map(|n| n + 1);
        }
        Ok(meta)
    }
    async fn fstat(&mut self, id: u32, _: SftpHandle) -> Result<Attrs, StatusCode> {
        self.stat(id, self.end.path.to_string_lossy().into_owned())
            .await
    }
    async fn close(&mut self, id: u32, _: SftpHandle) -> Result<Status, StatusCode> {
        Ok(ok_status(id))
    }
    async fn realpath(&mut self, id: u32, path: String) -> Result<Name, StatusCode> {
        Ok(Name {
            id,
            files: vec![File::dummy(if path == "." {
                "/".to_string()
            } else if Path::new(&path) == self.end.path {
                self.end
                    .path
                    .canonicalize()
                    .unwrap()
                    .to_string_lossy()
                    .into_owned()
            } else {
                path
            })],
        })
    }
    async fn read(
        &mut self,
        id: u32,
        _: SftpHandle,
        offset: u64,
        len: u32,
    ) -> Result<Data, StatusCode> {
        if self.direct {
            self.end.stats.direct.lock().unwrap().push(offset);
        } else {
            self.end.stats.app_reads.fetch_add(1, Ordering::Relaxed);
        }
        let mut data = vec![0; len as usize];
        let n = std::fs::File::open(&self.end.path)
            .unwrap()
            .read_at(&mut data, offset)
            .unwrap();
        if n == 0 {
            return Err(StatusCode::Eof);
        }
        data.truncate(n);
        Ok(Data { id, data })
    }
    async fn write(
        &mut self,
        id: u32,
        _: SftpHandle,
        offset: u64,
        data: Vec<u8>,
    ) -> Result<Status, StatusCode> {
        if self.direct {
            if self.end.mode == Mode::Interrupted && offset > 0 {
                return Err(StatusCode::Failure);
            }
            self.end.stats.direct.lock().unwrap().push(offset);
            if self.end.mode == Mode::Stalled {
                self.end.stats.blocked.notify_one();
                return std::future::pending().await;
            }
        } else {
            self.end.stats.app_writes.lock().unwrap().push(offset);
        }
        std::fs::OpenOptions::new()
            .write(true)
            .open(&self.end.path)
            .unwrap()
            .write_all_at(&data, offset)
            .unwrap();
        Ok(ok_status(id))
    }
}

struct Server {
    channels: HashMap<russh::ChannelId, russh::Channel<server::Msg>>,
    sockets: HashMap<String, tokio_util::task::AbortOnDropHandle<()>>,
    end: Endpoint,
    control: bool,
    secret: Arc<String>,
}

impl server::Handler for Server {
    type Error = russh::Error;

    async fn auth_password(
        &mut self,
        user: &str,
        password: &str,
    ) -> Result<server::Auth, Self::Error> {
        if !self.control {
            self.end
                .stats
                .password_logins
                .fetch_add(1, Ordering::Relaxed);
        }
        Ok(
            if (self.control || self.end.mode == Mode::Password)
                && user == self.end.user
                && password == self.secret.as_str()
            {
                server::Auth::Accept
            } else {
                server::Auth::Reject {
                    proceed_with_methods: None,
                    partial_success: false,
                }
            },
        )
    }

    async fn auth_publickey_offered(
        &mut self,
        _: &str,
        _: server::PublicKeyOffer<'_>,
    ) -> Result<server::Auth, Self::Error> {
        if !self.control && self.end.mode == Mode::StalledLogin {
            self.end.stats.blocked.notify_one();
            return std::future::pending().await;
        }
        Ok(server::Auth::Accept)
    }

    async fn auth_publickey(
        &mut self,
        user: &str,
        key: server::VerifiedPublicKey<'_>,
    ) -> Result<server::Auth, Self::Error> {
        Ok(
            if (self.control || !matches!(self.end.mode, Mode::Denied | Mode::Password))
                && user == self.end.user
                && self.end.key.key_data() == key.public_key.key_data()
            {
                server::Auth::Accept
            } else {
                server::Auth::Reject {
                    proceed_with_methods: None,
                    partial_success: false,
                }
            },
        )
    }

    async fn channel_open_session(
        &mut self,
        ch: russh::Channel<server::Msg>,
        reply: server::ChannelOpenHandle,
        _: &mut server::Session,
    ) -> Result<(), Self::Error> {
        self.channels.insert(ch.id(), ch);
        reply.accept().await;
        Ok(())
    }

    async fn streamlocal_forward(
        &mut self,
        path: &str,
        s: &mut server::Session,
    ) -> Result<bool, Self::Error> {
        assert!(self.control);
        if self.end.mode == Mode::NoSocket {
            return Ok(false);
        }
        let (work, nonce) = path
            .strip_prefix("/tmp/pagashell-sftp.")
            .unwrap()
            .split_once("/agent-")
            .unwrap();
        assert!(work.len() == 10 && work.bytes().all(|c| c.is_ascii_alphanumeric()));
        assert!(nonce.len() == 32 && nonce.bytes().all(|c| c.is_ascii_hexdigit()));
        let listener = tokio::net::UnixListener::bind(path).unwrap();
        let handle = s.handle();
        let name = path.to_owned();
        let task = tokio::spawn(async move {
            let (mut socket, _) = listener.accept().await.unwrap();
            if let Ok(channel) = handle.channel_open_forwarded_streamlocal(name).await {
                let _ =
                    tokio::io::copy_bidirectional(&mut socket, &mut channel.into_stream()).await;
            }
        });
        self.end.stats.forwards.fetch_add(1, Ordering::Relaxed);
        self.sockets
            .insert(path.into(), tokio_util::task::AbortOnDropHandle::new(task));
        Ok(true)
    }

    async fn cancel_streamlocal_forward(
        &mut self,
        path: &str,
        _: &mut server::Session,
    ) -> Result<bool, Self::Error> {
        if self.sockets.remove(path).is_some() {
            self.end.stats.revocations.fetch_add(1, Ordering::Release);
            return Ok(true);
        }
        Ok(false)
    }

    async fn subsystem_request(
        &mut self,
        id: russh::ChannelId,
        name: &str,
        s: &mut server::Session,
    ) -> Result<(), Self::Error> {
        assert_eq!(name, "sftp");
        let ch = self.channels.remove(&id).unwrap();
        s.channel_success(id)?;
        if !self.control {
            self.end.stats.subsystems.fetch_add(1, Ordering::Relaxed);
        }
        tokio::spawn(russh_sftp::server::run(
            ch.into_stream(),
            Files {
                end: self.end.clone(),
                direct: !self.control,
            },
        ));
        Ok(())
    }

    async fn exec_request(
        &mut self,
        id: russh::ChannelId,
        cmd: &[u8],
        s: &mut server::Session,
    ) -> Result<(), Self::Error> {
        let program = include_str!("sftp_direct.sh").replace("\r\n", "\n");
        assert!(self.control);
        if self.end.mode == Mode::NoExec {
            s.channel_failure(id)?;
            return Ok(());
        }
        assert_eq!(
            cmd,
            format!("exec sh -c '{}'", program.replace('\'', "'\\''")).as_bytes()
        );
        let ch = self.channels.remove(&id).unwrap();
        s.channel_success(id)?;
        let handle = s.handle();
        self.end.stats.execs.fetch_add(1, Ordering::SeqCst);
        // Run only this compiled-in script, never client-supplied commands.
        // Ignore this machine's identity files and SSH agent completely.
        let script =
            format!("sftp() {{ exec /usr/bin/sftp -oIdentityFile=none \"$@\"; }}\n{program}");
        let mut child = tokio::process::Command::new("/bin/sh")
            .args(["-c", &script])
            .env_clear()
            .env("PATH", "/usr/bin:/bin")
            .env("SSH_AUTH_SOCK", &self.end.agent.endpoint)
            .kill_on_drop(true)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .unwrap();
        let stats = self.end.stats.clone();
        stats.clients.fetch_add(1, Ordering::SeqCst);
        tokio::spawn(async move {
            let (mut reader, mut writer) = tokio::io::split(ch.into_stream());
            let mut stdin = child.stdin.take().unwrap();
            let mut stdout = child.stdout.take().unwrap();
            let mut stderr = child.stderr.take().unwrap();
            let errors = handle.clone();
            let diagnostics = tokio::spawn(async move {
                let mut buffer = [0; 512];
                while let Ok(n) = stderr.read(&mut buffer).await {
                    if n == 0
                        || errors
                            .extended_data(id, 1, buffer[..n].to_vec())
                            .await
                            .is_err()
                    {
                        break;
                    }
                }
            });
            let input = tokio::spawn(async move {
                let _ = tokio::io::copy(&mut reader, &mut stdin).await;
            });
            let _ = tokio::io::copy(&mut stdout, &mut writer).await;
            let status = child.wait().await.unwrap();
            let _ = diagnostics.await;
            stats.clients.fetch_sub(1, Ordering::SeqCst);
            let _ = handle
                .exit_status_request(id, status.code().unwrap_or(255) as u32)
                .await;
            let _ = handle.close(id).await;
            input.abort();
        });
        Ok(())
    }
}

struct Service {
    session: u32,
    task: JoinHandle<()>,
    stats: Arc<Stats>,
    path: PathBuf,
}

struct Listening {
    port: u16,
    fingerprint: String,
    task: JoinHandle<()>,
    stats: Arc<Stats>,
}

// russh's test server does not advertise OpenSSH host-bound authentication.
// Use inetd mode on an already accepted loopback socket, restricted to SFTP
// and this test's sole ephemeral identity. No system SSH config is changed.
fn fixture_user() -> String {
    let name = std::process::Command::new("/usr/bin/id")
        .arg("-un")
        .output()
        .unwrap();
    let user = String::from_utf8(name.stdout).unwrap().trim().to_owned();
    assert!(
        !user.is_empty()
            && user
                .bytes()
                .all(|c| c.is_ascii_alphanumeric() || b"_-.".contains(&c))
    );
    user
}

struct HostboundFixture {
    directory: tempfile::TempDir,
    _agent: TestAgent,
}

impl HostboundFixture {
    async fn new(host: &PrivateKey, login: &PublicKey) -> Self {
        let directory = tempfile::tempdir().unwrap();
        let agent = TestAgent::start(std::slice::from_ref(host)).await;
        let dir = directory.path();
        // sshd also probes the public host file as a private key on startup.
        use std::os::unix::fs::PermissionsExt;
        std::fs::write(
            dir.join("host.pub"),
            host.public_key().to_openssh().unwrap(),
        )
        .unwrap();
        std::fs::set_permissions(dir.join("host.pub"), std::fs::Permissions::from_mode(0o600))
            .unwrap();
        let mut public = login.clone();
        public.set_comment("");
        std::fs::write(
            dir.join("login.pub"),
            format!("restrict {}\n", public.to_openssh().unwrap()),
        )
        .unwrap();
        let config = format!(
            "HostKey {}/host.pub\nHostKeyAgent {}\nAuthorizedKeysFile {}/login.pub\n\
             AllowUsers {}@127.0.0.1\nAuthenticationMethods publickey\nPasswordAuthentication no\n\
             KbdInteractiveAuthentication no\nDisableForwarding yes\nPermitTTY no\nPermitUserRC no\n\
             ForceCommand internal-sftp\nSubsystem sftp internal-sftp\n\
             LoginGraceTime 10\nLogLevel ERROR\nUseDNS no\n",
            dir.display(), agent.endpoint, dir.display(), fixture_user(),
        );
        std::fs::write(dir.join("config"), config).unwrap();
        Self {
            directory,
            _agent: agent,
        }
    }

    async fn run(&self, socket: tokio::net::TcpStream) {
        use std::os::fd::OwnedFd;
        let socket = socket.into_std().unwrap();
        socket.set_nonblocking(false).unwrap();
        let mut child = tokio::process::Command::new("/usr/sbin/sshd")
            .args(["-i", "-e", "-f"])
            .arg(self.directory.path().join("config"))
            .stdin(OwnedFd::from(socket.try_clone().unwrap()))
            .stdout(OwnedFd::from(socket))
            .kill_on_drop(true)
            .spawn()
            .unwrap();
        let _ = child.wait().await;
    }
}

impl Listening {
    async fn start(
        path: PathBuf,
        user: &str,
        mode: Mode,
        agent: Arc<TestAgent>,
        key: PublicKey,
        password: String,
    ) -> Self {
        let listener = TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
        let port = listener.local_addr().unwrap().port();
        let stats = Arc::new(Stats::default());
        let end = Endpoint {
            path,
            user: user.to_owned(),
            mode,
            stats: stats.clone(),
            key,
            agent,
        };
        let secret = Arc::new(password);
        let host_key = ephemeral_key();
        let fingerprint = host_key
            .public_key()
            .fingerprint(HashAlg::Sha256)
            .to_string();
        let task = tokio::spawn(async move {
            let hostbound = if mode == Mode::Hostbound {
                Some(Arc::new(HostboundFixture::new(&host_key, &end.key).await))
            } else {
                None
            };
            let mut config = test_server_config(host_key);
            config.auth_rejection_time = Duration::ZERO;
            let config = Arc::new(config);
            let server = |control| Server {
                channels: HashMap::new(),
                sockets: HashMap::new(),
                end: end.clone(),
                control,
                secret: secret.clone(),
            };
            let (socket, _) = listener.accept().await.unwrap();
            let mut control = server::run_stream(config.clone(), socket, server(true))
                .await
                .unwrap();
            loop {
                let (socket, _) = tokio::select! {
                    _ = &mut control => return,
                    result = listener.accept() => result.unwrap(),
                };
                end.stats.transports.fetch_add(1, Ordering::Relaxed);
                if let Some(fixture) = hostbound.clone() {
                    tokio::spawn(async move { fixture.run(socket).await });
                    continue;
                }
                let server = server(false);
                let config = if mode == Mode::ChangedKey {
                    Arc::new(test_server_config(ephemeral_key()))
                } else {
                    config.clone()
                };
                let stats = end.stats.clone();
                tokio::spawn(async move {
                    if let Ok(mut connection) = server::run_stream(config, socket, server).await {
                        tokio::select! {
                            _ = &mut connection => {}
                            _ = stats.disconnect.notified() => {
                                let _ = connection.handle().disconnect(Disconnect::ByApplication, String::new(), "en".into()).await;
                                let _ = connection.await;
                                stats.dropped.notify_one();
                            }
                        }
                    }
                });
            }
        });
        Self {
            port,
            fingerprint,
            task,
            stats,
        }
    }
}

impl Service {
    async fn start(
        path: PathBuf,
        user: &'static str,
        mode: Mode,
        agent: Arc<TestAgent>,
        key: PublicKey,
    ) -> Self {
        let mut secret = [0; 32];
        getrandom::fill(&mut secret).unwrap();
        Self::with_login(
            path,
            user,
            mode,
            agent,
            key,
            Credentials::Password(hex::encode(secret)),
        )
        .await
    }

    async fn with_login(
        path: PathBuf,
        user: &str,
        mode: Mode,
        agent: Arc<TestAgent>,
        key: PublicKey,
        credentials: Credentials,
    ) -> Self {
        let password = match &credentials {
            Credentials::Password(secret) => secret.clone(),
            _ => String::new(),
        };
        let Listening {
            port,
            fingerprint,
            task,
            stats,
        } = Listening::start(path.clone(), user, mode, agent, key, password).await;
        let handshake = ssh_handshake("127.0.0.1".into(), port).await.unwrap();
        assert_eq!(handshake.fingerprint, fingerprint);
        let session = authenticate(
            handshake.session_id,
            handshake.fingerprint,
            user.into(),
            credentials,
        )
        .await
        .unwrap();
        Self {
            session,
            task,
            stats,
            path,
        }
    }

    fn file(&self) -> (u32, &str) {
        (self.session, self.path.to_str().unwrap())
    }

    async fn close(self) {
        ssh_disconnect(self.session).await.unwrap();
        self.task.abort();
    }
}

pub(super) async fn flutter_fixture(password: String, bytes: Vec<u8>, pull: bool) {
    use std::io::Write;
    let directory = tempfile::tempdir().unwrap();
    let from = directory.path().join("源文件.txt");
    let to = directory.path().join("copy.txt");
    std::fs::write(&from, &bytes).unwrap();
    std::fs::write(&to, []).unwrap();
    let method = std::env::var("PAGASHELL_COPY_FIXTURE_LOGIN").unwrap_or_default();
    let login = ephemeral_key();
    let public = if method == "private" {
        PublicKey::from_openssh(&std::env::var("PAGASHELL_COPY_FIXTURE_PUBLIC").unwrap()).unwrap()
    } else {
        login.public_key().clone()
    };
    let local = Arc::new(TestAgent::start(&[login]).await);
    let agent = if method == "native" || method == "manual" || method.is_empty() {
        local.clone()
    } else {
        Arc::new(TestAgent::start(&[]).await)
    };
    if method == "agent" {
        println!(
            "COPY_AGENT {}",
            serde_json::to_string(&local.endpoint).unwrap()
        );
    }
    let mut servers = Vec::new();
    let user = if matches!(method.as_str(), "agent" | "private") {
        let user = fixture_user();
        println!("COPY_USER {}", serde_json::to_string(&user).unwrap());
        user
    } else {
        "fixture".to_owned()
    };
    for (role, path) in [("source", &from), ("target", &to)] {
        let mode = if matches!(method.as_str(), "agent" | "private") && (role == "source") == pull {
            Mode::Hostbound
        } else if matches!(method.as_str(), "password" | "disabled") {
            Mode::Password
        } else if pull && role == "source" && method != "agent" {
            Mode::NoExec
        } else {
            Mode::Normal
        };
        let server = Listening::start(
            path.clone(),
            &user,
            mode,
            agent.clone(),
            public.clone(),
            password.clone(),
        )
        .await;
        println!(
            "COPY_FIXTURE {role} {} {} {}",
            server.port,
            server.fingerprint,
            serde_json::to_string(path).unwrap()
        );
        servers.push(server);
    }
    std::io::stdout().flush().unwrap();
    tokio::time::timeout(Duration::from_secs(45), async {
        for (index, server) in servers.into_iter().enumerate() {
            server.task.await.unwrap();
            if method == "disabled" || method == "manual" {
                assert_eq!(server.stats.password_logins.load(Ordering::Relaxed), 0);
                assert!(server.stats.direct.lock().unwrap().is_empty());
                if method == "manual" && index == 1 {
                    assert_eq!(server.stats.transports.load(Ordering::Relaxed), 1);
                    assert_eq!(server.stats.subsystems.load(Ordering::Relaxed), 1);
                }
                if index == 0 {
                    assert!(server.stats.app_reads.load(Ordering::Relaxed) > 0);
                } else {
                    assert!(!server.stats.app_writes.lock().unwrap().is_empty());
                }
            } else {
                assert_eq!(server.stats.app_reads.load(Ordering::Relaxed), 0);
                assert!(server.stats.app_writes.lock().unwrap().is_empty());
                if method != "password" && (index == 0) == pull {
                    assert_eq!(server.stats.transports.load(Ordering::Relaxed), 1);
                }
                if method == "password" {
                    assert_eq!(
                        server.stats.password_logins.load(Ordering::Relaxed),
                        usize::from((index == 0) == pull)
                    );
                }
            }
        }
    })
    .await
    .unwrap();
    assert!(std::fs::read(to).unwrap() == bytes);
}

async fn pair(from: PathBuf, to: PathBuf, source: Mode, target: Mode) -> (Service, Service) {
    let login = ephemeral_key();
    let public = login.public_key().clone();
    let agent = Arc::new(TestAgent::start(&[login]).await);
    let a = Service::start(from, "source", source, agent.clone(), public.clone()).await;
    let b = Service::start(to, "target", target, agent, public).await;
    (a, b)
}

async fn copy(a: &Service, b: &Service, resume: bool) -> Vec<TransferProgress> {
    authorized_copy(a, b, resume, None).await
}

async fn preconnect(a: &Service, b: &Service, refresh: bool) -> SftpCopyRoute {
    let mut route = None;
    sftp_copy::Link::watch(
        a.session,
        b.session,
        refresh,
        CancellationToken::new(),
        |value| {
            route = Some(value);
            false
        },
    )
    .await
    .unwrap();
    route.unwrap()
}

#[tokio::test]
async fn preconnect_slow_route_does_not_serialize_two_login_timeouts() {
    for (source, expected) in [
        (Mode::Normal, SftpCopyRoute::DirectPull),
        (Mode::StalledLogin, SftpCopyRoute::RelayUnreachable),
    ] {
        let dir = tempfile::tempdir().unwrap();
        let (a, b) = pair(
            dir.path().join("a"),
            dir.path().join("b"),
            source,
            Mode::StalledLogin,
        )
        .await;
        let started = std::time::Instant::now();
        let route = preconnect(&a, &b, false).await;
        let elapsed = started.elapsed();
        eprintln!("stalled forward, reverse {source:?}: {route:?} in {elapsed:?}");
        assert_eq!(route, expected);
        assert!(elapsed < Duration::from_secs(if source == Mode::Normal { 3 } else { 6 }));
        assert_eq!(a.stats.clients.load(Ordering::SeqCst), 0);
        assert!(!a.path.exists() && !b.path.exists());
        assert_eq!(preconnect(&a, &b, false).await, expected);
        assert_eq!(a.stats.execs.load(Ordering::SeqCst), 1);
        assert_eq!(b.stats.execs.load(Ordering::SeqCst), 1);
        b.close().await;
        a.close().await;
    }
}

#[tokio::test]
async fn preconnect_opens_one_transport_before_files_exist_and_reuses_the_subsystem() {
    let dir = tempfile::tempdir().unwrap();
    let (a, b) = pair(
        dir.path().join("a"),
        dir.path().join("b"),
        Mode::Normal,
        Mode::Normal,
    )
    .await;
    let (forward, reverse) =
        tokio::join!(biased; preconnect(&a, &b, false), preconnect(&b, &a, false));
    assert_eq!(forward, SftpCopyRoute::DirectPush);
    assert_eq!(reverse, SftpCopyRoute::DirectPull);
    assert!(!a.path.exists() && !b.path.exists());
    assert_eq!(a.stats.clients.load(Ordering::Relaxed), 1);
    assert_eq!(b.stats.subsystems.load(Ordering::Relaxed), 1);
    for (src, dst, expected) in [
        (&a, &b, SftpCopyRoute::DirectPush),
        (&b, &a, SftpCopyRoute::DirectPull),
        (&a, &b, SftpCopyRoute::DirectPush),
    ] {
        std::fs::write(&src.path, payload(123457)).unwrap();
        std::fs::write(&dst.path, []).unwrap();
        let events = copy(src, dst, false).await;
        assert_eq!(events.last().unwrap().route, Some(expected));
    }
    assert_eq!(a.stats.execs.load(Ordering::Relaxed), 1);
    assert_eq!(b.stats.execs.load(Ordering::Relaxed), 0);
    assert_eq!(b.stats.transports.load(Ordering::Relaxed), 1);
    assert_eq!(b.stats.subsystems.load(Ordering::Relaxed), 1);
    assert!(a.stats.app_writes.lock().unwrap().is_empty());
    assert!(b.stats.app_writes.lock().unwrap().is_empty());
    b.close().await;
    assert_eq!(a.stats.clients.load(Ordering::SeqCst), 0);
    assert_eq!(
        session_data(a.session, |s| s.copy_links.len()).await,
        Some(0)
    );
    a.close().await;
}

#[tokio::test]
async fn changed_file_rejected_before_put_does_not_close_the_authenticated_link() {
    let dir = tempfile::tempdir().unwrap();
    let (a, b) = pair(
        dir.path().join("a"),
        dir.path().join("b"),
        Mode::ChangedBeforeCommand,
        Mode::Normal,
    )
    .await;
    assert_eq!(preconnect(&a, &b, false).await, SftpCopyRoute::DirectPush);
    std::fs::write(&a.path, payload(53001)).unwrap();
    std::fs::write(&b.path, []).unwrap();
    let error = sftp_copy::copy_between(
        a.file(),
        b.file(),
        false,
        false,
        None,
        None,
        &CancellationToken::new(),
        &|_| {},
    )
    .await
    .unwrap_err();
    assert!(error.to_string().contains("文件已变化"));
    assert!(b.stats.direct.lock().unwrap().is_empty());
    assert!(b.stats.app_writes.lock().unwrap().is_empty());
    assert_eq!(
        copy(&a, &b, false).await.last().unwrap().route,
        Some(SftpCopyRoute::DirectPush)
    );
    assert_eq!(b.stats.transports.load(Ordering::Relaxed), 1);
    assert_eq!(b.stats.subsystems.load(Ordering::Relaxed), 1);
    b.close().await;
    a.close().await;
}

#[tokio::test]
async fn unused_link_expires_but_an_observed_pair_and_its_files_survive_idle_checks() {
    let dir = tempfile::tempdir().unwrap();
    let (a, b) = pair(
        dir.path().join("a"),
        dir.path().join("b"),
        Mode::Normal,
        Mode::Normal,
    )
    .await;
    let (tx, mut rx) = mpsc::unbounded_channel();
    let cancel = CancellationToken::new();
    let observer = tokio::spawn(sftp_copy::Link::watch(
        a.session,
        b.session,
        false,
        cancel.clone(),
        move |r| tx.send(r).is_ok(),
    ));
    assert_eq!(rx.recv().await, Some(SftpCopyRoute::DirectPush));
    let link = session_data(a.session, |s| s.copy_links[&b.session].clone())
        .await
        .unwrap();
    tokio::time::pause();
    tokio::time::advance(Duration::from_secs(75)).await;
    tokio::time::resume();
    std::fs::write(&a.path, payload(10008)).unwrap();
    std::fs::write(&b.path, []).unwrap();
    assert_eq!(
        copy(&a, &b, false).await.last().unwrap().route,
        Some(SftpCopyRoute::DirectPush)
    );
    cancel.cancel();
    observer.await.unwrap().unwrap();
    assert_eq!(preconnect(&b, &a, false).await, SftpCopyRoute::DirectPull);
    assert_eq!(b.stats.transports.load(Ordering::Relaxed), 1);
    // A recently used link is allowed one extra idle period.
    for _ in 0..2 {
        tokio::time::pause();
        tokio::time::advance(Duration::from_secs(75)).await;
        tokio::time::resume();
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    link.wait_closed().await;
    assert_eq!(
        session_data(a.session, |s| s.copy_links.len()).await,
        Some(0)
    );
    assert_eq!(
        session_data(b.session, |s| s.copy_links.len()).await,
        Some(0)
    );
    assert_eq!(a.stats.clients.load(Ordering::SeqCst), 0);
    assert_eq!(preconnect(&a, &b, false).await, SftpCopyRoute::DirectPush);
    assert_eq!(b.stats.transports.load(Ordering::Relaxed), 2);
    b.close().await;
    a.close().await;
}

#[tokio::test]
async fn cancelling_an_unobserved_preconnection_stops_login_and_never_touches_files() {
    let dir = tempfile::tempdir().unwrap();
    let (a, b) = pair(
        dir.path().join("a"),
        dir.path().join("b"),
        Mode::Normal,
        Mode::StalledLogin,
    )
    .await;
    let cancel = CancellationToken::new();
    let observer = tokio::spawn(sftp_copy::Link::watch(
        a.session,
        b.session,
        false,
        cancel.clone(),
        |_| panic!("stale route"),
    ));
    tokio::time::timeout(Duration::from_secs(5), b.stats.blocked.notified())
        .await
        .unwrap();
    let link = session_data(a.session, |s| s.copy_links[&b.session].clone())
        .await
        .unwrap();
    cancel.cancel();
    observer.await.unwrap().unwrap();
    link.wait_closed().await;
    assert_eq!(a.stats.clients.load(Ordering::SeqCst), 0);
    assert_eq!(b.stats.execs.load(Ordering::SeqCst), 0);
    assert!(!a.path.exists() && !b.path.exists());
    b.close().await;
    a.close().await;
}

#[tokio::test]
async fn manual_relay_skips_login_and_password_even_with_a_ready_link() {
    let dir = tempfile::tempdir().unwrap();
    let (a, b) = pair(
        dir.path().join("a"),
        dir.path().join("b"),
        Mode::Normal,
        Mode::Normal,
    )
    .await;
    std::fs::write(&a.path, payload(117551)).unwrap();
    for prepared in [false, true] {
        if prepared {
            assert_eq!(preconnect(&a, &b, false).await, SftpCopyRoute::DirectPush);
        }
        std::fs::write(&b.path, []).unwrap();
        let events = StdMutex::new(Vec::new());
        sftp_copy::copy_between(
            a.file(),
            b.file(),
            false,
            true,
            Some((b.session, String::from("must never be used").into())),
            None,
            &CancellationToken::new(),
            &|p| events.lock().unwrap().push(p),
        )
        .await
        .unwrap();
        assert_eq!(
            events.into_inner().unwrap().last().unwrap().route,
            Some(SftpCopyRoute::RelayManual)
        );
        assert_eq!(
            std::fs::read(&a.path).unwrap(),
            std::fs::read(&b.path).unwrap()
        );
        assert_eq!(
            b.stats.transports.load(Ordering::Relaxed),
            usize::from(prepared)
        );
        assert_eq!(a.stats.execs.load(Ordering::Relaxed), usize::from(prepared));
        assert!(b.stats.direct.lock().unwrap().is_empty());
        assert!(!b.stats.app_writes.lock().unwrap().is_empty());
    }
    // Switching back to automatic retries failures, but must not redial a
    // healthy client. Copy in the other direction on that same connection.
    assert_eq!(preconnect(&a, &b, true).await, SftpCopyRoute::DirectPush);
    std::fs::write(&a.path, []).unwrap();
    let events = copy(&b, &a, false).await;
    assert_eq!(
        events.last().unwrap().route,
        Some(SftpCopyRoute::DirectPull)
    );
    assert_eq!(std::fs::read(&a.path).unwrap(), payload(117551));
    assert_eq!(a.stats.execs.load(Ordering::Relaxed), 1);
    assert_eq!(b.stats.transports.load(Ordering::Relaxed), 1);
    a.close().await;
    b.close().await;
}

#[tokio::test]
async fn idle_disconnect_notifies_the_panel_relays_without_redial_and_allows_refresh() {
    let dir = tempfile::tempdir().unwrap();
    let (a, b) = pair(
        dir.path().join("a"),
        dir.path().join("b"),
        Mode::Normal,
        Mode::Normal,
    )
    .await;
    let (tx, mut rx) = mpsc::unbounded_channel();
    let observer = tokio::spawn(sftp_copy::Link::watch(
        a.session,
        b.session,
        false,
        CancellationToken::new(),
        move |r| tx.send(r).is_ok(),
    ));
    assert_eq!(rx.recv().await, Some(SftpCopyRoute::DirectPush));
    b.stats.disconnect.notify_one();
    tokio::time::timeout(Duration::from_secs(3), b.stats.dropped.notified())
        .await
        .unwrap();
    tokio::time::pause();
    tokio::time::advance(Duration::from_secs(21)).await;
    tokio::time::resume();
    let route = tokio::time::timeout(Duration::from_secs(5), rx.recv())
        .await
        .unwrap();
    assert_eq!(route, Some(SftpCopyRoute::RelayInterrupted));
    observer.await.unwrap().unwrap();
    std::fs::write(&a.path, payload(11999)).unwrap();
    std::fs::write(&b.path, []).unwrap();
    let events = copy(&a, &b, false).await;
    assert_eq!(events.last().unwrap().route, route);
    assert_eq!(b.stats.transports.load(Ordering::Relaxed), 1);
    assert_eq!(preconnect(&a, &b, true).await, SftpCopyRoute::DirectPush);
    assert_eq!(b.stats.transports.load(Ordering::Relaxed), 2);
    a.close().await;
    b.close().await;
}

async fn authorized_copy(
    a: &Service,
    b: &Service,
    resume: bool,
    authorization: Option<(u32, zeroize::Zeroizing<String>)>,
) -> Vec<TransferProgress> {
    let events = StdMutex::new(Vec::new());
    let result = tokio::time::timeout(
        Duration::from_secs(25),
        sftp_copy::copy_between(
            a.file(),
            b.file(),
            resume,
            false,
            authorization,
            None,
            &CancellationToken::new(),
            &|e| events.lock().unwrap().push(e),
        ),
    )
    .await
    .unwrap();
    let events = events.into_inner().unwrap();
    assert!(result.is_ok(), "{result:?} {events:?}");
    assert!(events.last().unwrap().completed);
    assert_eq!(
        std::fs::read(&a.path).unwrap(),
        std::fs::read(&b.path).unwrap()
    );
    events
}

#[tokio::test]
#[ignore = "requires local OpenSSH sshd with host-bound authentication"]
async fn local_identity_authenticates_both_directions_without_remote_keys() {
    use russh::keys::ssh_key::LineEnding;
    for use_agent in [false, true] {
        let key = ephemeral_key();
        let local = TestAgent::start(&[ephemeral_key(), key.clone()]).await;
        let remote = Arc::new(TestAgent::start(&[]).await);
        let dir = tempfile::tempdir().unwrap();
        let initiator = Service::start(
            dir.path().join("initiator"),
            "alice",
            Mode::Normal,
            remote.clone(),
            ephemeral_key().public_key().clone(),
        )
        .await;
        let login = if use_agent {
            Credentials::Agent {
                endpoint: Some(local.endpoint.clone()),
                key_fingerprint: None,
            }
        } else {
            Credentials::PrivateKey {
                encoded: key.to_openssh(LineEnding::LF).unwrap().to_string(),
                passphrase: None,
            }
        };
        let peer = Service::with_login(
            dir.path().join("peer"),
            &fixture_user(),
            Mode::Hostbound,
            remote.clone(),
            key.public_key().clone(),
            login,
        )
        .await;
        let initial = local.signatures();
        assert_eq!(
            preconnect(&initiator, &peer, false).await,
            SftpCopyRoute::DirectPush
        );
        assert_eq!(peer.stats.transports.load(Ordering::Relaxed), 1);
        for (a, b, expected) in [
            (&initiator, &peer, SftpCopyRoute::DirectPush),
            (&peer, &initiator, SftpCopyRoute::DirectPull),
        ] {
            std::fs::write(&a.path, payload(133753)).unwrap();
            std::fs::write(&b.path, []).unwrap();
            let events = copy(a, b, false).await;
            assert_eq!(
                events.last().unwrap().route,
                Some(expected),
                "agent={use_agent}"
            );
            assert_eq!(peer.stats.execs.load(Ordering::Relaxed), 0);
            assert_eq!(initiator.stats.forwards.load(Ordering::Relaxed), 1);
            assert_eq!(initiator.stats.revocations.load(Ordering::Acquire), 1);
            assert_eq!(a.stats.app_reads.load(Ordering::Relaxed), 0);
            assert!(b.stats.app_writes.lock().unwrap().is_empty());
        }
        assert_eq!(remote.signatures(), 0);
        assert_eq!(peer.stats.transports.load(Ordering::Relaxed), 1);
        assert_eq!(local.signatures() - initial, if use_agent { 1 } else { 0 });
        peer.close().await;
        initiator.close().await;
    }
}

#[tokio::test]
async fn denied_forward_unbound_server_and_changed_host_never_sign_or_send_password() {
    for (source_mode, target_mode, forwards) in [
        (Mode::NoSocket, Mode::Normal, 0),
        (Mode::Normal, Mode::Normal, 1),
        (Mode::Normal, Mode::ChangedKey, 1),
    ] {
        let key = ephemeral_key();
        let local = TestAgent::start(std::slice::from_ref(&key)).await;
        let remote = Arc::new(TestAgent::start(&[]).await);
        let dir = tempfile::tempdir().unwrap();
        let a = Service::start(
            dir.path().join("a"),
            "alice",
            source_mode,
            remote.clone(),
            ephemeral_key().public_key().clone(),
        )
        .await;
        let b = Service::with_login(
            dir.path().join("b"),
            "bob",
            target_mode,
            remote,
            key.public_key().clone(),
            Credentials::Agent {
                endpoint: Some(local.endpoint.clone()),
                key_fingerprint: None,
            },
        )
        .await;
        std::fs::write(&a.path, payload(23005)).unwrap();
        std::fs::write(&b.path, []).unwrap();
        assert_eq!(local.signatures(), 1);
        let events = copy(&a, &b, false).await;
        assert_eq!(
            events.last().unwrap().route,
            Some(SftpCopyRoute::RelayUnreachable)
        );
        assert_eq!(local.signatures(), 1);
        assert_eq!(a.stats.forwards.load(Ordering::Relaxed), forwards);
        assert_eq!(a.stats.revocations.load(Ordering::Acquire), forwards);
        assert_eq!(a.stats.password_logins.load(Ordering::Relaxed), 0);
        assert_eq!(b.stats.password_logins.load(Ordering::Relaxed), 0);
        assert!(!b.stats.app_writes.lock().unwrap().is_empty());
        a.close().await;
        b.close().await;
    }
}

#[tokio::test]
async fn cancellations_revoke_only_their_own_signing_socket() {
    let dir = tempfile::tempdir().unwrap();
    let key = ephemeral_key();
    let local = TestAgent::start(std::slice::from_ref(&key)).await;
    let remote = Arc::new(TestAgent::start(&[]).await);
    let a = Service::start(
        dir.path().join("source"),
        "alice",
        Mode::Normal,
        remote.clone(),
        ephemeral_key().public_key().clone(),
    )
    .await;
    let target = |name: &'static str| {
        Service::with_login(
            dir.path().join(name),
            name,
            Mode::StalledLogin,
            remote.clone(),
            key.public_key().clone(),
            Credentials::Agent {
                endpoint: Some(local.endpoint.clone()),
                key_fingerprint: None,
            },
        )
    };
    let (b, c) = tokio::join!(target("bob"), target("carol"));
    std::fs::write(&a.path, payload(8193)).unwrap();
    std::fs::write(&b.path, []).unwrap();
    std::fs::write(&c.path, []).unwrap();
    let first = CancellationToken::new();
    let second = CancellationToken::new();
    let one = sftp_copy::copy_between(
        a.file(),
        b.file(),
        false,
        false,
        None,
        None,
        &first,
        &|_| {},
    );
    let two = sftp_copy::copy_between(
        a.file(),
        c.file(),
        false,
        false,
        None,
        None,
        &second,
        &|_| {},
    );
    let stop = async {
        tokio::join!(b.stats.blocked.notified(), c.stats.blocked.notified());
        assert_eq!(a.stats.forwards.load(Ordering::Acquire), 2);
        first.cancel();
        while a.stats.revocations.load(Ordering::Acquire) < 1
            || a.stats.clients.load(Ordering::Acquire) == 2
        {
            tokio::task::yield_now().await;
        }
        assert_eq!(a.stats.revocations.load(Ordering::Acquire), 1);
        assert_eq!(a.stats.clients.load(Ordering::Acquire), 1);
        second.cancel();
        while a.stats.revocations.load(Ordering::Acquire) < 2 {
            tokio::task::yield_now().await;
        }
    };
    let (left, right, _) = tokio::time::timeout(Duration::from_secs(6), async {
        tokio::join!(one, two, stop)
    })
    .await
    .unwrap();
    assert!(left.unwrap_err().to_string().contains("已取消"));
    assert!(right.unwrap_err().to_string().contains("已取消"));
    assert_eq!(local.signatures(), 2);
    assert_eq!(a.stats.clients.load(Ordering::Acquire), 0);
    assert!(b.stats.app_writes.lock().unwrap().is_empty());
    assert!(c.stats.app_writes.lock().unwrap().is_empty());
    a.close().await;
    b.close().await;
    c.close().await;
}

#[tokio::test]
async fn only_an_explicit_password_grant_can_override_a_cached_relay() {
    let remote = Arc::new(TestAgent::start(&[]).await);
    let dir = tempfile::tempdir().unwrap();
    let make = |user: &'static str, suffix: &str| {
        let password = format!("$() ' \" \\  {} ", suffix.repeat(16));
        (
            password.clone(),
            Service::with_login(
                dir.path().join(user),
                user,
                Mode::Password,
                remote.clone(),
                ephemeral_key().public_key().clone(),
                Credentials::Password(password),
            ),
        )
    };
    let (first, source) = make("alice", "x");
    let (second, target) = make("bob", "y");
    let a = source.await;
    let b = target.await;
    std::fs::write(&a.path, payload(78102)).unwrap();
    for (authorization, expected) in [
        (None, SftpCopyRoute::RelayUnreachable),
        (Some((0, second.clone())), SftpCopyRoute::RelayUnreachable),
        (
            Some((b.session, "multi\nline".into())),
            SftpCopyRoute::RelayUnreachable,
        ),
        (Some((b.session, second)), SftpCopyRoute::DirectPush),
        (Some((a.session, first)), SftpCopyRoute::DirectPull),
        (None, SftpCopyRoute::RelayUnreachable),
    ] {
        std::fs::write(&b.path, []).unwrap();
        let events =
            authorized_copy(&a, &b, false, authorization.map(|(id, p)| (id, p.into()))).await;
        assert_eq!(events.last().unwrap().route, Some(expected));
    }
    assert_eq!(a.stats.password_logins.load(Ordering::Relaxed), 1);
    assert_eq!(b.stats.password_logins.load(Ordering::Relaxed), 1);
    a.close().await;
    b.close().await;
}

#[tokio::test]
async fn openssh_push_and_pull_use_existing_ssh_ports_and_skip_relay() {
    let dir = tempfile::tempdir().unwrap();
    let from = dir.path().join("源 $() ' \"test\".bin");
    let to = dir.path().join("复制 ' # file.bin");
    let bytes = payload(2 * 1024 * 1024 + 5);
    std::fs::write(&from, &bytes).unwrap();
    for push in [true, false] {
        let (a, b) = pair(
            from.clone(),
            to.clone(),
            Mode::Normal,
            if push { Mode::Normal } else { Mode::Denied },
        )
        .await;
        for prefix in [0, 19138] {
            std::fs::write(&to, &bytes[..prefix]).unwrap();
            let events = copy(&a, &b, prefix != 0).await;
            let route = if push {
                SftpCopyRoute::DirectPush
            } else {
                SftpCopyRoute::DirectPull
            };
            assert_eq!(events.last().unwrap().route, Some(route), "{events:?}");
            let connected = if push { &b } else { &a };
            let direct = std::mem::take(&mut *connected.stats.direct.lock().unwrap());
            if prefix == 0 {
                // -B 258048 should send 2 MiB in ~9 requests instead of ~65 at default 32 KiB.
                assert!(
                    direct.len() <= 16,
                    "expected large sftp buffer, got {} requests",
                    direct.len()
                );
            }
            assert_eq!(direct.into_iter().min(), Some(prefix as u64));
            assert!(b.stats.app_writes.lock().unwrap().is_empty());
            if prefix == 0 {
                assert_eq!(a.stats.app_reads.load(Ordering::Relaxed), 0);
                assert_eq!(b.stats.app_reads.load(Ordering::Relaxed), 0);
            } else {
                assert!(events[0].verifying);
            }
        }
        assert_eq!(a.stats.execs.load(Ordering::Relaxed), 1);
        assert_eq!(b.stats.execs.load(Ordering::Relaxed), usize::from(!push));
        a.close().await;
        b.close().await;
    }
}

#[tokio::test]
async fn authentication_or_host_key_failure_is_cached_and_relays_both_files() {
    let dir = tempfile::tempdir().unwrap();
    let from = dir.path().join("a");
    let to = dir.path().join("b");
    std::fs::write(&from, payload(61000)).unwrap();
    let (a, b) = pair(from, to, Mode::Denied, Mode::ChangedKey).await;
    for _ in 0..2 {
        std::fs::write(&b.path, []).unwrap();
        let events = copy(&a, &b, false).await;
        assert_eq!(
            events.last().unwrap().route,
            Some(SftpCopyRoute::RelayUnreachable)
        );
        for end in [&a, &b] {
            assert_eq!(end.stats.execs.load(Ordering::Relaxed), 1);
            assert!(end.stats.direct.lock().unwrap().is_empty());
        }
    }
    a.close().await;
    b.close().await;
}

#[tokio::test]
async fn interrupted_batch_verifies_and_relays_from_the_last_complete_prefix() {
    let dir = tempfile::tempdir().unwrap();
    let from = dir.path().join("input");
    let to = dir.path().join("output");
    std::fs::write(&from, payload(512 * 1024 + 17)).unwrap();
    std::fs::write(&to, []).unwrap();
    let (a, b) = pair(from, to, Mode::Normal, Mode::Interrupted).await;
    let events = copy(&a, &b, false).await;
    assert_eq!(
        events.last().unwrap().route,
        Some(SftpCopyRoute::RelayInterrupted)
    );
    assert!(events
        .iter()
        .any(|p| p.route == Some(SftpCopyRoute::DirectPush)));
    assert!(events.iter().any(|p| p.verifying));
    assert!(b.stats.app_reads.load(Ordering::Relaxed) > 0);
    assert!(*b.stats.app_writes.lock().unwrap().iter().min().unwrap() > 0);
    a.close().await;
    b.close().await;
}

#[tokio::test]
async fn cancellation_stops_the_native_client_during_login_or_copy() {
    for mode in [Mode::StalledLogin, Mode::Stalled] {
        let dir = tempfile::tempdir().unwrap();
        let from = dir.path().join("source");
        let to = dir.path().join("target");
        std::fs::write(&from, payload(64000)).unwrap();
        std::fs::write(&to, []).unwrap();
        let (a, b) = pair(from, to, Mode::Normal, mode).await;
        let cancel = CancellationToken::new();
        let stop = async {
            b.stats.blocked.notified().await;
            assert_eq!(a.stats.clients.load(Ordering::SeqCst), 1);
            cancel.cancel();
        };
        let events = StdMutex::new(Vec::new());
        let progress = |p| events.lock().unwrap().push(p);
        let run = sftp_copy::copy_between(
            a.file(),
            b.file(),
            false,
            false,
            None,
            None,
            &cancel,
            &progress,
        );
        let (result, _) =
            tokio::time::timeout(Duration::from_secs(8), async { tokio::join!(run, stop) })
                .await
                .unwrap();
        assert!(result.unwrap_err().to_string().contains("已取消"));
        assert_eq!(a.stats.clients.load(Ordering::SeqCst), 0, "{mode:?}");
        assert_eq!(b.stats.execs.load(Ordering::Relaxed), 0);
        assert!(b.stats.app_writes.lock().unwrap().is_empty());
        assert!(!events.into_inner().unwrap().iter().any(|e| e.completed));
        a.close().await;
        b.close().await;
    }
}

#[tokio::test]
async fn isolated_sftp_root_with_matching_metadata_never_receives_a_batch_command() {
    let dir = tempfile::tempdir().unwrap();
    let from = dir.path().join("source");
    let to = dir.path().join("target");
    std::fs::write(&from, payload(64000)).unwrap();
    std::fs::write(&to, []).unwrap();
    let (a, b) = pair(from, to, Mode::IsolatedRoot, Mode::IsolatedRoot).await;
    let events = copy(&a, &b, false).await;
    assert_eq!(
        events.last().unwrap().route,
        Some(SftpCopyRoute::RelayUnsupported)
    );
    for end in [&a, &b] {
        assert!(end.stats.direct.lock().unwrap().is_empty());
        assert_eq!(end.stats.clients.load(Ordering::SeqCst), 0);
    }
    a.close().await;
    b.close().await;
}

#[tokio::test]
async fn idle_client_must_exit_before_relay_can_restart() {
    let dir = tempfile::tempdir().unwrap();
    let from = dir.path().join("source");
    let to = dir.path().join("target");
    std::fs::write(&from, payload(64000)).unwrap();
    std::fs::write(&to, []).unwrap();
    let (a, b) = pair(from, to, Mode::Normal, Mode::Stalled).await;
    let advance = async {
        b.stats.blocked.notified().await;
        tokio::time::pause();
        tokio::time::advance(Duration::from_secs(31)).await;
        tokio::time::resume();
    };
    let events = StdMutex::new(Vec::new());
    let progress = |p: TransferProgress| {
        if p.route == Some(SftpCopyRoute::RelayInterrupted) {
            assert_eq!(a.stats.clients.load(Ordering::SeqCst), 0);
        }
        events.lock().unwrap().push(p);
    };
    let cancel = CancellationToken::new();
    let run = sftp_copy::copy_between(
        a.file(),
        b.file(),
        false,
        false,
        None,
        None,
        &cancel,
        &progress,
    );
    let (result, _) = tokio::time::timeout(Duration::from_secs(45), async {
        tokio::join!(run, advance)
    })
    .await
    .unwrap();
    result.unwrap();
    let events = events.into_inner().unwrap();
    assert_eq!(
        events.last().unwrap().route,
        Some(SftpCopyRoute::RelayInterrupted)
    );
    assert_eq!(
        std::fs::read(&a.path).unwrap(),
        std::fs::read(&b.path).unwrap()
    );
    a.close().await;
    b.close().await;
}

#[tokio::test]
async fn sftp_only_source_can_still_be_pulled_and_unrepresentable_paths_use_raw_sftp() {
    for (name, expected) in [
        ("data", SftpCopyRoute::DirectPull),
        ("data[0]*", SftpCopyRoute::RelayUnsupported),
        ("line\n!echo not-a-command", SftpCopyRoute::RelayUnsupported),
    ] {
        let dir = tempfile::tempdir().unwrap();
        let from = dir.path().join(name);
        let to = dir.path().join("target");
        std::fs::write(&from, payload(65599)).unwrap();
        std::fs::write(&to, []).unwrap();
        let (a, b) = pair(from, to, Mode::NoExec, Mode::Normal).await;
        let events = copy(&a, &b, false).await;
        assert_eq!(events.last().unwrap().route, Some(expected));
        assert_eq!(
            b.stats.execs.load(Ordering::Relaxed),
            usize::from(expected == SftpCopyRoute::DirectPull)
        );
        a.close().await;
        b.close().await;
    }
}
