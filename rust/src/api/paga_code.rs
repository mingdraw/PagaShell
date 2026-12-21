//! Project-scoped JSON Lines over a separate, authenticated SSH exec channel.
//! The executable is fixed. No path, task name, source text or JSON is shell input.
use std::collections::HashMap;
use std::sync::atomic::{AtomicU32, Ordering};
use std::sync::{Arc, LazyLock, Mutex};
use std::time::Duration;

use anyhow::{anyhow, bail, ensure, Result};
use russh::{client, Channel, ChannelMsg};
use tokio::sync::Mutex as AsyncMutex;
use tokio::time::timeout;
use tokio_util::sync::CancellationToken;

use super::ssh::open_agent_channel;

const REQUEST_LIMIT: usize = 512 * 1024;
const REPLY_LIMIT: usize = 128 * 1024;
static NEXT: AtomicU32 = AtomicU32::new(1);
static CHANNELS: LazyLock<Mutex<HashMap<u32, Arc<ProjectChannel>>>> = LazyLock::new(Mutex::default);

struct ProjectChannel {
    owner: u32,
    closed: CancellationToken,
    channel: AsyncMutex<Option<Channel<client::Msg>>>,
}

fn register(owner: u32) -> Result<(u32, Arc<ProjectChannel>)> {
    let mut channels = CHANNELS.lock().unwrap_or_else(|e| e.into_inner());
    ensure!(channels.len() < 16, "PagaCode 通道数量已达上限");
    let id = NEXT.fetch_add(1, Ordering::Relaxed);
    ensure!(!channels.contains_key(&id), "PagaCode 通道编号重复");
    let item = Arc::new(ProjectChannel {
        owner,
        closed: CancellationToken::new(),
        channel: AsyncMutex::new(None),
    });
    channels.insert(id, item.clone());
    Ok((id, item))
}

pub(super) fn close_session(session_id: u32) {
    CHANNELS
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .retain(|_, item| {
            if item.owner == session_id {
                item.closed.cancel();
                false
            } else {
                true
            }
        });
}

/// Start exactly one PagaCode helper on this existing authenticated session.
pub async fn paga_code_open(session_id: u32) -> Result<u32> {
    let (id, item) = register(session_id)?;
    let result = tokio::select! {
        biased;
        _=item.closed.cancelled()=>Err(anyhow!("SSH 会话已关闭")),
        r=timeout(Duration::from_secs(12),async {
            let mut channel=open_agent_channel(session_id).await?;
            channel.exec(true,"pagacode serve").await.map_err(|_|anyhow!("无法启动 PagaCode"))?;
            loop {
                match channel.wait().await {
                    Some(ChannelMsg::WindowAdjusted { .. }) => continue,
                    Some(ChannelMsg::Success) => break,
                    _ => bail!("无法启动 PagaCode"),
                }
            }
            *item.channel.lock().await=Some(channel);
            Ok(id)
        })=>r.unwrap_or_else(|_|Err(anyhow!("PagaCode 连接超时"))),
    };
    if result.is_err() {
        paga_code_close(session_id, id).await;
    }
    result
}

fn append_frame(reply: &mut Vec<u8>, data: &[u8]) -> Result<bool> {
    ensure!(
        reply.len() + data.len() <= REPLY_LIMIT + 2,
        "PagaCode 响应过大"
    );
    if let Some(pos) = data.iter().position(|&b| b == b'\n') {
        ensure!(pos + 1 == data.len(), "PagaCode 响应帧无效");
        reply.extend_from_slice(&data[..pos]);
        if reply.last() == Some(&b'\r') {
            reply.pop();
        }
        ensure!(
            !reply.is_empty() && reply.len() <= REPLY_LIMIT,
            "PagaCode 响应帧无效"
        );
        return Ok(true);
    }
    reply.extend_from_slice(data);
    Ok(false)
}

struct DiscardOnDrop<'a> {
    item: &'a ProjectChannel,
    guard: Option<tokio::sync::MutexGuard<'a, Option<Channel<client::Msg>>>>,
    disarmed: bool,
}

impl Drop for DiscardOnDrop<'_> {
    fn drop(&mut self) {
        if !self.disarmed {
            self.item.closed.cancel();
            if let Some(mut guard) = self.guard.take() {
                drop(guard.take());
            }
        }
    }
}

async fn exchange_with_timeout(
    item: &ProjectChannel,
    mut frame: String,
    limit: Duration,
) -> Result<String> {
    let guard = item.channel.lock().await;
    let mut tx_guard = DiscardOnDrop {
        item,
        guard: Some(guard),
        disarmed: false,
    };
    if item.closed.is_cancelled() {
        bail!("PagaCode 通道已关闭");
    }
    let guard = tx_guard.guard.as_mut().unwrap();
    let channel = guard
        .as_mut()
        .ok_or_else(|| anyhow!("PagaCode 通道已关闭"))?;
    frame.push('\n');
    let outcome = tokio::select! {
        biased;
        _ = item.closed.cancelled() => Err(anyhow!("PagaCode 通道已关闭")),
        res = timeout(limit, async {
            channel
                .data(frame.as_bytes())
                .await
                .map_err(|_| anyhow!("无法写入 PagaCode"))?;
            let mut reply = Vec::new();
            let mut stderr = 0;
            loop {
                match channel.wait().await {
                    Some(ChannelMsg::Data { data }) => {
                        if append_frame(&mut reply, &data)? {
                            return String::from_utf8(reply)
                                .map_err(|_| anyhow!("PagaCode 响应编码无效"));
                        }
                    }
                    Some(ChannelMsg::ExtendedData { data, .. }) => {
                        // Never forward stderr, which may contain host paths, credentials or source.
                        stderr += data.len();
                        ensure!(stderr <= 8192, "PagaCode 启动异常");
                    }
                    Some(ChannelMsg::Success | ChannelMsg::WindowAdjusted { .. }) => continue,
                    _ => bail!("PagaCode 不可用，请检查远端安装和执行权限"),
                }
            }
        }) => res.unwrap_or_else(|_| Err(anyhow!("PagaCode 请求超时"))),
    };
    if outcome.is_ok() {
        tx_guard.disarmed = true;
    }
    outcome
}

/// One bounded request and response. The channel is discarded after any framing
/// error or timeout, because replaying a mutation or consuming a late reply is unsafe.
pub async fn paga_code_request(
    session_id: u32,
    connection_id: u32,
    frame: String,
) -> Result<String> {
    paga_code_request_with_timeout(session_id, connection_id, frame, Duration::from_secs(60)).await
}

async fn paga_code_request_with_timeout(
    session_id: u32,
    connection_id: u32,
    frame: String,
    limit: Duration,
) -> Result<String> {
    ensure!(
        !frame.is_empty() && frame.len() <= REQUEST_LIMIT && !frame.contains(['\n', '\r']),
        "PagaCode 请求帧无效"
    );
    let item = CHANNELS
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .get(&connection_id)
        .filter(|item| item.owner == session_id)
        .cloned()
        .ok_or_else(|| anyhow!("PagaCode 通道已关闭"))?;
    let result = exchange_with_timeout(&item, frame, limit).await;
    if result.is_err() {
        paga_code_close(session_id, connection_id).await;
    }
    result
}

pub async fn paga_code_close(session_id: u32, connection_id: u32) {
    let item = {
        let mut channels = CHANNELS.lock().unwrap_or_else(|e| e.into_inner());
        if channels
            .get(&connection_id)
            .is_none_or(|c| c.owner != session_id)
        {
            return;
        }
        channels.remove(&connection_id)
    };
    if let Some(item) = item {
        item.closed.cancel();
        let _ = timeout(Duration::from_secs(1), async {
            if let Some(channel) = item.channel.lock().await.take() {
                let _ = channel.eof().await;
                let _ = channel.close().await;
            }
        })
        .await;
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn pagacode_bounds_and_reassembles_utf8() {
        let mut v = Vec::new();
        let line = "{\"test\":\"示例\"}\r\n".as_bytes();
        assert!(!append_frame(&mut v, &line[..10]).unwrap());
        assert!(append_frame(&mut v, &line[10..]).unwrap());
        assert_eq!(String::from_utf8(v).unwrap(), "{\"test\":\"示例\"}");
        assert!(append_frame(&mut vec![], b"one\ntwo\n").is_err());
        assert!(append_frame(&mut vec![0; REPLY_LIMIT], b"a\n").is_err());
    }
    #[tokio::test]
    async fn pagacode_session_isolation_and_cancellation() {
        let (id, channel) = register(u32::MAX).unwrap();
        paga_code_close(0, id).await;
        assert!(!channel.closed.is_cancelled());
        assert!(paga_code_request(0, id, "{}".into()).await.is_err());
        assert!(paga_code_request(u32::MAX, id, "{}\n{}".into())
            .await
            .is_err());
        close_session(u32::MAX);
        assert!(channel.closed.is_cancelled());
    }

    #[tokio::test]
    async fn timeout_cancels_channel_before_releasing_mutex_to_queued_caller() {
        use russh::keys::ssh_key::private::{Ed25519Keypair, KeypairData};
        use russh::keys::PrivateKey;
        use russh::server;
        use std::sync::atomic::{AtomicUsize, Ordering as AtomicOrdering};

        struct StallingServer {
            frames_received: Arc<AtomicUsize>,
            fail_exec: bool,
        }

        impl server::Handler for StallingServer {
            type Error = russh::Error;

            async fn auth_password(
                &mut self,
                _: &str,
                _: &str,
            ) -> Result<server::Auth, Self::Error> {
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

            async fn exec_request(
                &mut self,
                channel: russh::ChannelId,
                _: &[u8],
                session: &mut server::Session,
            ) -> Result<(), Self::Error> {
                if self.fail_exec {
                    session.channel_failure(channel)?;
                    session.close(channel)?;
                } else {
                    session.channel_success(channel)?;
                }
                Ok(())
            }

            async fn data(
                &mut self,
                _: russh::ChannelId,
                _: &[u8],
                _: &mut server::Session,
            ) -> Result<(), Self::Error> {
                self.frames_received.fetch_add(1, AtomicOrdering::AcqRel);
                // Deliberately stall reply to trigger client timeout.
                Ok(())
            }
        }

        async fn start_test_ssh(
            frames: Arc<AtomicUsize>,
            fail_exec: bool,
        ) -> (u32, tokio::task::JoinHandle<()>) {
            let listener = tokio::net::TcpListener::bind(("127.0.0.1", 0))
                .await
                .unwrap();
            let port = listener.local_addr().unwrap().port();
            let srv = tokio::spawn(async move {
                let key = PrivateKey::new(
                    KeypairData::Ed25519(Ed25519Keypair::from_seed(&[77; 32])),
                    "paga-code-timeout-test",
                )
                .unwrap();
                let cfg = Arc::new(server::Config {
                    keys: vec![key],
                    ..Default::default()
                });
                let (sock, _) = listener.accept().await.unwrap();
                let session = server::run_stream(
                    cfg,
                    sock,
                    StallingServer {
                        frames_received: frames,
                        fail_exec,
                    },
                )
                .await
                .unwrap();
                let _ = session.await;
            });
            let hs = super::super::ssh::ssh_handshake("127.0.0.1".into(), port)
                .await
                .unwrap();
            let sid = super::super::ssh::ssh_authenticate(
                hs.session_id,
                hs.fingerprint,
                "u".into(),
                "p".into(),
            )
            .await
            .unwrap();
            (sid, srv)
        }

        // Rejected exec must fail during paga_code_open rather than deferring until first request.
        let frames_err = Arc::new(AtomicUsize::new(0));
        let (bad_sid, bad_srv) = start_test_ssh(frames_err, true).await;
        assert!(paga_code_open(bad_sid).await.is_err());
        super::super::ssh::ssh_disconnect(bad_sid).await.unwrap();
        bad_srv.abort();

        // Queued caller waiting on item.channel must fail without writing a second frame after timeout.
        let frames = Arc::new(AtomicUsize::new(0));
        let (sid, srv) = start_test_ssh(frames.clone(), false).await;
        let cid = paga_code_open(sid).await.unwrap();
        let req1 = tokio::spawn(paga_code_request_with_timeout(
            sid,
            cid,
            r#"{"id":1}"#.into(),
            Duration::from_millis(80),
        ));
        tokio::time::sleep(Duration::from_millis(20)).await;
        let req2 = tokio::spawn(paga_code_request_with_timeout(
            sid,
            cid,
            r#"{"id":2}"#.into(),
            Duration::from_secs(2),
        ));
        assert!(req1.await.unwrap().is_err());
        assert!(req2.await.unwrap().is_err());
        tokio::time::sleep(Duration::from_millis(30)).await;
        assert_eq!(frames.load(AtomicOrdering::Acquire), 1);

        super::super::ssh::ssh_disconnect(sid).await.unwrap();
        srv.abort();
    }
}
