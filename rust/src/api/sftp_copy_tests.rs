use super::*;

#[cfg(unix)]
#[path = "sftp_direct_tests.rs"]
mod direct_tests;

fn sftp_only(data: Vec<u8>) -> (HashServer, Arc<FileState>) {
    let state = Arc::new(FileState {
        exists: AtomicBool::new(!data.is_empty()),
        bytes: StdMutex::new(data),
        ..Default::default()
    });
    let server = HashServer {
        files: Some(FileServer {
            state: state.clone(),
            options: Options::default(),
        }),
        channels: HashMap::new(),
        size: 0,
        prefix: 0,
        hashes: String::new(),
        received_path: false,
        deny_exec: true,
        fixture_secret: None,
    };
    (server, state)
}

#[tokio::test]
async fn ssh_servers_with_exec_disabled_fall_back_to_two_sftp_streams() {
    let bytes = payload(TRANSFER_CHUNK * 4 + 77);
    let (source, src) = sftp_only(bytes.clone());
    let (target, dst) = sftp_only(Vec::new());
    let (a, first) = tests::process_test_connection(source).await;
    let (b, second) = tests::process_test_connection(target).await;
    let events = StdMutex::new(Vec::new());
    let result = sftp_copy::copy_between(
        (a, "/source"),
        (b, "/target"),
        false,
        false,
        None,
        &CancellationToken::new(),
        &|event| events.lock().unwrap().push(event),
    )
    .await;
    let _ = ssh_disconnect(a).await;
    let _ = ssh_disconnect(b).await;
    first.abort();
    second.abort();
    result.unwrap();
    assert_eq!(src.read_bytes.load(Ordering::Relaxed), bytes.len());
    assert_eq!(*dst.bytes.lock().unwrap(), bytes);
    let events = events.into_inner().unwrap();
    assert!(events.last().unwrap().completed);
    assert_eq!(
        events.last().unwrap().route,
        Some(SftpCopyRoute::RelayUnsupported)
    );
}

// Disposable SSH endpoints for the optional Flutter -> FRB -> SFTP smoke test.
// The default fixture allows SFTP only. The optional Unix fixture exercises
// the production OpenSSH client against disposable files and a test agent.
#[tokio::test]
#[ignore = "started by rust_transfer_native_test.dart"]
async fn flutter_sftp_copy_fixture() {
    use russh::keys::ssh_key::private::{Ed25519Keypair, KeypairData};
    use std::io::Write;
    let secret = std::env::var("PAGASHELL_COPY_FIXTURE_SECRET").unwrap();
    assert!(secret.len() >= 32);
    let bytes = payload(1024 * 1024 + 77);
    #[cfg(unix)]
    match std::env::var("PAGASHELL_COPY_FIXTURE_ROUTE").as_deref() {
        Ok("directPush") => return direct_tests::flutter_fixture(secret, bytes, false).await,
        Ok("directPull") => return direct_tests::flutter_fixture(secret, bytes, true).await,
        Ok("relayUnreachable" | "relayManual") => {
            return direct_tests::flutter_fixture(secret, bytes, false).await
        }
        _ => {}
    }
    let (source, _) = sftp_only(bytes.clone());
    let (target, state) = sftp_only(Vec::new());
    let mut servers = Vec::new();
    for (label, mut handler) in [("source", source), ("target", target)] {
        handler.fixture_secret = Some(secret.clone());
        let listener = TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
        let port = listener.local_addr().unwrap().port();
        let mut seed = [0; 32];
        getrandom::fill(&mut seed).unwrap();
        let key = PrivateKey::new(
            KeypairData::Ed25519(Ed25519Keypair::from_seed(&seed)),
            "SFTP fixture",
        )
        .unwrap();
        let fingerprint = key.public_key().fingerprint(HashAlg::Sha256);
        println!("COPY_FIXTURE {label} {port} {fingerprint}");
        let config = Arc::new(test_server_config(key));
        servers.push(tokio::spawn(async move {
            let (socket, _) = listener.accept().await.unwrap();
            let session = russh::server::run_stream(config, socket, handler)
                .await
                .unwrap();
            let _ = session.await;
        }));
    }
    std::io::stdout().flush().unwrap();
    tokio::time::timeout(Duration::from_secs(45), async {
        for server in servers {
            server.await.unwrap();
        }
    })
    .await
    .unwrap();
    assert!(*state.bytes.lock().unwrap() == bytes);
}

async fn run_relay(
    from: (Options, Vec<u8>),
    to: (Options, Vec<u8>),
    resume: bool,
    cancel: &CancellationToken,
) -> (
    Result<()>,
    Arc<FileState>,
    Arc<FileState>,
    Vec<TransferProgress>,
) {
    let (a, source) = transfer_fixture(from.0, from.1).await;
    let (b, target) = transfer_fixture(to.0, to.1).await;
    let mut a = TransferSftp::new(a).await.unwrap();
    let mut b = TransferSftp::new(b).await.unwrap();
    let events = StdMutex::new(Vec::new());
    let result = sftp_copy::transfer(
        (&mut a, "/source"),
        (&mut b, "/target"),
        sftp_copy::Plan::Relay(SftpCopyRoute::RelayUnsupported),
        resume,
        cancel,
        &|e| events.lock().unwrap().push(e),
    )
    .await;
    (result, source, target, events.into_inner().unwrap())
}

#[tokio::test]
async fn relay_handles_different_limits_empty_files_and_shrinking_overwrites() {
    for (size, old) in [(TRANSFER_CHUNK * 9 + 17, 0), (117, 512), (0, 37), (0, 0)] {
        let bytes = payload(size);
        let (result, src, dst, events) = run_relay(
            (
                Options {
                    openssh_limits: true,
                    ..Default::default()
                },
                bytes.clone(),
            ),
            (
                Options {
                    limited: true,
                    file_missing: old == 0,
                    ..Default::default()
                },
                vec![0; old],
            ),
            false,
            &CancellationToken::new(),
        )
        .await;
        result.unwrap();
        assert_eq!(*dst.bytes.lock().unwrap(), bytes);
        assert_eq!(src.read_bytes.load(Ordering::Relaxed), size);
        assert!(dst.max_write.load(Ordering::Relaxed) <= 4096);
        assert_eq!(dst.closes.load(Ordering::Relaxed), 1);
        assert_eq!(src.closes.load(Ordering::Relaxed), 1);
        assert!(events.last().unwrap().completed);
        assert_eq!(events.last().unwrap().transferred, size as u64);
        if size > 0 {
            assert_eq!(events[0].route, Some(SftpCopyRoute::RelayUnsupported));
        }
    }
}

#[tokio::test]
async fn relay_checks_complete_prefix_before_any_writes_and_resumes_at_acknowledged_size() {
    let bytes = payload(TRANSFER_CHUNK * 5 + 71);
    let len = TRANSFER_CHUNK * 3 + 333;
    for valid in [true, false] {
        let mut partial = bytes[..len].to_vec();
        if !valid {
            partial[len / 2] ^= 1;
        }
        let (result, _, dst, events) = run_relay(
            (
                Options {
                    limited: true,
                    ..Default::default()
                },
                bytes.clone(),
            ),
            (Options::default(), partial.clone()),
            true,
            &CancellationToken::new(),
        )
        .await;
        assert!(events[0].verifying);
        if valid {
            result.unwrap();
            assert_eq!(dst.write_offsets.lock().unwrap()[0], len as u64);
            assert_eq!(dst.read_bytes.load(Ordering::Relaxed), len);
            assert_eq!(*dst.bytes.lock().unwrap(), bytes);
        } else {
            assert!(result.unwrap_err().to_string().contains("不一致"));
            assert_eq!(*dst.bytes.lock().unwrap(), partial);
            assert_eq!(dst.writes.load(Ordering::Relaxed), 0);
            assert!(events.iter().all(|event| !event.completed));
        }
    }
}

#[tokio::test]
async fn relay_does_not_complete_on_write_close_or_source_change() {
    for (src, dst) in [
        (
            Options::default(),
            Options {
                fail_write: true,
                ..Default::default()
            },
        ),
        (
            Options::default(),
            Options {
                fail_close: true,
                ..Default::default()
            },
        ),
        (
            Options {
                change_on_stat: Some(1),
                ..Default::default()
            },
            Options::default(),
        ),
    ] {
        let (result, _, _, events) = run_relay(
            (src, payload(12000)),
            (dst, vec![]),
            false,
            &CancellationToken::new(),
        )
        .await;
        assert!(result.is_err());
        assert!(events.iter().all(|event| !event.completed));
    }
}

#[tokio::test]
async fn relay_cancels_blocked_read_without_writing_target() {
    let wait = Arc::new(Notify::new());
    let cancel = CancellationToken::new();
    let run = run_relay(
        (
            Options {
                read_gate: Some(wait.clone()),
                ..Default::default()
            },
            payload(128 * 1024),
        ),
        (Options::default(), vec![8; 5]),
        false,
        &cancel,
    );
    let stop = async {
        tokio::time::sleep(Duration::from_millis(30)).await;
        cancel.cancel();
        wait.notify_one();
    };
    let ((result, _, dst, events), _) = tokio::join!(run, stop);
    assert!(result.is_err());
    assert!(events.iter().all(|event| !event.completed));
    assert_eq!(*dst.bytes.lock().unwrap(), vec![8; 5]);
}
