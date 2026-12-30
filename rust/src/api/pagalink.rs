//! Desktop discovery is opt-in per file handshake. The original host and
//! port stay on the SSH session for key verification and checkpoint identity.
use anyhow::{anyhow, bail, ensure, Context, Result};
use std::{net::IpAddr, time::Duration};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};

#[cfg(any(target_os = "macos", target_os = "linux"))]
#[path = "pagalink_unix.rs"]
mod platform;
#[cfg(windows)]
#[path = "pagalink_windows.rs"]
mod platform;

#[cfg(all(test, any(target_os = "macos", target_os = "linux")))]
pub(super) use platform::FIXTURE;

const MAGIC: &[u8; 8] = b"PLSFTP\0\x01";
const UNAVAILABLE: &str = "PagaLink 快速链路不可用，请检查原 VPN 和访问权限";
const CHANGED: &str = "PagaLink 路由已变化，请恢复原 VPN 后重试";
const INVALID: &str = "PagaLink 快速链路响应无效";

pub(super) const AMBIGUOUS: &str = "多个 VPN 同时匹配此服务，PagaLink 无法确定唯一链路";

pub(super) async fn open(
    host: &str,
    port: u16,
    required: Option<&str>,
) -> Result<Option<(platform::Stream, String)>> {
    // Manual loopback mappings and ordinary local services never recurse.
    let local = host.trim_end_matches('.').to_ascii_lowercase();
    if local == "localhost"
        || local.ends_with(".localhost")
        || local
            .parse::<IpAddr>()
            .is_ok_and(|ip| ip.is_loopback() || ip.is_unspecified())
    {
        ensure!(required.is_none(), CHANGED);
        return Ok(None);
    }
    let Some(mut stream) = tokio::time::timeout(Duration::from_secs(1), platform::connect())
        .await
        .context(UNAVAILABLE)?
        .context("无法确认 PagaLink 本机连接，请检查应用和用户权限")?
    else {
        #[cfg(all(test, unix))]
        ensure!(FIXTURE.try_with(|_| ()).is_err(), "fixture missing");
        ensure!(required.is_none(), UNAVAILABLE);
        return Ok(None);
    };
    let profile = negotiate(&mut stream, host, port, required).await?;
    #[cfg(all(test, unix))]
    ensure!(
        profile.is_some() || FIXTURE.try_with(|_| ()).is_err(),
        "fixture target must stay in the mock VPN"
    );
    Ok(profile.map(|id| (stream, id)))
}

async fn negotiate(
    stream: &mut (impl AsyncRead + AsyncWrite + Unpin),
    host: &str,
    port: u16,
    required: Option<&str>,
) -> Result<Option<String>> {
    ensure!(
        (1..=254).contains(&host.len()) && port > 0,
        "无效的 SSH 地址"
    );
    let mut pin = [0; 16];
    if let Some(value) = required {
        hex::decode_to_slice(value, &mut pin).map_err(|_| anyhow!(CHANGED))?;
        ensure!(pin != [0; 16], CHANGED);
    }
    let mut frame = Vec::with_capacity(28 + host.len());
    frame.extend(MAGIC);
    frame.extend(port.to_be_bytes());
    frame.extend((host.len() as u16).to_be_bytes());
    frame.extend(pin);
    frame.extend(host.as_bytes());
    stream.write_all(&frame).await.context(UNAVAILABLE)?;
    let mut response = [0; 25];
    stream
        .read_exact(&mut response)
        .await
        .context(UNAVAILABLE)?;
    ensure!(&response[..8] == MAGIC, INVALID);
    let owner = &response[9..];
    match response[8] {
        1 => {
            ensure!(owner != [0; 16], INVALID);
            ensure!(required.is_none() || owner == pin, CHANGED);
            Ok(Some(hex::encode(owner)))
        }
        2 if required.is_none() && owner == [0; 16] => Ok(None),
        3 if required.is_none() && owner == [0; 16] => bail!(AMBIGUOUS),
        4 => bail!("PagaLink 未授权该 SSH 地址或端口"),
        5 => bail!(UNAVAILABLE),
        2 | 6 => bail!(CHANGED),
        _ => bail!(INVALID),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::io::duplex;

    async fn check(status: u8, owner: [u8; 16], required: Option<&str>) -> Result<Option<String>> {
        let (mut client, mut server) = duplex(80);
        let reply = async {
            let mut frame = [0; 38];
            server.read_exact(&mut frame).await.unwrap();
            assert_eq!(&frame[..12], b"PLSFTP\0\x01\0\x16\0\x0a");
            assert_eq!(&frame[28..], b"files.test");
            let mut result = MAGIC.to_vec();
            result.push(status);
            result.extend(owner);
            result.extend(b"SSH-");
            server.write_all(&result).await.unwrap();
        };
        let (result, _) = tokio::join!(negotiate(&mut client, "files.test", 22, required), reply);
        let mut ssh = [0; 4];
        client.read_exact(&mut ssh).await.unwrap();
        assert_eq!(&ssh, b"SSH-");
        result
    }

    #[tokio::test]
    async fn pagalink_only_initial_unclaimed_permits_fallback() {
        let id = hex::encode([7u8; 16]);
        assert_eq!(check(2, [0; 16], None).await.unwrap(), None);
        assert_eq!(
            check(1, [7; 16], Some(&id)).await.unwrap(),
            Some(id.clone())
        );
        assert!(check(1, [0; 16], None).await.is_err());
        assert!(check(1, [8; 16], Some(&id)).await.is_err());
        assert!(check(2, [0; 16], Some(&id)).await.is_err());
        assert!(check(2, [8; 16], None).await.is_err());
        for status in [0, 3, 4, 5, 6, 7] {
            assert!(check(status, [0; 16], None).await.is_err());
        }
        assert!(open("127.0.0.1", 22, None).await.unwrap().is_none());
        assert!(open("localhost", 22, Some(&id)).await.is_err());
    }

    #[tokio::test]
    async fn pagalink_ambiguity_stops_before_ssh_without_reading_candidates() {
        assert_eq!(
            check(3, [0; 16], None).await.unwrap_err().to_string(),
            AMBIGUOUS
        );
        assert_eq!(
            check(3, [2; 16], None).await.unwrap_err().to_string(),
            INVALID
        );
        let id = hex::encode([7; 16]);
        assert!(check(3, [0; 16], Some(&id)).await.is_err());
    }

    #[tokio::test]
    async fn pagalink_short_or_foreign_reply_cannot_trigger_dns() {
        for reply in [vec![0; 25], MAGIC.to_vec()] {
            let (mut client, mut server) = duplex(80);
            server.write_all(&reply).await.unwrap();
            server.shutdown().await.unwrap();
            assert!(negotiate(&mut client, "files.test", 22, None)
                .await
                .is_err());
        }
    }
}
