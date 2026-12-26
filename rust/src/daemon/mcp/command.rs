//! Native --mcp-stdio entry point. The subprocess can only reach the MCP
//! dispatcher, never the authenticated UI/control request loop.
use std::time::Duration;

use anyhow::{ensure, Context, Result};
use tokio::io::{AsyncRead, AsyncWrite, AsyncWriteExt};

use super::valid_project_id;
use crate::daemon::{
    ipc_client::IpcClient,
    paths::DaemonPaths,
    protocol::{read_frame, write_frame, IpcMessage, IPC_PROTOCOL_VERSION},
};

async fn run() -> Result<()> {
    let mut args = std::env::args_os().skip(1);
    ensure!(
        args.next().as_deref() == Some("--mcp-stdio".as_ref()),
        "Expected --mcp-stdio."
    );
    let project_id = args
        .next()
        .map(|s| {
            s.into_string()
                .map_err(|_| anyhow::anyhow!("Invalid project ID."))
        })
        .transpose()?;
    ensure!(
        args.next().is_none(),
        "Usage: pagashell --mcp-stdio [project-id]"
    );
    ensure!(
        project_id.as_deref().is_none_or(valid_project_id),
        "Invalid PagaShell MCP project ID."
    );
    let paths = DaemonPaths::resolve()?;
    let mut stream = tokio::time::timeout(Duration::from_secs(5), async {
        let token = paths
            .read_auth_token()
            .context("Open and unlock PagaShell first.")?;
        let mut stream = IpcClient::open_stream(&paths.endpoint)
            .await
            .context("Open and unlock PagaShell first.")?;
        write_frame(
            &mut stream,
            &IpcMessage::McpHello {
                version: IPC_PROTOCOL_VERSION,
                token,
                project_id,
            },
        )
        .await?;
        let ready = read_frame(&mut stream).await;
        ensure!(
            matches!(ready, Ok(Some(IpcMessage::McpReady))),
            "MCP unavailable. Open and unlock PagaShell, then check the project and app version."
        );
        Ok::<_, anyhow::Error>(stream)
    })
    .await
    .context("PagaShell MCP handshake timed out.")??;
    relay(&mut stream, tokio::io::stdin(), tokio::io::stdout()).await
}

async fn relay(
    stream: &mut (impl AsyncRead + AsyncWrite + Unpin),
    input: impl AsyncRead + Unpin,
    mut output: impl AsyncWrite + Unpin,
) -> Result<()> {
    let (reader, mut writer) = tokio::io::split(stream);
    let mut reader = tokio::io::BufReader::with_capacity(64 * 1024, reader);
    let mut input = tokio::io::BufReader::with_capacity(64 * 1024, input);
    let download = async {
        tokio::io::copy_buf(&mut reader, &mut output).await?;
        output.flush().await
    };
    tokio::pin!(download);
    tokio::select! {
        result = &mut download => result?,
        result = tokio::io::copy_buf(&mut input, &mut writer) => {
            result?;
            writer.shutdown().await?;
            // Unix sockets can half-close. Named pipes cannot, so never wait
            // indefinitely for the server after the client closes stdin.
            if let Ok(done) = tokio::time::timeout(Duration::from_millis(500), download).await {
                done?;
            }
        }
    }
    Ok(())
}

#[no_mangle]
pub extern "system" fn pagashell_mcp_stdio_main() -> isize {
    let result = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(anyhow::Error::from)
        .and_then(|runtime| {
            let result = runtime.block_on(run());
            // A blocking OS stdin read can still be pending on revocation.
            // This runtime belongs solely to the exiting command process.
            runtime.shutdown_background();
            result
        });
    if let Err(error) = result {
        eprintln!("PagaShell MCP: {error}");
        return 1;
    }
    0
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rejects_malformed_or_empty_project_ids_instead_of_using_operations() {
        assert!(valid_project_id("abc-12345678qwertyuiop"));
        for invalid in [
            "",
            "ops",
            "--mcp-stdio",
            "../../.config",
            "123456789012345678901!",
        ] {
            assert!(!valid_project_id(invalid));
        }
    }

    #[tokio::test]
    async fn relay_flushes_live_responses_and_exits_on_revocation_with_open_stdin() {
        use tokio::io::{duplex, AsyncReadExt};
        let (mut child, mut daemon) = duplex(256);
        let (mut sender, stdin) = duplex(256);
        let (stdout, mut receiver) = duplex(256);
        let task = tokio::spawn(async move { relay(&mut child, stdin, stdout).await });
        sender.write_all(b"ping\n").await.unwrap();
        let mut buf = [0; 5];
        daemon.read_exact(&mut buf).await.unwrap();
        assert_eq!(&buf, b"ping\n");
        daemon.write_all(b"pong\n").await.unwrap();
        receiver.read_exact(&mut buf).await.unwrap();
        assert_eq!(&buf, b"pong\n");
        drop(daemon);
        tokio::time::timeout(Duration::from_secs(2), task)
            .await
            .unwrap()
            .unwrap()
            .unwrap();
        drop(sender);
    }
}
