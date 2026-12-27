//! Local endpoint for a second launch and the dedicated MCP command.
use std::time::Duration;

use anyhow::{bail, Context, Result};
use tokio::io::{AsyncRead, AsyncWrite};

use super::{
    paths::DaemonPaths,
    protocol::{read_frame, write_frame, ClientRole, IpcMessage, IPC_PROTOCOL_VERSION},
};

const CONNECT_TIMEOUT: Duration = Duration::from_secs(5);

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

/// A second launch may only focus the owner. Never route UI requests or
/// credentials into another process, including a previously installed build.
pub(super) async fn activate_existing(paths: &DaemonPaths) -> Result<u32> {
    let token = paths.read_auth_token()?;
    activate(open_stream(&paths.endpoint).await?, token).await
}

async fn activate(mut stream: impl AsyncRead + AsyncWrite + Unpin, token: String) -> Result<u32> {
    write_frame(
        &mut stream,
        &IpcMessage::Hello {
            token,
            role: ClientRole::Ui,
            version: IPC_PROTOCOL_VERSION,
        },
    )
    .await?;
    match tokio::time::timeout(CONNECT_TIMEOUT, read_frame(&mut stream))
        .await
        .context("等待本地服务握手超时")?
        .context("读取本地服务握手失败")?
    {
        Some(IpcMessage::HelloOk {
            pid,
            ui_already_attached: true,
            ..
        }) => Ok(pid),
        Some(IpcMessage::HelloOk { .. }) => bail!("请先从托盘退出旧版 PagaShell"),
        _ => bail!("本地服务拒绝了连接或令牌无效"),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::io::duplex;

    #[tokio::test]
    async fn activation_sends_only_a_hello_and_closes_without_waiting_for_eof() {
        for attached in [true, false] {
            let (client, mut owner) = duplex(4096);
            let reply = IpcMessage::HelloOk {
                pid: 123,
                version: IPC_PROTOCOL_VERSION,
                ui_already_attached: attached,
            };
            write_frame(&mut owner, &reply).await.unwrap();
            let result = activate(client, "local".into()).await;
            if attached {
                assert_eq!(result.unwrap(), 123);
            } else {
                assert!(result.unwrap_err().to_string().contains("旧版"));
            }
            assert_eq!(
                read_frame(&mut owner).await.unwrap(),
                Some(IpcMessage::Hello {
                    token: "local".into(),
                    role: ClientRole::Ui,
                    version: IPC_PROTOCOL_VERSION,
                })
            );
            assert!(read_frame(&mut owner).await.unwrap().is_none());
        }
    }

    #[tokio::test(start_paused = true)]
    async fn activation_rejects_wrong_replies_and_silent_owners() {
        let (client, mut owner) = duplex(4096);
        write_frame(&mut owner, &IpcMessage::McpReady)
            .await
            .unwrap();
        assert!(activate(client, "local".into())
            .await
            .unwrap_err()
            .to_string()
            .contains("令牌无效"));
        let (client, _silent) = duplex(4096);
        assert_eq!(
            activate(client, "local".into())
                .await
                .unwrap_err()
                .to_string(),
            "等待本地服务握手超时"
        );
    }
}
