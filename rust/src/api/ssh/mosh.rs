//! SSH bootstrap for Mosh. Keep server output and the session key out of the
//! terminal, recordings, Dart, process arguments and error messages.
use std::net::{IpAddr, SocketAddr};
use std::ops::RangeInclusive;
use std::time::Duration;

use anyhow::{anyhow, ensure, Context, Result};
use futures_util::stream::{FuturesUnordered, StreamExt};
use tokio::net::{lookup_host, TcpStream};
use zeroize::Zeroizing;

use super::{bounded_exec, ReadOnlyExecPolicy, SESSIONS};
use crate::mosh::Bootstrap;

const INVALID_PORT: &str = "Mosh UDP 端口或范围无效";
const INVALID_REPLY: &str = "mosh-server 启动响应无效，请检查服务端版本和 UDP 端口";
const SSH_FAILED: &str = "无法建立 Mosh 的 SSH 连接";
const POLICY: ReadOnlyExecPolicy = ReadOnlyExecPolicy {
    overall_timeout: Some(Duration::from_secs(12)),
    closed: "连接已取消",
    timeout: "启动远端 mosh-server 超时",
    connection: "无法启动远端 mosh-server，请检查 SSH 执行权限",
    denied: "无法启动远端 mosh-server，请检查 SSH 执行权限",
    too_large: INVALID_REPLY,
    incomplete: INVALID_REPLY,
};

pub(super) async fn connect(host: &str, port: u16) -> Result<(TcpStream, SocketAddr)> {
    let host = host
        .strip_prefix('[')
        .and_then(|s| s.strip_suffix(']'))
        .filter(|s| s.contains(':'))
        .unwrap_or(host);
    let addresses = lookup_host((host, port))
        .await
        .map_err(|_| anyhow!(SSH_FAILED))?
        .map(|addr| match addr.ip().to_canonical() {
            IpAddr::V4(ip) => SocketAddr::from((ip, addr.port())),
            IpAddr::V6(_) => addr,
        })
        .collect();
    let stream = dial(addresses).await?;
    let _ = stream.set_nodelay(true);
    let peer = stream.peer_addr().context(SSH_FAILED)?;
    Ok((stream, peer))
}

// Keep the resolver's first choice, but don't let a blackholed route consume
// the whole SSH handshake deadline. Race TCP only, before SSH trust or auth.
async fn dial(mut addresses: Vec<SocketAddr>) -> Result<TcpStream> {
    let first = addresses.first().context(SSH_FAILED)?;
    if let Some(other) = addresses
        .iter()
        .position(|addr| addr.is_ipv6() != first.is_ipv6())
    {
        addresses[1..=other].rotate_right(1);
    }
    let mut addresses = addresses.into_iter();
    let mut pending = FuturesUnordered::new();
    loop {
        if let Some(address) = addresses.next() {
            pending.push(TcpStream::connect(address));
        }
        tokio::select! {
            biased;
            result = pending.next() => match result {
                Some(Ok(stream)) => return Ok(stream),
                Some(Err(_)) => continue,
                None => anyhow::bail!(SSH_FAILED),
            },
            _ = tokio::time::sleep(Duration::from_millis(250)), if !addresses.as_slice().is_empty() => (),
        }
    }
}

fn port(value: &str) -> Result<u16> {
    ensure!(
        !value.starts_with('0') && value.bytes().all(|b| b.is_ascii_digit()),
        INVALID_PORT
    );
    value.parse().map_err(|_| anyhow!(INVALID_PORT))
}

fn launch(ports: Option<&str>) -> Result<(String, RangeInclusive<u16>)> {
    let mut command = String::from("mosh-server new -s -c 256 -l LANG=C.UTF-8");
    let Some(ports) = ports else {
        return Ok((command, 1..=u16::MAX));
    };
    // Rebuild the argument exclusively from parsed integers before SSH exec.
    let (first, last) = ports.split_once(':').unwrap_or((ports, ports));
    let (first, last) = (port(first)?, port(last)?);
    ensure!(first <= last, INVALID_PORT);
    command.push_str(&format!(" -p {first}"));
    if first != last {
        command.push_str(&format!(":{last}"));
    }
    Ok((command, first..=last))
}

fn parse(
    peer: SocketAddr,
    ports: RangeInclusive<u16>,
    output: &[u8],
    exit_code: u32,
) -> Result<Bootstrap> {
    ensure!(
        exit_code != 127,
        "远端未找到 mosh-server，请安装 Mosh 并检查 PATH"
    );
    ensure!(
        exit_code == 0,
        "无法启动远端 mosh-server，请检查 UTF-8 环境和 UDP 端口占用"
    );
    let bootstrap = Bootstrap::parse(peer, output).map_err(|_| anyhow!(INVALID_REPLY))?;
    ensure!(
        ports.contains(&bootstrap.server_addr().port()),
        INVALID_REPLY
    );
    Ok(bootstrap)
}

pub(super) async fn open(
    session_id: u32,
    ports: Option<&str>,
    cols: u32,
    rows: u32,
) -> Result<u32> {
    let (command, range) = launch(ports)?;
    let (peer, cancel) = SESSIONS
        .lock()
        .await
        .get(&session_id)
        .and_then(|entry| entry.mosh.clone())
        .context("Mosh 仅支持直连，请检查服务配置")?;
    let bootstrap = {
        let (output, code) = tokio::select! {
            _ = cancel.cancelled() => anyhow::bail!(POLICY.closed),
            result = bounded_exec(session_id, command, &POLICY, 4096, POLICY.connection, None, None) => result?,
        };
        parse(peer, range, &Zeroizing::new(output), code)?
    };
    crate::api::local_terminal::open_mosh(bootstrap, cols, rows, cancel).await
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::net::{Ipv4Addr, Ipv6Addr, SocketAddrV6};
    use tokio::net::TcpListener;

    #[tokio::test]
    async fn mosh_ssh_uses_the_connected_peer_for_ipv4_ipv6_and_hostnames() {
        for (bind, host) in [
            ("127.0.0.1:0", "127.0.0.1"),
            ("127.0.0.1:0", "::ffff:127.0.0.1"),
            ("127.0.0.1:0", "localhost"),
            ("[::1]:0", "::1"),
            ("[::1]:0", "[::1]"),
        ] {
            let listener = TcpListener::bind(bind).await.unwrap();
            let expected = listener.local_addr().unwrap();
            let (stream, peer) = connect(host, expected.port()).await.unwrap();
            assert_eq!(peer, expected);
            assert_eq!(peer, stream.peer_addr().unwrap());
        }
    }

    #[tokio::test]
    async fn mosh_tries_the_other_address_family_after_a_failed_route() {
        let v4 = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await.unwrap();
        let v6 = TcpListener::bind((Ipv6Addr::LOCALHOST, 0)).await.unwrap();
        let a = v4.local_addr().unwrap();
        let b = v6.local_addr().unwrap();
        for (mut unavailable, available) in [(a, b), (b, a)] {
            unavailable.set_port(0);
            let connected = dial(vec![unavailable, unavailable, available])
                .await
                .unwrap();
            assert_eq!(connected.peer_addr().unwrap(), available);
        }
        assert!(dial(Vec::new()).await.is_err());
    }

    #[tokio::test]
    async fn mosh_exec_errors_never_include_remote_output() {
        for (code, expected) in [(0, "响应无效"), (127, "未找到"), (1, "端口占用")] {
            let (id, task) = super::super::tests::mosh_test_connection(
                Ipv4Addr::LOCALHOST.into(),
                b"MOSH CONNECT 1234 private-material".to_vec(),
                code,
                launch(Some("60000:60050")).unwrap().0,
            )
            .await;
            let error = open(id, Some("60000:60050"), 80, 24).await.unwrap_err();
            assert!(error.to_string().contains(expected));
            assert!(!format!("{error:?}").contains("private-material"));
            super::super::ssh_disconnect(id).await.unwrap();
            task.abort();
        }
    }

    #[tokio::test]
    async fn mosh_disconnect_cancels_udp_attachment() {
        let blackhole = tokio::net::UdpSocket::bind("127.0.0.1:0").await.unwrap();
        let port = blackhole.local_addr().unwrap().port();
        let (id, task) = super::super::tests::mosh_test_connection(
            Ipv4Addr::LOCALHOST.into(),
            format!("MOSH CONNECT {port} AAAAAAAAAAAAAAAAAAAAAA\n").into_bytes(),
            0,
            launch(None).unwrap().0,
        )
        .await;
        let pending = tokio::spawn(open(id, None, 80, 24));
        tokio::time::timeout(Duration::from_secs(3), blackhole.recv_from(&mut [0; 2048]))
            .await
            .unwrap()
            .unwrap();
        super::super::ssh_disconnect(id).await.unwrap();
        let result = tokio::time::timeout(Duration::from_secs(2), pending)
            .await
            .unwrap()
            .unwrap();
        assert_eq!(result.unwrap_err().to_string(), "连接已取消");
        task.abort();
    }

    #[test]
    fn mosh_command_is_built_from_validated_ports_only() {
        assert!(!launch(None).unwrap().0.contains(" -p "));
        for item in ["60001", "60000:61000", "1:65535"] {
            let (command, _) = launch(Some(item)).unwrap();
            assert!(command.ends_with(&format!(" -p {item}")));
        }
        for item in [
            "", "0", "+1", "010", "65536", "2:1", "1:", "2:3:4", "8\n", "9;id", "0:5",
        ] {
            assert!(launch(Some(item)).is_err());
        }
    }

    #[test]
    fn mosh_bootstrap_is_bound_to_ssh_peer_and_rejects_ambiguous_output() {
        let line = "MOSH CONNECT 60007 AAAAAAAAAAAAAAAAAAAAAA\r\n";
        let peer = SocketAddr::from((Ipv4Addr::LOCALHOST, 22));
        let range = 60000..=61000;
        let bootstrap =
            parse(peer, range.clone(), format!("banner\n{line}").as_bytes(), 0).unwrap();
        assert_eq!(bootstrap.server_addr().ip(), peer.ip());
        assert_eq!(bootstrap.server_addr().port(), 60007);
        let scoped = SocketAddrV6::new("fe80::1".parse().unwrap(), 2222, 0, 7);
        let bootstrap = parse(scoped.into(), range.clone(), line.as_bytes(), 0).unwrap();
        let mut expected = scoped;
        expected.set_port(60007);
        assert_eq!(bootstrap.server_addr(), SocketAddr::V6(expected));
        for (output, code) in [
            ("bad".to_string(), 0),
            (line.repeat(2), 0),
            (line.to_string(), 127),
            (line.to_string(), 1),
        ] {
            let error = parse(peer, range.clone(), output.as_bytes(), code).unwrap_err();
            assert!(!format!("{error:?}").contains("AAAA"));
            assert_eq!(error.to_string().contains("未找到"), code == 127);
        }
        assert!(parse(peer, 60001..=60002, line.as_bytes(), 0).is_err());
    }
}
