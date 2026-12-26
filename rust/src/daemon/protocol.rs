//! Length-prefixed JSON IPC protocol shared by the Rust daemon and local clients.
use std::io;

use anyhow::{anyhow, ensure, Context, Result};
use serde::{de::DeserializeOwned, Deserialize, Serialize};
use serde_json::Value;
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};

pub(crate) const IPC_PROTOCOL_VERSION: u32 = 1;
pub(crate) const MAX_IPC_FRAME_BYTES: usize = 4 * 1024 * 1024;

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub(crate) enum ClientRole {
    Ui,
    Control,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct IpcError {
    pub code: String,
    pub message: String,
}

impl IpcError {
    pub(crate) fn new(code: impl Into<String>, message: impl Into<String>) -> Self {
        Self {
            code: code.into(),
            message: message.into(),
        }
    }
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub(crate) enum IpcMessage {
    /// First and only framed request on the dedicated MCP connection.
    /// External stdin is never routed to the daemon control dispatcher.
    McpHello {
        version: u32,
        token: String,
        project_id: Option<String>,
    },
    McpReady,
    Hello {
        token: String,
        role: ClientRole,
        version: u32,
    },
    HelloOk {
        pid: u32,
        version: u32,
        ui_already_attached: bool,
    },
    Request {
        id: u64,
        method: String,
        #[serde(default)]
        params: Value,
    },
    Response {
        id: u64,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        result: Option<Value>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        error: Option<IpcError>,
    },
    Event {
        event: String,
        #[serde(default)]
        data: Value,
    },
    Callback {
        id: u64,
        method: String,
        #[serde(default)]
        params: Value,
    },
    CallbackReply {
        id: u64,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        result: Option<Value>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        error: Option<IpcError>,
    },
}

pub(crate) async fn read_frame<R: AsyncRead + Unpin>(reader: &mut R) -> Result<Option<IpcMessage>> {
    read_packet(reader).await
}

pub(crate) async fn read_raw_frame<R: AsyncRead + Unpin>(
    reader: &mut R,
) -> Result<Option<Vec<u8>>> {
    let mut len_buf = [0u8; 4];
    match reader.read_exact(&mut len_buf).await {
        Ok(_) => {}
        Err(err) if err.kind() == io::ErrorKind::UnexpectedEof => return Ok(None),
        Err(err) => return Err(err).context("读取 IPC 帧长度失败"),
    }
    let len = u32::from_be_bytes(len_buf) as usize;
    ensure!(
        len > 0 && len <= MAX_IPC_FRAME_BYTES,
        "IPC 帧大小超出限制: {len}"
    );
    let mut payload = vec![0u8; len];
    reader
        .read_exact(&mut payload)
        .await
        .context("读取 IPC 帧内容失败")?;
    Ok(Some(payload))
}

pub(crate) async fn read_packet<T: DeserializeOwned, R: AsyncRead + Unpin>(
    reader: &mut R,
) -> Result<Option<T>> {
    let Some(payload) = read_raw_frame(reader).await? else {
        return Ok(None);
    };
    let msg = serde_json::from_slice::<T>(&payload).map_err(|e| anyhow!("解析 IPC 帧失败: {e}"))?;
    Ok(Some(msg))
}

/// Encode before queueing, so a rejected frame cannot close the writer or
/// strand unrelated requests. One write covers the length and body.
pub(crate) fn encode_frame(message: &impl Serialize) -> Result<Vec<u8>> {
    let mut payload = Vec::with_capacity(128);
    payload.extend_from_slice(&[0; 4]);
    serde_json::to_writer(&mut payload, message).context("序列化 IPC 帧失败")?;
    let len = payload.len() - 4;
    ensure!(
        len <= MAX_IPC_FRAME_BYTES,
        "frame_too_large:IPC 发送帧大小超出限制: {len}"
    );
    payload[..4].copy_from_slice(&(len as u32).to_be_bytes());
    Ok(payload)
}

pub(crate) async fn write_frame<W: AsyncWrite + Unpin>(
    writer: &mut W,
    message: &IpcMessage,
) -> Result<()> {
    let payload = encode_frame(message)?;
    writer
        .write_all(&payload)
        .await
        .context("写入 IPC 帧内容失败")?;
    writer.flush().await.context("刷新 IPC 输出失败")?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[tokio::test]
    async fn roundtrips_all_ipc_message_variants() {
        let messages = vec![
            IpcMessage::McpHello {
                version: IPC_PROTOCOL_VERSION,
                token: "local".into(),
                project_id: None,
            },
            IpcMessage::McpReady,
            IpcMessage::Hello {
                token: "abc".into(),
                role: ClientRole::Ui,
                version: IPC_PROTOCOL_VERSION,
            },
            IpcMessage::HelloOk {
                pid: 42,
                version: IPC_PROTOCOL_VERSION,
                ui_already_attached: true,
            },
            IpcMessage::Request {
                id: 7,
                method: "daemon.ping".into(),
                params: json!({"check": true}),
            },
            IpcMessage::Response {
                id: 7,
                result: Some(json!({"ok": 1})),
                error: None,
            },
            IpcMessage::Event {
                event: "tray.updated".into(),
                data: json!({"count": 2}),
            },
            IpcMessage::Callback {
                id: 99,
                method: "project.review".into(),
                params: json!({"tool": "apply"}),
            },
            IpcMessage::CallbackReply {
                id: 99,
                result: None,
                error: Some(IpcError::new("denied", "rejected")),
            },
        ];

        let (mut writer, mut reader) = tokio::io::duplex(4096);
        for message in &messages {
            write_frame(&mut writer, message).await.unwrap();
        }
        drop(writer);

        for expected in &messages {
            let decoded = read_frame(&mut reader).await.unwrap().unwrap();
            assert_eq!(&decoded, expected);
        }
        assert!(read_frame(&mut reader).await.unwrap().is_none());
    }

    #[tokio::test]
    async fn rejects_oversized_frame_without_allocating_unbounded_memory() {
        let (mut writer, mut reader) = tokio::io::duplex(64);
        tokio::io::AsyncWriteExt::write_all(
            &mut writer,
            &((MAX_IPC_FRAME_BYTES as u32) + 1).to_be_bytes(),
        )
        .await
        .unwrap();
        let err = read_frame(&mut reader).await.unwrap_err();
        assert!(err.to_string().contains("超出限制"));
    }
}
