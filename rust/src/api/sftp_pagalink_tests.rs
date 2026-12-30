//! Run only from PagaLink's gateway_login test. The two SSH servers and
//! both secrets are private to this process. Stdio contains test modes,
// synthetic owner IDs, progress signals, loopback ports and measurements.
use super::*;
use sha2::{Digest, Sha256};
use std::io::Write;

struct Leg {
    listener: TcpListener,
    server: HashServer,
    key: PrivateKey,
    secret: String,
    state: Arc<FileState>,
}

impl Leg {
    async fn new(data: Vec<u8>) -> Self {
        let (mut server, state) = sftp_only(data);
        server.files.as_mut().unwrap().options.openssh_limits = true;
        let mut bytes = [0; 32];
        getrandom::fill(&mut bytes).unwrap();
        let secret = hex::encode(bytes);
        server.fixture_secret = Some(secret.clone());
        Self {
            listener: TcpListener::bind(("127.0.0.1", 0)).await.unwrap(),
            server,
            key: direct_tests::ephemeral_key(),
            secret,
            state,
        }
    }

    fn port(&self) -> u16 {
        self.listener.local_addr().unwrap().port()
    }

    async fn connect(
        self,
        port: u16,
        auto: Option<(&str, Option<&str>)>,
    ) -> (u32, Arc<FileState>, tokio::task::JoinHandle<()>) {
        let fingerprint = self
            .key
            .public_key()
            .fingerprint(HashAlg::Sha256)
            .to_string();
        let server = tokio::spawn(async move {
            let (socket, peer) = self.listener.accept().await.unwrap();
            assert!(peer.ip().is_loopback());
            socket.set_nodelay(true).unwrap();
            let config = Arc::new(test_server_config(self.key));
            let session = russh::server::run_stream(config, socket, self.server)
                .await
                .unwrap();
            let _ = session.await;
        });
        let handshake = if let Some((host, profile)) = auto {
            #[cfg(unix)]
            {
                // Only the test child can trust its parent at this private endpoint.
                let dir = std::env::current_dir().unwrap().join("link");
                // SAFETY: getppid has no preconditions.
                let parent = unsafe { libc::getppid() } as u32;
                pagalink::FIXTURE
                    .scope((dir, parent), async {
                        if profile.is_some() {
                            let conflict = ssh_handshake_for_files(host.into(), port, None)
                                .await
                                .err()
                                .expect("an unresolved tie must not open SSH");
                            assert_eq!(conflict.to_string(), pagalink::AMBIGUOUS);
                        }
                        let handshake =
                            ssh_handshake_for_files(host.into(), port, profile.map(str::to_owned))
                                .await
                                .unwrap();
                        if let Some(id) = profile {
                            assert_eq!(handshake.paga_link_profile.as_deref(), Some(id));
                        }
                        handshake
                    })
                    .await
            }
            #[cfg(not(unix))]
            panic!("Unix fixture only: {host} {profile:?}")
        } else {
            ssh_handshake("127.0.0.1".into(), port).await.unwrap()
        };
        assert_eq!(handshake.paga_link_profile.is_some(), auto.is_some());
        assert_eq!(handshake.fingerprint, fingerprint);
        let id = ssh_authenticate(
            handshake.session_id,
            fingerprint,
            "fixture".into(),
            self.secret,
        )
        .await
        .unwrap();
        (id, self.state, server)
    }
}

async fn stage(a: u32, b: u32, cancel: &CancellationToken) -> u64 {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("staging.bin");
    let file = path.to_str().unwrap();
    let mut src = TransferSftp::acquire(a, cancel).await.unwrap();
    download_inner(&mut src, cancel, "/source", file, false, &|_| {})
        .await
        .unwrap();
    src.release().await;
    let mut dst = TransferSftp::acquire(b, cancel).await.unwrap();
    upload_inner(&mut dst, cancel, file, "/target", false, &|_| {})
        .await
        .unwrap();
    dst.release().await;
    path.metadata().unwrap().len()
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "driven by the PagaLink double VPN SFTP test; loopback only"]
async fn pagalink_sftp_fixture() {
    let size = 128 * 1024 * 1024 + 77;
    let source = Leg::new(payload(size)).await;
    let mut target = Leg::new(Vec::new()).await;
    println!("\nPAGALINK_FIXTURE {} {}", source.port(), target.port());
    std::io::stdout().flush().unwrap();
    let mut line = String::new();
    std::io::stdin().read_line(&mut line).unwrap();
    let mut input = line.split_whitespace();
    let mode = input.next().unwrap();
    let mut port = || input.next().unwrap().parse::<u16>().unwrap();
    let (left, right) = (port(), port());
    let auto = mode == "auto" || mode.starts_with("auto-");
    assert_eq!(left == right, auto);
    let tie = mode == "auto-tie";
    let pins = if tie {
        [Some(input.next().unwrap()), Some(input.next().unwrap())]
    } else {
        [None, None]
    };
    assert!(input.next().is_none());
    let interrupt = matches!(
        mode.trim_start_matches("auto-"),
        "drop-a" | "drop-b" | "revoke-a" | "revoke-b"
    );
    if mode != "staged" {
        target
            .server
            .files
            .as_mut()
            .unwrap()
            .options
            .publish_replace = Some(false);
    }
    if interrupt {
        target.server.files.as_mut().unwrap().options.delay = Duration::from_millis(4);
    }
    let ((a, src, first), (b, dst, second)) = tokio::join!(
        source.connect(left, auto.then_some(("10.42.7.8", pins[0]))),
        target.connect(
            right,
            auto.then_some((if tie { "10.42.7.8" } else { "10.42.7.9" }, pins[1]))
        )
    );
    if auto {
        let mut sent = false;
        assert!(
            sftp_copy::Link::watch(a, b, false, CancellationToken::new(), |_| {
                sent = true;
                false
            })
            .await
            .is_err()
        );
        assert!(!sent);
    }
    let cancel = CancellationToken::new();
    let start = std::time::Instant::now();
    let mut staged = 0;
    if mode == "staged" {
        staged = stage(a, b, &cancel).await;
        assert_eq!(staged, size as u64);
    } else {
        assert!(interrupt || matches!(mode, "direct" | "mapped" | "tun" | "auto" | "auto-tie"));
        let complete = AtomicBool::new(false);
        let progress = |p: TransferProgress| {
            assert_eq!(p.route, Some(SftpCopyRoute::RelayManual));
            assert_eq!(p.total, size as u64);
            if p.completed {
                assert_eq!(p.transferred, p.total);
                complete.store(true, Ordering::Relaxed);
            }
        };
        let checkpoint = sftp_copy_checkpoint(Some(false));
        let result = sftp_copy::copy_between(
            (a, "/source"),
            (b, "/target"),
            false,
            true,
            None,
            Some(&checkpoint),
            &cancel,
            &progress,
        );
        if interrupt {
            let started = async {
                while dst.bytes.lock().unwrap().len() < 1024 * 1024 {
                    tokio::time::sleep(Duration::from_millis(2)).await;
                }
                println!("PAGALINK_WRITING");
                std::io::stdout().flush().unwrap();
            };
            let (result, _) = tokio::join!(result, started);
            assert!(result.is_err());
            assert!(!complete.load(Ordering::Relaxed));
            assert_eq!(dst.publications.load(Ordering::Relaxed), 0);
            assert!(dst.bytes.lock().unwrap().len() < size);
            assert!(ssh_session_is_alive(if mode.ends_with("-a") { b } else { a }).await);
            println!("PAGALINK_STOPPED {mode}");
        } else {
            result.await.unwrap();
            assert!(complete.load(Ordering::Relaxed));
            assert_eq!(dst.publications.load(Ordering::Relaxed), 1);
        }
    }
    if !interrupt {
        let elapsed = start.elapsed().as_secs_f64();
        assert_eq!(src.read_bytes.load(Ordering::Relaxed), size);
        let digest = |s: &FileState| hex::encode(Sha256::digest(&*s.bytes.lock().unwrap()));
        let expected = digest(&src);
        assert_eq!(digest(&dst), expected);
        assert!(*src.bytes.lock().unwrap() == *dst.bytes.lock().unwrap());
        println!("PAGALINK_RESULT {mode} seconds={elapsed:.6} MiB/s={:.2} staged_bytes={staged} sha256={expected}", size as f64 / 1048576.0 / elapsed);
    }
    let _ = tokio::join!(ssh_disconnect(a), ssh_disconnect(b));
    first.abort();
    second.abort();
}

#[tokio::test]
async fn pagalink_only_publishes_after_both_handles_close() {
    for (exists, unsupported, close_error, rename_error) in [
        (false, false, false, false),
        (true, false, false, false),
        (true, true, false, false),
        (false, false, true, false),
        (false, false, false, true),
    ] {
        let (source, _) = sftp_only(payload(TRANSFER_CHUNK + 17));
        let (mut target, state) = sftp_only(Vec::new());
        target.files.as_mut().unwrap().options = Options {
            publish_replace: Some(exists),
            no_posix_rename: unsupported,
            fail_close: close_error,
            fail_publish: rename_error,
            ..Default::default()
        };
        let (a, first) = tests::process_test_connection(source).await;
        let (b, second) = tests::process_test_connection(target).await;
        let checkpoint = sftp_copy_checkpoint(Some(exists));
        let cancel = CancellationToken::new();
        let complete = AtomicBool::new(false);
        let progress = |p: TransferProgress| {
            if p.completed {
                assert_eq!(state.publications.load(Ordering::Relaxed), 1);
                complete.store(true, Ordering::Relaxed);
            }
        };
        let copy = |resume| {
            sftp_copy::copy_between(
                (a, "/source"),
                (b, "/target"),
                resume,
                true,
                None,
                Some(&checkpoint),
                &cancel,
                &progress,
            )
        };
        let result = copy(false).await;
        let success = !(unsupported || close_error || rename_error);
        assert_eq!(result.is_ok(), success, "{result:?}");
        assert_eq!(complete.load(Ordering::Relaxed), success);
        assert_eq!(
            state.publications.load(Ordering::Relaxed),
            usize::from(success)
        );
        assert_eq!(state.removes.load(Ordering::Relaxed), 0);
        if unsupported {
            assert_eq!(state.writes.load(Ordering::Relaxed), 0);
        }
        if rename_error {
            let written = state.writes.load(Ordering::Relaxed);
            assert!(copy(true).await.is_err());
            assert_eq!(state.writes.load(Ordering::Relaxed), written);
        }
        let _ = tokio::join!(ssh_disconnect(a), ssh_disconnect(b));
        first.abort();
        second.abort();
    }
}

#[tokio::test]
async fn pagalink_rechecks_the_temp_and_original_and_never_replays_rename() {
    use PublishCase::*;
    for (case, exists, published, success) in [
        (SharedMode, true, 1, true),
        (LooseTemp, false, 0, false),
        (ChangedTemp, false, 0, false),
        (ChangedFinal, true, 0, false),
        (LostReply, false, 1, false),
    ] {
        let (source, _) = sftp_only(payload(173));
        let (mut target, state) = sftp_only(Vec::new());
        target.files.as_mut().unwrap().options = Options {
            publish_replace: Some(exists),
            publish_case: case,
            ..Default::default()
        };
        let (a, first) = tests::process_test_connection(source).await;
        let (b, second) = tests::process_test_connection(target).await;
        let checkpoint = sftp_copy_checkpoint(Some(exists));
        let cancel = CancellationToken::new();
        let copy = |resume| {
            sftp_copy::copy_between(
                (a, "/source"),
                (b, "/target"),
                resume,
                true,
                None,
                Some(&checkpoint),
                &cancel,
                &|_| {},
            )
        };
        let result = copy(false).await;
        assert_eq!(result.is_ok(), success, "{result:?}");
        if case == LostReply || success {
            if let Err(error) = result {
                let error = sftp_copy::copy_error(a, b, error).await;
                assert_eq!(error.to_string(), "请核对目标文件后重新发起传输");
            }
            let written = state.writes.load(Ordering::Relaxed);
            assert!(copy(true).await.is_err());
            assert!(copy(false).await.is_err());
            assert_eq!(state.writes.load(Ordering::Relaxed), written);
        }
        if case == LooseTemp {
            assert_eq!(state.writes.load(Ordering::Relaxed), 0);
        }
        assert_eq!(state.publications.load(Ordering::Relaxed), published);
        assert_eq!(state.removes.load(Ordering::Relaxed), 0);
        let _ = tokio::join!(ssh_disconnect(a), ssh_disconnect(b));
        first.abort();
        second.abort();
    }
}

#[tokio::test]
async fn pagalink_resume_checks_the_acknowledged_prefix_before_writing() {
    let content = payload(5 * 1024 * 1024 + 31);
    let (source, _) = sftp_only(content.clone());
    let (mut target, state) = sftp_only(Vec::new());
    let fail = Arc::new(AtomicBool::new(false));
    target.files.as_mut().unwrap().options = Options {
        publish_replace: Some(false),
        fail_write_flag: Some(fail.clone()),
        delay: Duration::from_millis(1),
        ..Default::default()
    };
    let (a, first) = tests::process_test_connection(source).await;
    let (b, second) = tests::process_test_connection(target).await;
    let checkpoint = sftp_copy_checkpoint(Some(false));
    let cancel = CancellationToken::new();
    let stop = |p: TransferProgress| {
        if p.transferred >= PROGRESS_EMIT_EVERY {
            fail.store(true, Ordering::SeqCst);
        }
    };
    let initial = sftp_copy::copy_between(
        (a, "/source"),
        (b, "/target"),
        false,
        true,
        None,
        Some(&checkpoint),
        &cancel,
        &stop,
    )
    .await;
    assert!(initial.is_err());
    assert_eq!(state.publications.load(Ordering::Relaxed), 0);
    let prefix = state.bytes.lock().unwrap().len();
    assert!((PROGRESS_EMIT_EVERY as usize..content.len()).contains(&prefix));
    fail.store(false, Ordering::SeqCst);
    let resume = || {
        sftp_copy::copy_between(
            (a, "/source"),
            (b, "/target"),
            true,
            true,
            None,
            Some(&checkpoint),
            &cancel,
            &|_| {},
        )
    };
    let written = state.writes.load(Ordering::Relaxed);
    state.bytes.lock().unwrap()[0] ^= 1;
    assert!(resume().await.is_err());
    assert_eq!(state.writes.load(Ordering::Relaxed), written);
    assert_eq!(state.publications.load(Ordering::Relaxed), 0);
    state.bytes.lock().unwrap()[0] ^= 1;
    resume().await.unwrap();
    assert_eq!(state.publications.load(Ordering::Relaxed), 1);
    assert_eq!(state.write_offsets.lock().unwrap()[written], prefix as u64);
    assert!(*state.bytes.lock().unwrap() == content);
    let _ = tokio::join!(ssh_disconnect(a), ssh_disconnect(b));
    first.abort();
    second.abort();
}
