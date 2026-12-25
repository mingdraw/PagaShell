//! Local IPC client shared by FRB bindings and unit tests.
use std::{
    collections::HashMap,
    sync::{
        atomic::{AtomicBool, AtomicU64, Ordering},
        Arc, Mutex,
    },
    time::Duration,
};

use anyhow::{anyhow, bail, Context, Result};
use serde::Serialize;
use serde_json::Value;
use tokio::{
    io::{AsyncRead, AsyncWrite, AsyncWriteExt},
    sync::{mpsc, oneshot},
    task::AbortHandle,
};

use super::{
    ipc_server::{open_ui_stream, DaemonHub},
    protocol::{
        encode_frame, read_frame, write_frame, ClientRole, IpcError, IpcMessage,
        IPC_PROTOCOL_VERSION,
    },
};

const CONNECT_TIMEOUT: Duration = Duration::from_secs(5);
#[cfg(test)]
const DEFAULT_REQUEST_TIMEOUT: Duration = Duration::from_secs(30);

type PendingReplies = Arc<Mutex<HashMap<u64, oneshot::Sender<Result<Value, IpcError>>>>>;

pub(crate) struct IpcClient {
    tx: mpsc::Sender<Vec<u8>>,
    pending: PendingReplies,
    next_id: AtomicU64,
    closed: AtomicBool,
    writer_abort: AbortHandle,
    reader_abort: AbortHandle,
    pub hello_ok: HelloMetadata,
}

impl Drop for IpcClient {
    fn drop(&mut self) {
        self.close();
    }
}

fn drain_pending_with_disconnect(pending: &PendingReplies) {
    let waiters: Vec<_> = {
        let mut guard = pending.lock().unwrap_or_else(|e| e.into_inner());
        guard.drain().map(|(_, tx)| tx).collect()
    };
    for tx in waiters {
        let _ = tx.send(Err(IpcError::new(
            "daemon_disconnected",
            "本地服务连接已断开",
        )));
    }
}

#[derive(Clone, Debug)]
pub(crate) struct HelloMetadata {
    pub pid: u32,
    pub version: u32,
    pub ui_already_attached: bool,
}

impl IpcClient {
    pub(crate) async fn connect_local(
        hub: &Arc<DaemonHub>,
        role: ClientRole,
    ) -> Result<(Arc<Self>, mpsc::Receiver<IpcMessage>)> {
        Self::handshake_stream(open_ui_stream(hub.clone()), "", role).await
    }

    pub(crate) async fn open_stream(
        endpoint: &str,
    ) -> Result<impl AsyncRead + AsyncWrite + Unpin + Send + 'static> {
        #[cfg(unix)]
        {
            let stream =
                tokio::time::timeout(CONNECT_TIMEOUT, tokio::net::UnixStream::connect(endpoint))
                    .await
                    .context("连接本地服务超时")?
                    .context("无法连接本地服务套接字")?;
            Ok(stream)
        }
        #[cfg(windows)]
        {
            use tokio::net::windows::named_pipe::ClientOptions;

            let deadline = tokio::time::Instant::now() + CONNECT_TIMEOUT;
            let client = loop {
                match ClientOptions::new().open(endpoint) {
                    Ok(client) => break client,
                    Err(err)
                        if err.raw_os_error() == Some(231) // ERROR_PIPE_BUSY
                            && tokio::time::Instant::now() < deadline =>
                    {
                        tokio::time::sleep(Duration::from_millis(25)).await;
                    }
                    Err(err) => {
                        return Err(anyhow::Error::new(err).context("无法连接本地服务命名管道"));
                    }
                }
            };
            Ok(client)
        }
    }

    pub(crate) async fn connect_with(
        endpoint: &str,
        token: &str,
        role: ClientRole,
    ) -> Result<(Arc<Self>, mpsc::Receiver<IpcMessage>)> {
        let stream = Self::open_stream(endpoint).await?;
        Self::handshake_stream(stream, token, role).await
    }

    async fn handshake_stream<S>(
        stream: S,
        token: &str,
        role: ClientRole,
    ) -> Result<(Arc<Self>, mpsc::Receiver<IpcMessage>)>
    where
        S: AsyncRead + AsyncWrite + Unpin + Send + 'static,
    {
        let (mut reader, mut writer) = tokio::io::split(stream);
        write_frame(
            &mut writer,
            &IpcMessage::Hello {
                token: token.to_owned(),
                role,
                version: IPC_PROTOCOL_VERSION,
            },
        )
        .await?;

        let hello_ok = match tokio::time::timeout(CONNECT_TIMEOUT, read_frame(&mut reader))
            .await
            .context("等待本地服务握手超时")?
            .context("读取本地服务握手失败")?
        {
            Some(IpcMessage::HelloOk {
                pid,
                version,
                ui_already_attached,
            }) => HelloMetadata {
                pid,
                version,
                ui_already_attached,
            },
            _ => bail!("本地服务拒绝了连接或令牌无效"),
        };

        let (tx, mut rx) = mpsc::channel::<Vec<u8>>(128);
        let (incoming_tx, incoming_rx) = mpsc::channel::<IpcMessage>(128);
        let pending: PendingReplies = Arc::new(Mutex::new(HashMap::new()));

        let pending_writer = pending.clone();
        let writer_handle = tokio::spawn(async move {
            while let Some(frame) = rx.recv().await {
                if writer.write_all(&frame).await.is_err() || writer.flush().await.is_err() {
                    rx.close();
                    drain_pending_with_disconnect(&pending_writer);
                    break;
                }
            }
        });

        let pending_reader = pending.clone();
        let reader_handle = tokio::spawn(async move {
            while let Ok(Some(msg)) = read_frame(&mut reader).await {
                match msg {
                    IpcMessage::Response { id, result, error } => {
                        let waiter = {
                            pending_reader
                                .lock()
                                .unwrap_or_else(|e| e.into_inner())
                                .remove(&id)
                        };
                        if let Some(waiter) = waiter {
                            let res = match error {
                                Some(err) => Err(err),
                                None => Ok(result.unwrap_or(Value::Null)),
                            };
                            let _ = waiter.send(res);
                        }
                    }
                    other @ (IpcMessage::Event { .. } | IpcMessage::Callback { .. }) => {
                        let _ = incoming_tx.send(other).await;
                    }
                    _ => {}
                }
            }
            drain_pending_with_disconnect(&pending_reader);
        });

        Ok((
            Arc::new(Self {
                tx,
                pending,
                next_id: AtomicU64::new(1),
                closed: AtomicBool::new(false),
                writer_abort: writer_handle.abort_handle(),
                reader_abort: reader_handle.abort_handle(),
                hello_ok,
            }),
            incoming_rx,
        ))
    }

    /// 主动中止读写任务并拒绝所有在途请求，确保接收端立刻感知断开。
    pub(crate) fn close(&self) {
        self.closed.store(true, Ordering::SeqCst);
        self.writer_abort.abort();
        self.reader_abort.abort();
        drain_pending_with_disconnect(&self.pending);
    }

    #[cfg(test)]
    pub(crate) async fn request(&self, method: &str, params: Value) -> Result<Value> {
        self.request_with_timeout(method, params, DEFAULT_REQUEST_TIMEOUT)
            .await
    }

    pub(crate) async fn request_with_timeout(
        &self,
        method: &str,
        params: impl Serialize,
        timeout: Duration,
    ) -> Result<Value> {
        if self.closed.load(Ordering::SeqCst) {
            bail!("daemon_disconnected:本地服务连接已关闭");
        }
        let id = self.next_id.fetch_add(1, Ordering::Relaxed);
        // RawValue is validated once by the bridge. Pass it through unchanged.
        #[derive(Serialize)]
        struct Request<'a, T> {
            r#type: &'static str,
            id: u64,
            method: &'a str,
            params: T,
        }
        let frame = encode_frame(&Request {
            r#type: "request",
            id,
            method,
            params,
        })?;
        // A stalled writer must not let requests wait forever just to enter
        // the queue. Reserve before registering a reply sender.
        let deadline = tokio::time::Instant::now() + timeout;
        let permit = tokio::time::timeout_at(deadline, self.tx.reserve())
            .await
            .context("daemon_timeout:请求本地服务超时")?
            .context("daemon_disconnected:本地服务连接已关闭")?;
        let (wait_tx, wait_rx) = oneshot::channel();
        {
            self.pending
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .insert(id, wait_tx);
        }
        if self.closed.load(Ordering::SeqCst) {
            self.pending
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .remove(&id);
            bail!("daemon_disconnected:本地服务连接已关闭");
        }
        permit.send(frame);
        match tokio::time::timeout_at(deadline, wait_rx).await {
            Ok(Ok(Ok(value))) => Ok(value),
            Ok(Ok(Err(err))) => Err(anyhow!("{}:{}", err.code, err.message)),
            Ok(Err(_)) => Err(anyhow!("daemon_disconnected:本地服务连接已断开")),
            Err(_) => {
                self.pending
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .remove(&id);
                Err(anyhow!("daemon_timeout:请求本地服务超时"))
            }
        }
    }

    pub(crate) async fn reply_callback(
        &self,
        id: u64,
        result: Option<Value>,
        error: Option<IpcError>,
    ) -> Result<()> {
        if self.closed.load(Ordering::SeqCst) {
            bail!("daemon_disconnected:本地服务连接已关闭");
        }
        self.tx
            .send(encode_frame(&IpcMessage::CallbackReply {
                id,
                result,
                error,
            })?)
            .await
            .map_err(|_| anyhow!("daemon_disconnected:本地服务连接已关闭"))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    async fn connect_open_duplex() -> (
        Arc<IpcClient>,
        mpsc::Receiver<IpcMessage>,
        tokio::task::JoinHandle<()>,
    ) {
        let (client_stream, server_stream) = tokio::io::duplex(4096);
        let server_task = tokio::spawn(async move {
            let (mut reader, mut writer) = tokio::io::split(server_stream);
            let hello = read_frame(&mut reader).await.unwrap();
            assert!(matches!(hello, Some(IpcMessage::Hello { .. })));
            write_frame(
                &mut writer,
                &IpcMessage::HelloOk {
                    pid: 4242,
                    version: IPC_PROTOCOL_VERSION,
                    ui_already_attached: false,
                },
            )
            .await
            .unwrap();
            // 保持写入端开启，验证客户端可以主动结束等待中的读取。
            while let Ok(Some(_)) = read_frame(&mut reader).await {}
            drop(writer);
        });
        let (client, incoming) = IpcClient::handshake_stream(client_stream, "tok", ClientRole::Ui)
            .await
            .unwrap();
        (client, incoming, server_task)
    }

    #[tokio::test]
    async fn a_full_write_queue_respects_the_request_deadline() {
        let (client, _incoming, _server) = connect_open_duplex().await;
        let _held = client
            .tx
            .reserve_many(client.tx.max_capacity())
            .await
            .unwrap();
        let err = client
            .request_with_timeout("daemon.ping", json!({}), Duration::from_millis(10))
            .await
            .unwrap_err();
        assert!(err.to_string().contains("daemon_timeout"));
        assert!(client.pending.lock().unwrap().is_empty());
    }

    #[tokio::test]
    async fn oversize_fails_before_queueing_and_does_not_break_the_next_request() {
        let (client, _incoming, _server) = connect_open_duplex().await;
        let large = "x".repeat(crate::daemon::protocol::MAX_IPC_FRAME_BYTES);
        let err = client
            .request("sync.snapshot", json!({"data":large}))
            .await
            .unwrap_err();
        assert!(err.to_string().starts_with("frame_too_large:"));
        assert!(client.pending.lock().unwrap().is_empty());
        let params: &serde_json::value::RawValue =
            serde_json::from_str(r#"{"nested":[true,1]}"#).unwrap();
        let err = client
            .request_with_timeout("daemon.ping", params, Duration::from_millis(10))
            .await
            .unwrap_err();
        // This test peer reads frames but deliberately never replies.
        assert!(err.to_string().starts_with("daemon_timeout:"));
        assert!(!client.tx.is_closed());
        assert!(client.pending.lock().unwrap().is_empty());
    }

    #[tokio::test]
    async fn close_aborts_io_and_fails_pending_requests_on_open_stream() {
        let (client, mut incoming, _server_task) = connect_open_duplex().await;
        let pending_req = {
            let client = client.clone();
            tokio::spawn(async move { client.request("daemon.ping", json!({})).await })
        };
        tokio::time::sleep(Duration::from_millis(20)).await;

        client.close();

        let closed_ev = tokio::time::timeout(Duration::from_millis(200), incoming.recv())
            .await
            .expect("incoming channel should close promptly after IpcClient::close()");
        assert!(closed_ev.is_none());

        let err = tokio::time::timeout(Duration::from_millis(200), pending_req)
            .await
            .expect("pending request should finish promptly after IpcClient::close()")
            .unwrap()
            .unwrap_err();
        assert!(err.to_string().contains("daemon_disconnected"), "err={err}");
    }

    #[tokio::test]
    async fn drop_aborts_io_and_closes_incoming_on_open_stream() {
        let (client, mut incoming, _server_task) = connect_open_duplex().await;
        drop(client);

        let closed_ev = tokio::time::timeout(Duration::from_millis(200), incoming.recv())
            .await
            .expect("incoming channel should close promptly after dropping IpcClient");
        assert!(closed_ev.is_none());
    }
}
