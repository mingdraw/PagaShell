//! Real SSH channel negotiation and full-duplex I/O with a loopback X11 fixture.
use super::*;
use russh::server;
use tokio::time::timeout;

const LOCAL_COOKIE: [u8; 16] = [0x74; 16];

#[derive(Debug)]
enum Event {
    Request([u8; 16]),
    Shell(server::Handle),
    Input(Vec<u8>),
}

struct Server {
    events: mpsc::UnboundedSender<Event>,
    accept: Option<bool>,
    shell: Option<russh::ChannelId>,
}

impl server::Handler for Server {
    type Error = russh::Error;
    async fn auth_password(&mut self, _: &str, _: &str) -> Result<server::Auth, Self::Error> {
        Ok(server::Auth::Accept)
    }

    async fn channel_open_session(
        &mut self,
        _: russh::Channel<server::Msg>,
        reply: server::ChannelOpenHandle,
        _: &mut server::Session,
    ) -> Result<(), Self::Error> {
        reply.accept().await;
        Ok(())
    }

    async fn x11_request(
        &mut self,
        channel: russh::ChannelId,
        single: bool,
        protocol: &str,
        cookie: &str,
        screen: u32,
        session: &mut server::Session,
    ) -> Result<(), Self::Error> {
        assert!(!single);
        assert_eq!(protocol, "MIT-MAGIC-COOKIE-1");
        assert_eq!(screen, 2);
        assert_eq!(cookie.len(), 32);
        let token =
            std::array::from_fn(|i| u8::from_str_radix(&cookie[i * 2..i * 2 + 2], 16).unwrap());
        assert_ne!(token, LOCAL_COOKIE);
        self.events.send(Event::Request(token)).unwrap();
        match self.accept {
            Some(true) => session.channel_success(channel)?,
            Some(false) => session.channel_failure(channel)?,
            None => {}
        }
        Ok(())
    }

    async fn shell_request(
        &mut self,
        channel: russh::ChannelId,
        session: &mut server::Session,
    ) -> Result<(), Self::Error> {
        self.shell = Some(channel);
        self.events.send(Event::Shell(session.handle())).unwrap();
        session.data(channel, b"shell$ ".to_vec())?;
        Ok(())
    }

    async fn data(
        &mut self,
        channel: russh::ChannelId,
        data: &[u8],
        session: &mut server::Session,
    ) -> Result<(), Self::Error> {
        if self.shell != Some(channel) {
            return Ok(());
        }
        self.events.send(Event::Input(data.to_vec())).unwrap();
        if data == b"exit\r" {
            session.eof(channel)?;
            session.close(channel)?;
        }
        Ok(())
    }
}

fn setup(token: [u8; 16], big: bool) -> Vec<u8> {
    let mut bytes = vec![0; 48];
    bytes[0] = if big { b'B' } else { b'l' };
    for (pos, value) in [(2, 11u16), (6, 18), (8, 16)] {
        let word = if big {
            value.to_be_bytes()
        } else {
            value.to_le_bytes()
        };
        bytes[pos..pos + 2].copy_from_slice(&word);
    }
    bytes[12..30].copy_from_slice(b"MIT-MAGIC-COOKIE-1");
    bytes[32..].copy_from_slice(&token);
    bytes
}

async fn start(
    accept: bool,
    local: Option<Result<std::net::SocketAddr, SshX11Status>>,
) -> (
    u32,
    JoinHandle<()>,
    mpsc::UnboundedReceiver<Event>,
    mpsc::UnboundedReceiver<SshX11Status>,
) {
    let (events, rx) = mpsc::unbounded_channel();
    let (id, server) = tests::process_test_connection(Server {
        events,
        accept: Some(accept),
        shell: None,
    })
    .await;
    let (tx, status) = mpsc::unbounded_channel();
    launch(id, local, tx).await;
    (id, server, rx, status)
}

async fn launch(
    id: u32,
    local: Option<Result<std::net::SocketAddr, SshX11Status>>,
    tx: mpsc::UnboundedSender<SshX11Status>,
) {
    let program = match local {
        None => ShellProgram::Login,
        Some(local) => ShellProgram::X11(ssh_x11::Request::for_test(
            local.map(|address| (address, LOCAL_COOKIE)),
            move |state| tx.send(state).unwrap(),
        )),
    };
    start_shell_program(
        id,
        80,
        24,
        ShellOutput {
            core: Box::new(TerminalCore::new(80, 24, 100)),
            emit: Box::new(move |frame| {
                ssh_terminal_ack(id, frame.frame_id);
                true
            }),
        },
        program,
    )
    .await
    .unwrap();
}

#[tokio::test]
async fn x11_stop_during_negotiation_or_timeout_falls_back_to_a_normal_shell() {
    timeout(Duration::from_secs(12), async {
        for stop in [true, false] {
            let (events, mut rx) = mpsc::unbounded_channel();
            let (id, server) = tests::process_test_connection(Server {
                events,
                accept: None,
                shell: None,
            })
            .await;
            let (tx, mut status) = mpsc::unbounded_channel();
            let starting =
                tokio::spawn(launch(id, Some(Ok("127.0.0.1:6000".parse().unwrap())), tx));
            assert!(matches!(rx.recv().await, Some(Event::Request(_))));
            if stop {
                ssh_stop_x11(id).await;
                timeout(Duration::from_secs(2), starting)
                    .await
                    .unwrap()
                    .unwrap();
                assert_eq!(status.recv().await, None);
            } else {
                starting.await.unwrap();
                assert_eq!(status.recv().await, Some(SshX11Status::Timeout));
            }
            let Some(Event::Shell(handle)) = rx.recv().await else {
                panic!("no fallback shell")
            };
            assert!(handle.channel_open_x11("127.0.0.1", 1234).await.is_err());
            ssh_write(id, b"hello".to_vec()).await.unwrap();
            assert!(matches!(rx.recv().await, Some(Event::Input(data)) if data == b"hello"));
            ssh_disconnect(id).await.unwrap();
            server.abort();
        }
    })
    .await
    .unwrap();
}

#[tokio::test]
async fn x11_swaps_the_cookie_in_both_byte_orders_and_stop_preserves_shell() {
    timeout(Duration::from_secs(10), async {
        let listener = TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
        let (id, task, mut events, mut status) =
            start(true, Some(Ok(listener.local_addr().unwrap()))).await;
        let Some(Event::Request(token)) = events.recv().await else {
            panic!("no X11 request")
        };
        let Some(Event::Shell(handle)) = events.recv().await else {
            panic!("no shell")
        };
        assert_eq!(status.recv().await, Some(SshX11Status::Ready));

        // Invalid setup never even opens the local display socket.
        for position in [0, 2, 6, 8, 15, 32, 47] {
            let mut stream = handle
                .channel_open_x11("127.0.0.1", 1234)
                .await
                .unwrap()
                .into_stream();
            let mut packet = setup(token, false);
            packet[position] ^= 1;
            stream.write_all(&packet).await.unwrap();
            assert_eq!(stream.read(&mut [0; 1]).await.unwrap(), 0);
        }
        assert!(timeout(Duration::from_millis(40), listener.accept())
            .await
            .is_err());

        let mut sockets = Vec::new();
        for big in [false, true] {
            let mut peer = handle
                .channel_open_x11("127.0.0.1", 1234)
                .await
                .unwrap()
                .into_stream();
            let mut packet = setup(token, big);
            packet.extend_from_slice(b"request");
            for chunk in packet.chunks(7) {
                peer.write_all(chunk).await.unwrap();
            }
            let (mut x, _) = listener.accept().await.unwrap();
            let mut received = [0; 48];
            x.read_exact(&mut received).await.unwrap();
            assert_eq!(received.as_slice(), setup(LOCAL_COOKIE, big));
            let response = if big {
                b"\x01\x00\x00\x0b\x00\x00\x00\x01okay"
            } else {
                b"\x01\x00\x0b\x00\x00\x00\x01\x00okay"
            };
            x.write_all(response).await.unwrap();
            let mut actual = [0; 12];
            peer.read_exact(&mut actual).await.unwrap();
            assert_eq!(&actual, response);
            let mut bytes = [0; 7];
            x.read_exact(&mut bytes).await.unwrap();
            assert_eq!(&bytes, b"request");
            sockets.push((x, peer));
        }
        let _idle = handle.channel_open_x11("127.0.0.1", 1234).await.unwrap();
        ssh_stop_x11(id).await;
        for (mut x, mut peer) in sockets {
            assert_eq!(x.read(&mut [0; 1]).await.unwrap(), 0);
            assert_eq!(peer.read(&mut [0; 1]).await.unwrap(), 0);
        }
        assert!(handle.channel_open_x11("127.0.0.1", 1234).await.is_err());
        ssh_write(id, b"hello".to_vec()).await.unwrap();
        assert!(matches!(events.recv().await, Some(Event::Input(data)) if data == b"hello"));
        ssh_disconnect(id).await.unwrap();
        task.abort();
    })
    .await
    .unwrap();
}

#[tokio::test]
async fn ordinary_shell_or_failed_x11_still_accepts_input_and_denies_incoming_channels() {
    timeout(Duration::from_secs(10), async {
        for target in [
            None,
            Some(Err(SshX11Status::NoAuthority)),
            Some(Ok("127.0.0.1:6000".parse().unwrap())),
        ] {
            let (id, task, mut events, mut status) = start(false, target).await;
            match target {
                None => assert_eq!(status.recv().await, None),
                Some(Err(expected)) => assert_eq!(status.recv().await, Some(expected)),
                Some(Ok(_)) => {
                    assert!(matches!(events.recv().await, Some(Event::Request(_))));
                    assert_eq!(status.recv().await, Some(SshX11Status::ServerRejected));
                }
            }
            let Some(Event::Shell(handle)) = events.recv().await else {
                panic!("shell unavailable")
            };
            assert!(handle.channel_open_x11("127.0.0.1", 1234).await.is_err());
            ssh_write(id, b"hello".to_vec()).await.unwrap();
            assert!(matches!(events.recv().await, Some(Event::Input(data)) if data == b"hello"));
            ssh_disconnect(id).await.unwrap();
            task.abort();
        }
    })
    .await
    .unwrap();
}

#[tokio::test]
async fn different_shells_use_distinct_tokens_and_closing_the_shell_revokes_access() {
    timeout(Duration::from_secs(10), async {
        let mut previous = None;
        for _ in 0..2 {
            let (id, task, mut events, mut status) =
                start(true, Some(Ok("127.0.0.1:6000".parse().unwrap()))).await;
            let Some(Event::Request(token)) = events.recv().await else {
                panic!("no request")
            };
            assert_ne!(previous, Some(token));
            previous = Some(token);
            let Some(Event::Shell(handle)) = events.recv().await else {
                panic!("no shell")
            };
            assert_eq!(status.recv().await, Some(SshX11Status::Ready));
            ssh_write(id, b"exit\r".to_vec()).await.unwrap();
            assert_eq!(status.recv().await, None);
            assert!(handle.channel_open_x11("127.0.0.1", 1234).await.is_err());
            ssh_disconnect(id).await.unwrap();
            task.abort();
        }
    })
    .await
    .unwrap();
}

#[tokio::test]
async fn x11_rejection_and_channel_capacity_do_not_stall_other_ssh_work() {
    timeout(Duration::from_secs(10), async {
        let (id, task, mut events, mut status) =
            start(true, Some(Ok("127.0.0.1:6000".parse().unwrap()))).await;
        assert!(matches!(events.recv().await, Some(Event::Request(_))));
        let Some(Event::Shell(handle)) = events.recv().await else {
            panic!("no shell")
        };
        assert_eq!(status.recv().await, Some(SshX11Status::Ready));
        let mut waiting = Vec::new();
        for _ in 0..32 {
            waiting.push(
                handle
                    .channel_open_x11("127.0.0.1", 1234)
                    .await
                    .unwrap()
                    .into_stream(),
            );
        }
        assert!(handle.channel_open_x11("127.0.0.1", 1234).await.is_err());
        ssh_stop_x11(id).await;
        for mut stream in waiting {
            assert_eq!(stream.read(&mut [0; 1]).await.unwrap(), 0);
        }
        let mut rejected = tokio::task::JoinSet::new();
        for _ in 0..32 {
            let handle = handle.clone();
            rejected.spawn(async move {
                assert!(handle.channel_open_x11("127.0.0.1", 1234).await.is_err());
            });
        }
        ssh_write(id, b"hello".to_vec()).await.unwrap();
        assert!(matches!(events.recv().await, Some(Event::Input(data)) if data == b"hello"));
        while let Some(result) = rejected.join_next().await {
            result.unwrap();
        }
        ssh_disconnect(id).await.unwrap();
        task.abort();
    })
    .await
    .unwrap();
}

#[tokio::test]
async fn x11_reports_local_rejection_and_recovers_on_the_next_window() {
    timeout(Duration::from_secs(10), async {
        let listener = TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
        let (id, task, mut events, mut status) =
            start(true, Some(Ok(listener.local_addr().unwrap()))).await;
        let Some(Event::Request(token)) = events.recv().await else {
            panic!("no request")
        };
        let Some(Event::Shell(handle)) = events.recv().await else {
            panic!("no shell")
        };
        assert_eq!(status.recv().await, Some(SshX11Status::Ready));
        for ok in [false, true] {
            let mut peer = handle
                .channel_open_x11("127.0.0.1", 1234)
                .await
                .unwrap()
                .into_stream();
            peer.write_all(&setup(token, false)).await.unwrap();
            let (mut x, _) = listener.accept().await.unwrap();
            x.read_exact(&mut [0; 48]).await.unwrap();
            let response = [u8::from(ok), 0, 11, 0, 0, 0, 8, 0];
            x.write_all(&response).await.unwrap();
            if ok {
                assert_eq!(status.recv().await, Some(SshX11Status::Ready));
                let mut received = [0; 8];
                peer.read_exact(&mut received).await.unwrap();
                assert_eq!(received, response);
            } else {
                assert_eq!(status.recv().await, Some(SshX11Status::Interrupted));
                assert_eq!(peer.read(&mut [0; 1]).await.unwrap(), 0);
            }
        }
        ssh_disconnect(id).await.unwrap();
        task.abort();
    })
    .await
    .unwrap();
}
