use super::*;

#[cfg(unix)]
#[path = "sftp_direct_tests.rs"]
mod direct_tests;

#[cfg(unix)]
#[path = "sftp_pagalink_tests.rs"]
mod pagalink_tests;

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
        expected_path: HASH_PATH,
        hashes: String::new(),
        received_path: false,
        deny_exec: true,
        fixture_secret: None,
    };
    (server, state)
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "manual SSH relay benchmark, loopback encryption and simulated network latency"]
async fn measure_relay_over_ssh() {
    let size = 64 * 1024 * 1024 + 77;
    for (read_ms, write_ms) in [(80, 80), (30, 160), (160, 30)] {
        let (mut source, src) = sftp_only(payload(size));
        let (mut target, dst) = sftp_only(Vec::new());
        for endpoint in [&mut source, &mut target] {
            endpoint.files.as_mut().unwrap().options.openssh_limits = true;
        }
        let (a, first) = tests::process_test_connection(source).await;
        let (b, second) = tests::process_test_connection(target).await;
        let open = |id, ms| {
            new_sftp_session(id, move |stream| {
                TransferSftp::new(delayed_requests(stream, Duration::from_millis(ms)))
            })
        };
        let (mut from, mut to) = tokio::try_join!(open(a, read_ms), open(b, write_ms)).unwrap();
        let started = std::time::Instant::now();
        sftp_copy::transfer(
            (&mut from, "/source"),
            (&mut to, "/target"),
            sftp_copy::Plan::Relay(SftpCopyRoute::RelayManual),
            false,
            &mut Default::default(),
            &CancellationToken::new(),
            &|_| {},
        )
        .await
        .unwrap();
        let elapsed = started.elapsed();
        assert!(*src.bytes.lock().unwrap() == *dst.bytes.lock().unwrap());
        assert_eq!(src.read_bytes.load(Ordering::Relaxed), size);
        eprintln!(
            "64 MiB over loopback SSH, added RTT {read_ms}/{write_ms} ms: {elapsed:?}, {:.2} MiB/s",
            64.0 / elapsed.as_secs_f64()
        );
        let _ = ssh_disconnect(a).await;
        let _ = ssh_disconnect(b).await;
        first.abort();
        second.abort();
    }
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

#[tokio::test]
async fn cancelled_writer_without_close_ack_cannot_overlap_a_new_job() {
    let (source, _) = sftp_only(payload(TRANSFER_CHUNK * 2));
    let (mut target, state) = sftp_only(vec![]);
    let started = Arc::new(Notify::new());
    let blocked = Arc::new(Notify::new());
    let options = &mut target.files.as_mut().unwrap().options;
    options.write_started = Some(started.clone());
    options.write_gate = Some(blocked.clone());
    let (a, first) = tests::process_test_connection(source).await;
    let (b, second) = tests::process_test_connection(target).await;
    let cancel = CancellationToken::new();
    let run = |cancel| {
        sftp_copy::copy_between(
            (a, "/source"),
            (b, "/target"),
            false,
            true,
            None,
            None,
            cancel,
            &|_| {},
        )
    };
    let (result, _) = tokio::time::timeout(Duration::from_secs(12), async {
        tokio::join!(run(&cancel), async {
            started.notified().await;
            cancel.cancel();
        })
    })
    .await
    .unwrap();
    // Either half of the relay can observe cancellation first.
    assert_eq!(result.unwrap_err().root_cause().to_string(), "传输已取消");
    assert_eq!(state.writes.load(Ordering::Relaxed), 0);
    session_data(b, |destination| {
        destination.check_write_target("/another-file").unwrap();
        assert!(destination.check_write_target("/target").is_err());
    })
    .await
    .unwrap();
    assert!(ssh_session_is_alive(b).await);
    let next = CancellationToken::new();
    let retry = tokio::time::timeout(Duration::from_secs(5), run(&next))
        .await
        .expect("an unconfirmed writer should block a retry before opening a channel");
    assert_eq!(
        retry.unwrap_err().to_string(),
        "目标端 SFTP 未确认关闭，请重试"
    );
    assert_eq!(state.writes.load(Ordering::Relaxed), 0);
    blocked.notify_one();
    let _ = ssh_disconnect(a).await;
    let _ = ssh_disconnect(b).await;
    first.abort();
    second.abort();
}

#[tokio::test]
async fn copy_error_preserves_file_errors_even_after_both_ssh_sessions_disappear() {
    let (source, target) = (u32::MAX, u32::MAX - 1);
    for message in ["Permission denied", "目标文件前缀与源文件不一致"] {
        let error = sftp_copy::copy_error(source, target, anyhow::anyhow!(message)).await;
        assert_eq!(error.to_string(), message);
    }
    let error = sftp_copy::copy_error(source, target, anyhow::anyhow!(SSH_CONNECTION_CLOSED)).await;
    assert_eq!(error.to_string(), "两端 SSH 连接均已断开，请重试");
}

#[tokio::test]
async fn ssh_channel_limit_before_open_keeps_the_overwrite_on_the_same_task_only() {
    let bytes = payload(64 * 1024 + 55);
    let (source, _) = sftp_only(bytes.clone());
    let (mut target, dst) = sftp_only(vec![0x42; bytes.len() + 100]);
    target.files.as_mut().unwrap().options.reject_channel_once =
        Some(russh::ChannelOpenFailure::ResourceShortage);
    let (a, first) = tests::process_test_connection(source).await;
    let (b, second) = tests::process_test_connection(target).await;
    let checkpoint = sftp_copy_checkpoint(None);
    let cancel = CancellationToken::new();
    let copy = |path, resume| {
        sftp_copy::copy_between(
            (a, "/source"),
            (b, path),
            resume,
            true,
            None,
            Some(&checkpoint),
            &cancel,
            &|_| {},
        )
    };
    let error = copy("/target", false).await.unwrap_err();
    let reason = sftp_copy::copy_error(a, b, error).await;
    assert_eq!(
        reason.to_string(),
        "SFTP 传输通道已中断，请重试",
        "{reason:#}"
    );
    let denied =
        russh::Error::ChannelOpenFailure(russh::ChannelOpenFailure::AdministrativelyProhibited);
    let message = denied.to_string();
    assert_eq!(
        sftp_copy::copy_error(a, b, denied.into()).await.to_string(),
        message
    );
    let different = copy("/other", true).await.unwrap_err();
    assert_eq!(different.to_string(), resume_mismatch().to_string());
    assert_eq!(dst.writes.load(Ordering::Relaxed), 0);
    copy("/target", true).await.unwrap();
    assert!(*dst.bytes.lock().unwrap() == bytes);
    let _ = ssh_disconnect(a).await;
    let _ = ssh_disconnect(b).await;
    first.abort();
    second.abort();
}

#[tokio::test]
async fn real_ssh_disconnects_mid_relay_identify_failed_legs_and_resume_from_the_target() {
    let bytes = payload(3 * 1024 * 1024 + 53);
    for (lose_source, lose_target, reason) in [
        (true, true, "两端 SSH 连接均已断开，请重试"),
        (true, false, "源端 SSH 连接已断开，请重试"),
        (false, true, "目标端 SSH 连接已断开，请重试"),
    ] {
        let (mut source, _) = sftp_only(bytes.clone());
        let (mut target, dst) = sftp_only(Vec::new());
        for endpoint in [&mut source, &mut target] {
            endpoint.files.as_mut().unwrap().options.delay = Duration::from_millis(4);
        }
        let (a, first) = tests::process_test_connection(source).await;
        let (b, second) = tests::process_test_connection(target).await;
        let written = Notify::new();
        let confirmed = AtomicUsize::new(0);
        let on_progress = |p: TransferProgress| {
            assert!(!p.completed);
            confirmed.store(p.transferred as usize, Ordering::Relaxed);
            if p.transferred >= PROGRESS_EMIT_EVERY {
                written.notify_one();
            }
        };
        let cancel = CancellationToken::new();
        let copy = sftp_copy::copy_between(
            (a, "/source"),
            (b, "/target"),
            false,
            true,
            None,
            None,
            &cancel,
            &on_progress,
        );
        let disconnect = async {
            written.notified().await;
            let start = tokio::time::Instant::now();
            tokio::join!(
                async {
                    if lose_source {
                        ssh_disconnect(a).await.unwrap();
                    }
                },
                async {
                    if lose_target {
                        ssh_disconnect(b).await.unwrap();
                    }
                },
            );
            start
        };
        let (result, start) = tokio::time::timeout(Duration::from_secs(40), async {
            tokio::join!(copy, disconnect)
        })
        .await
        .unwrap();
        let error = sftp_copy::copy_error(a, b, result.unwrap_err()).await;
        eprintln!(
            "relay disconnect {lose_source}/{lose_target} detected in {:?}: {error:#}",
            start.elapsed()
        );
        let _ = ssh_disconnect(a).await;
        let _ = ssh_disconnect(b).await;
        first.abort();
        second.abort();
        assert_eq!(error.to_string(), reason);
        let partial = dst.bytes.lock().unwrap().clone();
        assert!((confirmed.load(Ordering::Relaxed)..bytes.len()).contains(&partial.len()));
        assert!(partial == bytes[..partial.len()]);
        let (source, _) = sftp_only(bytes.clone());
        let (target, completed) = sftp_only(partial.clone());
        let (a, first) = tests::process_test_connection(source).await;
        let (b, second) = tests::process_test_connection(target).await;
        sftp_copy::copy_between(
            (a, "/source"),
            (b, "/target"),
            true,
            true,
            None,
            None,
            &cancel,
            &|_| {},
        )
        .await
        .unwrap();
        let _ = ssh_disconnect(a).await;
        let _ = ssh_disconnect(b).await;
        first.abort();
        second.abort();
        assert_eq!(
            completed.write_offsets.lock().unwrap()[0],
            partial.len() as u64
        );
        assert!(*completed.bytes.lock().unwrap() == bytes);
    }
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
    let mib = 1024 * 1024;
    let login = std::env::var("PAGASHELL_COPY_FIXTURE_LOGIN");
    let overwrite = login.as_deref() == Ok("reconnect-overwrite");
    let mapped = match login.as_deref() {
        Ok("pagalink-new") => Some(false),
        Ok("pagalink-replace") => Some(true),
        _ => None,
    };
    let (size, disconnect_at) = match login.as_deref() {
        Ok("reconnect" | "reconnect-overwrite") => (4 * mib + 77, mib),
        Ok("reconnect-large") => (186 * mib + 77, 176 * mib / 10),
        _ => (mib + 77, 0),
    };
    let reconnect = disconnect_at != 0;
    let bytes = payload(size);
    #[cfg(unix)]
    match std::env::var("PAGASHELL_COPY_FIXTURE_ROUTE").as_deref() {
        Ok("directPush") => return direct_tests::flutter_fixture(secret, bytes, false).await,
        Ok("directPull") => return direct_tests::flutter_fixture(secret, bytes, true).await,
        Ok("relayUnreachable" | "relayManual") if mapped.is_none() => {
            return direct_tests::flutter_fixture(secret, bytes, false).await
        }
        _ => {}
    }
    let (source, original) = sftp_only(bytes);
    let (mut target, state) = sftp_only(if overwrite {
        vec![0xff; size + mib]
    } else {
        Vec::new()
    });
    target.files.as_mut().unwrap().options.publish_replace = mapped;
    let mut servers = Vec::new();
    let (connections, mut sockets) = mpsc::channel(2);
    for (label, mut handler) in [("source", source), ("target", target)] {
        handler.fixture_secret = Some(secret.clone());
        let drops = if overwrite {
            if label == "target" {
                2
            } else {
                0
            }
        } else {
            usize::from(reconnect)
        };
        let mut handlers = vec![handler];
        for attempt in 0..drops {
            let (mut next, _) = sftp_only(Vec::new());
            next.fixture_secret = Some(secret.clone());
            let file = handlers[attempt].files.as_mut().unwrap();
            file.options.delay = Duration::from_millis(4);
            next.files.as_mut().unwrap().state = file.state.clone();
            handlers.push(next);
        }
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
        let sockets = connections.clone();
        servers.push(tokio::spawn(async move {
            for (attempt, handler) in handlers.into_iter().enumerate() {
                let (mut socket, _) = listener.accept().await.unwrap();
                if attempt < drops {
                    let stream = socket.into_std().unwrap();
                    sockets.send(stream.try_clone().unwrap()).await.unwrap();
                    socket = tokio::net::TcpStream::from_std(stream).unwrap();
                }
                let session = russh::server::run_stream(config.clone(), socket, handler)
                    .await
                    .unwrap();
                let _ = session.await;
            }
        }));
    }
    std::io::stdout().flush().unwrap();
    tokio::time::timeout(Duration::from_secs(100), async {
        let drops = if overwrite { 2 } else { usize::from(reconnect) };
        for attempt in 1..=drops {
            let first = sockets.recv().await.unwrap();
            // The old target is already longer than the source. Wait for real
            // writes, not its length, before severing only the target VPN leg.
            while state
                .write_offsets
                .lock()
                .unwrap()
                .last()
                .copied()
                .unwrap_or(0)
                < (disconnect_at * attempt) as u64
            {
                tokio::time::sleep(Duration::from_millis(5)).await;
            }
            first.shutdown(std::net::Shutdown::Both).unwrap();
            if !overwrite {
                sockets
                    .recv()
                    .await
                    .unwrap()
                    .shutdown(std::net::Shutdown::Both)
                    .unwrap();
            }
        }
        for server in servers {
            server.await.unwrap();
        }
    })
    .await
    .unwrap();
    assert!(*state.bytes.lock().unwrap() == *original.bytes.lock().unwrap());
    if mapped.is_some() {
        assert_eq!(state.publications.load(Ordering::Relaxed), 1);
    }
    if reconnect {
        let writes = state.write_offsets.lock().unwrap();
        assert!(writes.windows(2).all(|pair| pair[0] < pair[1]));
        assert!(state.read_bytes.load(Ordering::Relaxed) >= disconnect_at);
    }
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
    run_relay_attempt(from, to, resume, &mut Default::default(), cancel).await
}

async fn run_relay_attempt(
    from: (Options, Vec<u8>),
    to: (Options, Vec<u8>),
    resume: bool,
    recovery: &mut sftp_copy::Recovery,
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
        recovery,
        cancel,
        &|e| events.lock().unwrap().push(e),
    )
    .await;
    (result, source, target, events.into_inner().unwrap())
}

#[tokio::test(start_paused = true)]
async fn relay_recovers_an_in_flight_hole_without_trusting_old_eof_or_skipping_confirmed_bytes() {
    let chunk = SFTP_DEFAULT_READ_LEN as usize;
    let data = vec![0x61; 12 * chunk + 13];
    let cancel = CancellationToken::new();
    for (old_size, gap) in [
        (0, 2 * chunk),
        (data.len(), 0),
        (data.len() + 77, 3 * chunk),
    ] {
        let mut recovery = sftp_copy::Recovery::default();
        let (result, _, target, _) = run_relay_attempt(
            (Options::default(), data.clone()),
            (
                Options {
                    lost_write_at: Some(gap),
                    delay: Duration::from_millis(5),
                    ..Default::default()
                },
                vec![0x42; old_size],
            ),
            false,
            &mut recovery,
            &cancel,
        )
        .await;
        assert!(sftp_channel_failed(&result.unwrap_err()));
        let mut partial = target.bytes.lock().unwrap().clone();
        assert_eq!(partial[..gap], data[..gap]);
        assert_ne!(partial[gap], data[gap]);
        assert_eq!(partial[gap + chunk], data[gap + chunk]);

        // With no ownership of this transfer a mismatch is still fatal.
        let (result, _, target, _) = run_relay(
            (Options::default(), data.clone()),
            (Options::default(), partial.clone()),
            true,
            &cancel,
        )
        .await;
        assert_eq!(
            result.unwrap_err().to_string(),
            resume_mismatch().to_string()
        );
        assert_eq!(target.writes.load(Ordering::Relaxed), 0);

        for change in [
            "source",
            "mtime",
            "target-mtime",
            "extended",
            "missing",
            "confirmed",
        ] {
            let mut source = data.clone();
            let mut destination = partial.clone();
            match change {
                "source" => source.push(0),
                "extended" => destination.resize(data.len() + 78, 1),
                "confirmed" if gap == 0 => continue,
                "confirmed" => destination[gap - 1] ^= 1,
                _ => {}
            }
            let (result, _, target, _) = run_relay_attempt(
                (
                    Options {
                        change_on_stat: (change == "mtime").then_some(0),
                        ..Default::default()
                    },
                    source,
                ),
                (
                    Options {
                        file_missing: change == "missing",
                        change_on_stat: (change == "target-mtime").then_some(0),
                        ..Default::default()
                    },
                    destination.clone(),
                ),
                true,
                &mut recovery,
                &cancel,
            )
            .await;
            assert!(result.is_err(), "{change}");
            assert_eq!(target.writes.load(Ordering::Relaxed), 0, "{change}");
            assert_eq!(target.exists.load(Ordering::Relaxed), change != "missing");
            assert!(*target.bytes.lock().unwrap() == destination);
        }

        // Matching bytes without a reply are reusable up to the first gap.
        partial[gap..gap + 17].copy_from_slice(&data[gap..gap + 17]);
        let (result, _, target, events) = run_relay_attempt(
            (Options::default(), data.clone()),
            (Options::default(), partial),
            true,
            &mut recovery,
            &cancel,
        )
        .await;
        result.unwrap();
        assert_eq!(target.write_offsets.lock().unwrap()[0], (gap + 17) as u64);
        assert!(*target.bytes.lock().unwrap() == data);
        assert!(events.last().unwrap().completed);
    }
}

#[tokio::test]
#[ignore = "manual relay throughput measurement, two local SFTP subsystems"]
async fn measure_relay_large_file() {
    let size = 186 * 1024 * 1024 + 77;
    for (read_ms, write_ms) in [(0, 0), (2, 2), (1, 5)] {
        let options = |ms| Options {
            openssh_limits: true,
            delay: Duration::from_millis(ms),
            ..Default::default()
        };
        let bytes = payload(size);
        let started = std::time::Instant::now();
        let (result, src, dst, events) = run_relay(
            (options(read_ms), bytes),
            (options(write_ms), vec![]),
            false,
            &CancellationToken::new(),
        )
        .await;
        let elapsed = started.elapsed();
        result.unwrap();
        assert!(*src.bytes.lock().unwrap() == *dst.bytes.lock().unwrap());
        assert!(events.last().unwrap().completed);
        eprintln!(
            "186 MiB relay, delay {read_ms}/{write_ms} ms per request: {elapsed:?}, {:.2} MiB/s",
            186.0 / elapsed.as_secs_f64()
        );
    }
}

async fn delayed_relay_leg(data: Vec<u8>, rtt_ms: u64) -> (TransferSftp, Arc<FileState>) {
    let options = Options {
        openssh_limits: true,
        ..Default::default()
    };
    let (server, state) = transfer_fixture(options, data).await;
    let client = delayed_requests(server, Duration::from_millis(rtt_ms));
    (TransferSftp::new(client).await.unwrap(), state)
}

#[tokio::test(start_paused = true)]
#[ignore = "manual 186 MiB SFTP relay measurement, simulated RTT, no SSH or disk"]
async fn measure_relay_round_trip_latency() {
    let size = 186 * 1024 * 1024 + 77;
    for (read_ms, write_ms) in [(80, 80), (30, 160), (160, 30)] {
        let (mut source, src) = delayed_relay_leg(payload(size), read_ms).await;
        let (mut target, dst) = delayed_relay_leg(Vec::new(), write_ms).await;
        let started = tokio::time::Instant::now();
        sftp_copy::transfer(
            (&mut source, "/source"),
            (&mut target, "/target"),
            sftp_copy::Plan::Relay(SftpCopyRoute::RelayManual),
            false,
            &mut Default::default(),
            &CancellationToken::new(),
            &|_| {},
        )
        .await
        .unwrap();
        let elapsed = started.elapsed();
        assert!(*src.bytes.lock().unwrap() == *dst.bytes.lock().unwrap());
        assert_eq!(src.read_bytes.load(Ordering::Relaxed), size);
        eprintln!(
            "186 MiB, simulated RTT {read_ms}/{write_ms} ms: {elapsed:?}, {:.2} MiB/s",
            186.0 / elapsed.as_secs_f64()
        );
    }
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

const OPENSSH_CHUNK: usize = 261_120;

#[tokio::test(start_paused = true)]
async fn relay_survives_a_slow_vpn_on_either_or_both_sides() {
    // The server processes one request at a time. A 2 s delay on each block
    // is continuous progress, even if a full window takes over 30 s to drain.
    let bytes = payload(OPENSSH_CHUNK * 32 + 77);
    for (read, write) in [(0, 2), (2, 0), (2, 2)] {
        let options = |seconds| Options {
            openssh_limits: true,
            delay: Duration::from_secs(seconds),
            ..Default::default()
        };
        let (result, _, dst, events) = run_relay(
            (options(read), bytes.clone()),
            (options(write), vec![]),
            false,
            &CancellationToken::new(),
        )
        .await;
        result.unwrap_or_else(|e| panic!("read={read}s write={write}s: {e:#}"));
        assert!(*dst.bytes.lock().unwrap() == bytes);
        assert!(events.last().unwrap().completed);
        assert_eq!(dst.writes.load(Ordering::Relaxed), 33);
    }
}

#[tokio::test(start_paused = true)]
async fn partial_read_replies_reset_the_stall_deadline() {
    let options = Options {
        openssh_limits: true,
        short_read: Some(TRANSFER_CHUNK / 4),
        delay: Duration::from_secs(9),
        ..Default::default()
    };
    let bytes = payload(TRANSFER_CHUNK);
    let (result, src, dst, _) = run_relay(
        (options, bytes.clone()),
        (Options::default(), vec![]),
        false,
        &CancellationToken::new(),
    )
    .await;
    result.unwrap();
    assert_eq!(src.reads.load(Ordering::Relaxed), 4);
    assert!(*dst.bytes.lock().unwrap() == bytes);
}

#[tokio::test(start_paused = true)]
async fn relay_stops_when_either_end_makes_no_progress() {
    for read in [true, false] {
        let paused = Arc::new(Notify::new());
        let from = Options {
            read_gate: read.then(|| paused.clone()),
            ..Default::default()
        };
        let to = Options {
            write_gate: (!read).then(|| paused.clone()),
            ..Default::default()
        };
        let start = tokio::time::Instant::now();
        let (result, _, dst, progress) = run_relay(
            (from, payload(TRANSFER_CHUNK * 6)),
            (to, vec![]),
            false,
            &CancellationToken::new(),
        )
        .await;
        let error = result.unwrap_err();
        assert!(error.is::<TransferTimeout>(), "{error:#}");
        assert_eq!(error.to_string() == "目标端 SFTP 未确认关闭，请重试", !read);
        assert!(
            (TRANSFER_STALL..=TRANSFER_STALL + Duration::from_secs(7)).contains(&start.elapsed())
        );
        assert!(progress.iter().all(|event| !event.completed));
        assert_eq!(dst.writes.load(Ordering::Relaxed), 0);
        paused.notify_waiters();
    }
}

#[tokio::test(start_paused = true)]
async fn relay_never_reports_more_than_the_destination_acknowledged() {
    let (result, _, dst, events) = run_relay(
        (
            Options {
                openssh_limits: true,
                ..Default::default()
            },
            payload(OPENSSH_CHUNK * 20),
        ),
        (
            Options {
                fail_write_after: Some(OPENSSH_CHUNK),
                ..Default::default()
            },
            vec![],
        ),
        false,
        &CancellationToken::new(),
    )
    .await;
    assert!(result.is_err());
    let written = dst.bytes.lock().unwrap().len() as u64;
    assert_eq!(written, OPENSSH_CHUNK as u64);
    assert!(events
        .iter()
        .all(|event| !event.completed && event.transferred <= written));
}

#[tokio::test]
async fn relay_verifies_remote_prefixes_before_resuming_without_relaying_them_twice() {
    use sha2::{Digest, Sha256};
    let block = sftp_resume::HASH_BLOCK as usize;
    let offset = 2 * block + 177;
    let bytes = payload(offset + 1024 * 1024 + 77);
    let digest = |data: &[u8]| {
        data[..offset]
            .chunks(block)
            .map(|chunk| format!("{}  -\n", hex::encode(Sha256::digest(chunk))))
            .collect::<String>()
    };
    let hashes = digest(&bytes);
    for mode in [
        "ok",
        "mismatch",
        "changed",
        "incomplete",
        "denied",
        "wrong-root",
    ] {
        let mut partial = bytes[..offset].to_vec();
        if mode == "mismatch" || mode == "wrong-root" {
            partial[offset - 1] ^= 1;
        }
        let (mut source, src) = sftp_only(bytes.clone());
        let (mut target, dst) = sftp_only(partial.clone());
        for (server, path, size) in [
            (&mut source, "/source", bytes.len()),
            (&mut target, "/target", offset),
        ] {
            server.expected_path = path;
            server.size = size;
            server.prefix = offset;
            server.hashes = format!("{hashes}PAGA_OK\n");
            server.deny_exec = false;
            server.files.as_mut().unwrap().options.hash_path = Some(path.into());
            server.files.as_mut().unwrap().options.openssh_limits = true;
        }
        match mode {
            "mismatch" => target.hashes = format!("{}PAGA_OK\n", digest(&partial)),
            "changed" => source.hashes = format!("{hashes}PAGA_CHANGED\n"),
            "incomplete" => target.hashes = hashes.clone(),
            "denied" => target.deny_exec = true,
            "wrong-root" => {
                source.files.as_mut().unwrap().options.hash_path = Some("/other".into())
            }
            _ => {}
        }
        let (a, first) = tests::process_test_connection(source).await;
        let (b, second) = tests::process_test_connection(target).await;
        let result = sftp_copy::copy_between(
            (a, "/source"),
            (b, "/target"),
            true,
            true,
            None,
            None,
            &CancellationToken::new(),
            &|_| {},
        )
        .await;
        let _ = ssh_disconnect(a).await;
        let _ = ssh_disconnect(b).await;
        first.abort();
        second.abort();
        let source_reads = src.read_bytes.load(Ordering::Relaxed);
        let target_reads = dst.read_bytes.load(Ordering::Relaxed);
        eprintln!("resume {mode}, prefix={offset}, SFTP read bytes source={source_reads}, destination={target_reads}");
        if matches!(mode, "mismatch" | "changed" | "wrong-root") {
            assert!(result.is_err(), "{mode}");
            assert_eq!(dst.writes.load(Ordering::Relaxed), 0);
            assert!(*dst.bytes.lock().unwrap() == partial);
        } else {
            result.unwrap();
            assert_eq!(dst.write_offsets.lock().unwrap()[0], offset as u64);
            assert!(*dst.bytes.lock().unwrap() == bytes);
        }
        if matches!(mode, "ok" | "mismatch" | "changed") {
            assert_eq!(target_reads, 0);
            assert_eq!(
                source_reads,
                if mode == "ok" {
                    bytes.len() - offset
                } else {
                    0
                }
            );
        } else {
            assert_eq!(target_reads, offset);
            assert!(source_reads >= offset);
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

#[tokio::test]
async fn relay_uses_advertised_openssh_255kib_chunks() {
    let size = OPENSSH_CHUNK * 3 + 77;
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
                openssh_limits: true,
                ..Default::default()
            },
            Vec::new(),
        ),
        false,
        &CancellationToken::new(),
    )
    .await;
    result.unwrap();
    assert_eq!(src.max_read.load(Ordering::Relaxed), OPENSSH_CHUNK);
    assert_eq!(dst.max_write.load(Ordering::Relaxed), OPENSSH_CHUNK);
    assert_eq!(*dst.bytes.lock().unwrap(), bytes);
    assert!(events.last().unwrap().completed);

    // Asymmetric 255 KiB read -> 4 KiB write splitting must preserve every byte.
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
                ..Default::default()
            },
            Vec::new(),
        ),
        false,
        &CancellationToken::new(),
    )
    .await;
    result.unwrap();
    assert_eq!(src.max_read.load(Ordering::Relaxed), OPENSSH_CHUNK);
    assert_eq!(dst.max_write.load(Ordering::Relaxed), 4096);
    assert_eq!(*dst.bytes.lock().unwrap(), bytes);
    assert!(events.last().unwrap().completed);
}

struct PooledSftpServer {
    channels: HashMap<russh::ChannelId, russh::Channel<russh::server::Msg>>,
    state: Arc<FileState>,
    subsystems: Arc<AtomicUsize>,
    fail_write: Arc<AtomicBool>,
    kill_next_subsystem: Arc<AtomicBool>,
    subsystem_stops: Arc<StdMutex<Vec<CancellationToken>>>,
}

impl russh::server::Handler for PooledSftpServer {
    type Error = russh::Error;

    async fn auth_password(
        &mut self,
        _: &str,
        _: &str,
    ) -> Result<russh::server::Auth, Self::Error> {
        Ok(russh::server::Auth::Accept)
    }

    async fn channel_open_session(
        &mut self,
        channel: russh::Channel<russh::server::Msg>,
        reply: russh::server::ChannelOpenHandle,
        _: &mut russh::server::Session,
    ) -> Result<(), Self::Error> {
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
        self.subsystems.fetch_add(1, Ordering::SeqCst);
        let stop = CancellationToken::new();
        self.subsystem_stops.lock().unwrap().push(stop.clone());
        let state = self.state.clone();
        let options = Options {
            openssh_limits: true,
            fail_write_flag: Some(self.fail_write.clone()),
            ..Default::default()
        };
        let kill_immediately = self.kill_next_subsystem.swap(false, Ordering::SeqCst);
        let stream = channel.into_stream();
        let handle = session.handle();
        tokio::spawn(async move {
            if kill_immediately {
                let _ = handle.close(id).await;
                return;
            }
            russh_sftp::server::run(stream, FileServer { state, options }).await;
            stop.cancelled().await;
            let _ = handle.close(id).await;
        });
        Ok(())
    }
}

#[tokio::test]
async fn pooled_transfer_channels_are_reused_across_copies_and_recovered_when_stale() {
    let bytes = payload(TRANSFER_CHUNK + 19);
    let src_state = Arc::new(FileState {
        exists: AtomicBool::new(true),
        bytes: StdMutex::new(bytes.clone()),
        ..Default::default()
    });
    let dst_state = Arc::new(FileState {
        exists: AtomicBool::new(false),
        ..Default::default()
    });
    let src_subsystems = Arc::new(AtomicUsize::new(0));
    let dst_subsystems = Arc::new(AtomicUsize::new(0));
    let dst_fail = Arc::new(AtomicBool::new(false));
    let src_stops = Arc::new(StdMutex::new(Vec::new()));
    let dst_stops = Arc::new(StdMutex::new(Vec::new()));
    let source = PooledSftpServer {
        channels: HashMap::new(),
        state: src_state.clone(),
        subsystems: src_subsystems.clone(),
        fail_write: Arc::new(AtomicBool::new(false)),
        kill_next_subsystem: Arc::new(AtomicBool::new(false)),
        subsystem_stops: src_stops.clone(),
    };
    let target = PooledSftpServer {
        channels: HashMap::new(),
        state: dst_state.clone(),
        subsystems: dst_subsystems.clone(),
        fail_write: dst_fail.clone(),
        kill_next_subsystem: Arc::new(AtomicBool::new(false)),
        subsystem_stops: dst_stops.clone(),
    };
    let (a, first) = tests::process_test_connection(source).await;
    let (b, second) = tests::process_test_connection(target).await;
    let cancel = CancellationToken::new();

    // Three clean relay copies should reuse the single pooled channel on each side.
    for _ in 0..3 {
        sftp_copy::copy_between(
            (a, "/source"),
            (b, "/target"),
            false,
            true,
            None,
            None,
            &cancel,
            &|_| {},
        )
        .await
        .unwrap();
        assert_eq!(*dst_state.bytes.lock().unwrap(), bytes);
    }
    assert_eq!(src_subsystems.load(Ordering::SeqCst), 1);
    assert_eq!(dst_subsystems.load(Ordering::SeqCst), 1);

    // Kill the pooled server-side channels to simulate stale idle channels;
    // the next copy must transparently reconnect on lstat and succeed.
    for stop in src_stops.lock().unwrap().drain(..) {
        stop.cancel();
    }
    for stop in dst_stops.lock().unwrap().drain(..) {
        stop.cancel();
    }
    tokio::time::sleep(Duration::from_millis(50)).await;
    sftp_copy::copy_between(
        (a, "/source"),
        (b, "/target"),
        false,
        true,
        None,
        None,
        &cancel,
        &|_| {},
    )
    .await
    .unwrap();
    assert_eq!(src_subsystems.load(Ordering::SeqCst), 2);
    assert_eq!(dst_subsystems.load(Ordering::SeqCst), 2);
    assert_eq!(*dst_state.bytes.lock().unwrap(), bytes);

    // An errored transfer must NOT return channels to the pool.
    dst_fail.store(true, Ordering::SeqCst);
    assert!(sftp_copy::copy_between(
        (a, "/source"),
        (b, "/target"),
        false,
        true,
        None,
        None,
        &cancel,
        &|_| {}
    )
    .await
    .is_err());
    dst_fail.store(false, Ordering::SeqCst);
    sftp_copy::copy_between(
        (a, "/source"),
        (b, "/target"),
        false,
        true,
        None,
        None,
        &cancel,
        &|_| {},
    )
    .await
    .unwrap();
    assert_eq!(src_subsystems.load(Ordering::SeqCst), 3);
    assert_eq!(dst_subsystems.load(Ordering::SeqCst), 3);

    // Disconnect must clean up pooled channels and session entries.
    for id in [a, b] {
        assert_eq!(
            session_data(id, |s| s.transfer_sftp_pool.len()).await,
            Some(1)
        );
    }
    let _ = ssh_disconnect(a).await;
    let _ = ssh_disconnect(b).await;
    assert!(!SESSIONS.lock().await.contains_key(&a));
    assert!(!SESSIONS.lock().await.contains_key(&b));
    first.abort();
    second.abort();
}

#[tokio::test(start_paused = true)]
#[ignore = "manual multi-file relay latency benchmark"]
async fn measure_relay_many_small_files() {
    let files = 60usize;
    let size = 16 * 1024;
    let bytes = payload(size);
    let rtt = Duration::from_millis(40);
    let cancel = CancellationToken::new();

    // Baseline: fresh SFTP channel per file (no pooling).
    let start_unpooled = tokio::time::Instant::now();
    for _ in 0..files {
        let (mut src, _) = delayed_relay_leg(bytes.clone(), rtt.as_millis() as u64).await;
        let (mut dst, dst_state) = delayed_relay_leg(Vec::new(), rtt.as_millis() as u64).await;
        sftp_copy::transfer(
            (&mut src, "/source"),
            (&mut dst, "/target"),
            sftp_copy::Plan::Relay(SftpCopyRoute::RelayManual),
            false,
            &mut Default::default(),
            &cancel,
            &|_| {},
        )
        .await
        .unwrap();
        assert_eq!(dst_state.bytes.lock().unwrap().len(), size);
    }
    let unpooled = start_unpooled.elapsed();

    // Pooled: reuse the same pair of SFTP channels across all 60 files.
    let (mut src, _) = delayed_relay_leg(bytes.clone(), rtt.as_millis() as u64).await;
    let (mut dst, dst_state) = delayed_relay_leg(Vec::new(), rtt.as_millis() as u64).await;
    let start_pooled = tokio::time::Instant::now();
    for _ in 0..files {
        sftp_copy::transfer(
            (&mut src, "/source"),
            (&mut dst, "/target"),
            sftp_copy::Plan::Relay(SftpCopyRoute::RelayManual),
            false,
            &mut Default::default(),
            &cancel,
            &|_| {},
        )
        .await
        .unwrap();
        assert_eq!(dst_state.bytes.lock().unwrap().len(), size);
    }
    let pooled = start_pooled.elapsed();
    eprintln!(
        "60 x 16 KiB relay, simulated RTT 40 ms: unpooled={unpooled:?} ({:.1} ms/file), pooled={pooled:?} ({:.1} ms/file)",
        unpooled.as_secs_f64() * 1000.0 / files as f64,
        pooled.as_secs_f64() * 1000.0 / files as f64
    );
}
