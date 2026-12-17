//! Optional end-to-end regression using a stock server. No mosh-client or
//! machine-wide SSH service is needed. Only loopback sockets are used.
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr};
use std::time::Duration;

use tokio::net::UdpSocket;
use tokio::sync::{mpsc, watch};
use tokio::time::timeout;
use zeroize::Zeroizing;

use super::tests::{contains, next_matching};
use super::{
    attach, local_terminal_close, local_terminal_resize, local_terminal_write, terminal, Renderer,
};
use crate::api::ssh::{mosh_open, ssh_disconnect, tests::mosh_test_connection};
use crate::api::terminal::TerminalFrame;

// The server sees a different UDP source port after the interruption. Neither
// direction is forwarded while offline. Keep the client's destination fixed.
async fn relay(socket: UdpSocket, server: SocketAddr, mut online: watch::Receiver<bool>) {
    let mut upstream = UdpSocket::bind((server.ip(), 0)).await.unwrap();
    let mut client = None;
    let mut a = [0; 2048];
    let mut b = [0; 2048];
    loop {
        tokio::select! {
            result = online.changed() => {
                if result.is_err() { break; }
                if *online.borrow_and_update() {
                    upstream = UdpSocket::bind((server.ip(), 0)).await.unwrap();
                }
            }
            result = socket.recv_from(&mut a) => {
                let (count, addr) = result.unwrap();
                client = Some(addr);
                if *online.borrow() {
                    upstream.send_to(&a[..count], server).await.unwrap();
                }
            }
            result = upstream.recv_from(&mut b) => {
                let (count, addr) = result.unwrap();
                if let Some(target) = client.filter(|_| addr == server && *online.borrow()) {
                    socket.send_to(&b[..count], target).await.unwrap();
                }
            }
        }
    }
}

async fn launch(script: &str) -> (Zeroizing<String>, SocketAddr) {
    launch_on(Ipv4Addr::LOCALHOST.into(), script).await
}

async fn launch_on(ip: IpAddr, script: &str) -> (Zeroizing<String>, SocketAddr) {
    let server =
        std::env::var_os("PAGASHELL_TEST_MOSH_SERVER").unwrap_or_else(|| "mosh-server".into());
    let child = tokio::process::Command::new(server)
        .env("SSH_CONNECTION", format!("{ip} 10001 {ip} 22"))
        .env("LANG", "en_US.UTF-8")
        .args([
            "new",
            "-s",
            "-c",
            "256",
            "-l",
            "LANG=C.UTF-8",
            "--",
            "/bin/sh",
            "-c",
            script,
        ])
        .output()
        .await
        .unwrap();
    assert!(child.status.success(), "stock mosh-server failed to launch");
    let reply = Zeroizing::new(
        String::from_utf8(child.stdout)
            .map_err(|_| ())
            .expect("non-UTF8 bootstrap"),
    );
    let server = crate::mosh::Bootstrap::parse((ip, 22).into(), reply.as_bytes()).unwrap();
    (reply, server.server_addr())
}

async fn bootstrap(
    reply: &str,
    address: SocketAddr,
    port: u16,
) -> (u32, tokio::task::JoinHandle<()>) {
    let forwarded = reply.replacen(
        &format!("MOSH CONNECT {} ", address.port()),
        &format!("MOSH CONNECT {port} "),
        1,
    );
    mosh_test_connection(
        address.ip(),
        forwarded.into_bytes(),
        0,
        format!("mosh-server new -s -c 256 -l LANG=C.UTF-8 -p {port}"),
    )
    .await
}

async fn connect(
    reply: &str,
    address: SocketAddr,
    port: u16,
    cols: u32,
    rows: u32,
) -> (
    u32,
    mpsc::UnboundedReceiver<TerminalFrame>,
    tokio_util::sync::DropGuard,
) {
    let (ssh_id, ssh_task) = bootstrap(reply, address, port).await;
    let id = mosh_open(ssh_id, Some(port.to_string()), cols, rows)
        .await
        .unwrap();
    ssh_disconnect(ssh_id).await.unwrap();
    timeout(Duration::from_secs(3), ssh_task)
        .await
        .unwrap()
        .unwrap();
    let local = terminal(id).await.unwrap();
    let cancel = local.cancel.clone().drop_guard();
    let (tx, frames) = mpsc::unbounded_channel();
    attach(
        &local,
        Renderer {
            scrollback: 100,
            emit: Box::new(move |frame| tx.send(frame).is_ok()),
        },
    )
    .await
    .unwrap();
    (id, frames, cancel)
}

async fn released(address: SocketAddr) {
    timeout(Duration::from_secs(5), async {
        while UdpSocket::bind(address).await.is_err() {
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
    })
    .await
    .expect("remote shell did not release its UDP port");
}

#[tokio::test]
#[ignore = "requires stock mosh-server on PATH or PAGASHELL_TEST_MOSH_SERVER"]
async fn embedded_mosh_cancel_during_one_way_bootstrap_releases_server() {
    let (reply, address) = launch("printf 'ATTACHED\\n'; IFS= read -r line").await;
    let socket = UdpSocket::bind((Ipv4Addr::LOCALHOST, 0)).await.unwrap();
    let port = socket.local_addr().unwrap().port();
    let (ssh_id, ssh_task) = bootstrap(&reply, address, port).await;
    let (responded, first_response) = tokio::sync::oneshot::channel();
    let tunnel = tokio::spawn(async move {
        let mut responded = Some(responded);
        let mut packet = [0; 2048];
        loop {
            let (n, from) = socket.recv_from(&mut packet).await.unwrap();
            if from == address {
                if let Some(sender) = responded.take() {
                    let _ = sender.send(());
                }
                continue; // All replies to the client are lost.
            }
            socket.send_to(&packet[..n], address).await.unwrap();
        }
    });
    let opening = tokio::spawn(mosh_open(ssh_id, Some(port.to_string()), 80, 24));
    timeout(Duration::from_secs(3), first_response)
        .await
        .unwrap()
        .unwrap();
    ssh_disconnect(ssh_id).await.unwrap();
    let result = timeout(Duration::from_secs(2), opening)
        .await
        .unwrap()
        .unwrap();
    assert_eq!(result.unwrap_err().to_string(), "连接已取消");
    released(address).await;
    tunnel.abort();
    ssh_task.abort();
}

#[tokio::test]
#[ignore = "requires stock mosh-server on PATH or PAGASHELL_TEST_MOSH_SERVER"]
async fn embedded_mosh_roams_resizes_and_closes_a_stock_server() {
    check_roaming(Ipv4Addr::LOCALHOST.into()).await;
}

#[tokio::test]
#[ignore = "requires an IPv6-capable stock mosh-server on PATH or PAGASHELL_TEST_MOSH_SERVER"]
async fn embedded_mosh_roams_resizes_and_closes_over_ipv6() {
    check_roaming(Ipv6Addr::LOCALHOST.into()).await;
}

async fn check_roaming(ip: IpAddr) {
    let (reply, address) = launch_on(
        ip,
        r#"stty -echo
           printf 'MOSH_READY\n'
           while [ "$(stty size)" != "33 96" ]; do sleep 0.05; done
           printf 'MOSH_RESIZED\n'
           while IFS= read -r line; do printf 'seen:<%s> ' "$line"; stty size; done"#,
    )
    .await;
    let socket = UdpSocket::bind((ip, 0)).await.unwrap();
    let port = socket.local_addr().unwrap().port();
    let (online, status) = watch::channel(true);
    let tunnel = tokio::spawn(relay(socket, address, status));
    let (id, mut frames, _cancel) = connect(&reply, address, port, 80, 24).await;
    let mut interrupted = terminal(id)
        .await
        .unwrap()
        .mosh_interrupted
        .clone()
        .unwrap();
    let initial = next_matching(id, &mut frames, |f| contains(f, "MOSH_READY")).await;
    assert!(!contains(&initial, "MOSH CONNECT"));
    local_terminal_resize(id, 96, 33).await;
    next_matching(id, &mut frames, |f| contains(f, "MOSH_RESIZED")).await;
    local_terminal_write(id, b"hello\r".to_vec()).await.unwrap();
    let resized = next_matching(id, &mut frames, |f| contains(f, "seen:<hello> 33 96")).await;
    assert_eq!((resized.columns, resized.rows), (96, 33));

    online.send_replace(false);
    timeout(Duration::from_secs(14), interrupted.wait_for(|v| *v))
        .await
        .unwrap()
        .unwrap();
    local_terminal_write(id, "恢复\r".as_bytes().to_vec())
        .await
        .unwrap();
    online.send_replace(true);
    timeout(Duration::from_secs(12), interrupted.wait_for(|v| !*v))
        .await
        .unwrap()
        .unwrap();
    next_matching(id, &mut frames, |f| contains(f, "seen:<恢复>")).await;
    timeout(Duration::from_secs(3), local_terminal_close(id))
        .await
        .unwrap();
    assert!(terminal(id).await.is_err());
    released(address).await;
    tunnel.abort();
}

// The first upload and first download fragment disappear. The next two
// download packets arrive out of order. Duplicates include short ACKs.
async fn lossy_relay(socket: UdpSocket, server: SocketAddr) -> (usize, usize) {
    let upstream = UdpSocket::bind((Ipv4Addr::LOCALHOST, 0)).await.unwrap();
    upstream.connect(server).await.unwrap();
    let mut client = None;
    let (mut a, mut b) = ([0; 2048], [0; 2048]);
    let (mut upload, mut download) = (0, 0);
    let mut held = None;
    loop {
        tokio::select! {
            result = socket.recv_from(&mut a) => {
                let (n, addr) = result.unwrap();
                client = Some(addr);
                if n > 1000 {
                    upload += 1;
                    if upload == 1 { continue; }
                }
                if upstream.send(&a[..n]).await.is_err() { break; }
                let _ = upstream.send(&a[..n]).await;
            }
            result = upstream.recv(&mut b) => {
                let Ok(n) = result else { break };
                let dest = client.unwrap();
                if n > 1000 {
                    download += 1;
                    if download == 1 { continue; }
                    if download == 2 {
                        held = Some(b[..n].to_vec());
                        continue;
                    }
                }
                socket.send_to(&b[..n], dest).await.unwrap();
                if let Some(bytes) = held.take() {
                    socket.send_to(&bytes, dest).await.unwrap();
                }
                socket.send_to(&b[..n], dest).await.unwrap();
            }
            _ = tokio::time::sleep(Duration::from_secs(2)), if upload > 0 && download > 0 => break,
        }
    }
    (upload, download)
}

#[tokio::test]
#[ignore = "requires stock mosh-server on PATH or PAGASHELL_TEST_MOSH_SERVER"]
async fn embedded_mosh_pastes_once_over_lossy_udp_and_receives_remote_exit() {
    let (reply, address) = launch(
        r#"stty -echo
           printf 'PASTE_READY\n'
           awk 'BEGIN { srand(7); for (i=0; i<46; ++i) {
             for (j=0; j<140; ++j) printf "%c", 33+int(rand()*90)
             print ""
           } }'
           printf 'LARGE_FRAME_READY\n'
           n=0
           while IFS= read -r line; do
             [ "$line" = "DONE" ] && break
             n=$((n+1))
             case "$line" in "$n:"*) ;; *) printf 'BAD_ORDER\n'; exit 1 ;; esac
           done
           printf 'RECEIVED_ONCE_%d\n' "$n"
           IFS= read -r line
           printf 'GOODBYE_%s\n' "$line""#,
    )
    .await;
    let socket = UdpSocket::bind((Ipv4Addr::LOCALHOST, 0)).await.unwrap();
    let port = socket.local_addr().unwrap().port();
    let tunnel = tokio::spawn(lossy_relay(socket, address));
    let (id, mut frames, _cancel) = connect(&reply, address, port, 160, 52).await;
    let mut stopped = terminal(id).await.unwrap().stopped.clone();
    next_matching(id, &mut frames, |f| contains(f, "LARGE_FRAME_READY")).await;

    // More than one input window, with enough entropy to require fragmentation.
    let mut paste = String::new();
    let mut state = 7u32;
    for n in 1..=160 {
        paste.push_str(&format!("{n}:"));
        for _ in 0..96 {
            state = state.wrapping_mul(1664525).wrapping_add(1013904223);
            paste.push((b'a' + ((state >> 24) % 26) as u8) as char);
        }
        paste.push('\r');
    }
    paste.push_str("DONE\r");
    local_terminal_write(id, paste.into_bytes()).await.unwrap();
    next_matching(id, &mut frames, |f| contains(f, "RECEIVED_ONCE_160")).await;
    local_terminal_write(id, b"FINAL\r".to_vec()).await.unwrap();
    next_matching(id, &mut frames, |f| contains(f, "GOODBYE_FINAL")).await;
    timeout(Duration::from_secs(4), async {
        while let Some(frame) = frames.recv().await {
            super::local_terminal_ack(id, frame.frame_id).await;
        }
    })
    .await
    .expect("remote exit did not close the stream");
    // The last frame can reach the UI before the UDP exit ACK is retried.
    timeout(Duration::from_secs(3), stopped.wait_for(|done| *done))
        .await
        .expect("remote exit left a registered terminal")
        .unwrap();
    released(address).await;
    let (up, down) = timeout(Duration::from_secs(4), tunnel)
        .await
        .unwrap()
        .unwrap();
    assert!(up > 2 && down > 2, "must exercise loss in both directions");
    assert!(terminal(id).await.is_err());
}

#[tokio::test]
#[ignore = "requires stock mosh-server on PATH or PAGASHELL_TEST_MOSH_SERVER"]
async fn embedded_mosh_resynchronizes_after_one_way_loss_during_animation() {
    let (reply, address) = launch(
        r#"stty -echo
           printf 'START_STREAM\n'
           IFS= read -r line
           i=0
           while [ "$i" -lt 90 ]; do
             i=$((i+1))
             printf '\rUPDATE_%03d' "$i"
             sleep 0.03
           done
           printf '\rSTREAM_FINISHED\n'
           IFS= read -r line
           printf 'REPLY_%s\n' "$line"
           IFS= read -r line"#,
    )
    .await;
    let socket = UdpSocket::bind((Ipv4Addr::LOCALHOST, 0)).await.unwrap();
    let port = socket.local_addr().unwrap().port();
    let (allow_ack, gate) = watch::channel(true);
    let (allow_display, display) = watch::channel(true);
    let tunnel = tokio::spawn(async move {
        let upstream = UdpSocket::bind((Ipv4Addr::LOCALHOST, 0)).await.unwrap();
        upstream.connect(address).await.unwrap();
        let mut client = None;
        let (mut a, mut b) = ([0; 2048], [0; 2048]);
        loop {
            tokio::select! {
                result = socket.recv_from(&mut a) => {
                    let (n, addr) = result.unwrap();
                    client = Some(addr);
                    if *gate.borrow() && upstream.send(&a[..n]).await.is_err() { break; }
                }
                result = upstream.recv(&mut b) => {
                    let Ok(n) = result else { break };
                    if *display.borrow() {
                        socket.send_to(&b[..n], client.unwrap()).await.unwrap();
                    }
                }
            }
        }
    });
    let (id, mut frames, _cancel) = connect(&reply, address, port, 80, 24).await;
    next_matching(id, &mut frames, |f| contains(f, "START_STREAM")).await;
    local_terminal_write(id, b"stream\r".to_vec())
        .await
        .unwrap();
    next_matching(id, &mut frames, |f| contains(f, "UPDATE_")).await;
    allow_ack.send_replace(false);
    // Let the sender run past its state-history window, then lose the next
    // segment in both directions so it cannot assume our last visible state.
    next_matching(id, &mut frames, |f| contains(f, "UPDATE_02")).await;
    allow_display.send_replace(false);
    tokio::time::sleep(Duration::from_millis(1300)).await;
    allow_display.send_replace(true);
    allow_ack.send_replace(true);
    next_matching(id, &mut frames, |f| contains(f, "STREAM_FINISHED")).await;
    local_terminal_write(id, b"OK\r".to_vec()).await.unwrap();
    next_matching(id, &mut frames, |f| contains(f, "REPLY_OK")).await;
    local_terminal_close(id).await;
    released(address).await;
    tunnel.abort();
}
