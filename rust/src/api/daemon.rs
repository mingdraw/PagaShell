//! FRB bridge allowing the Flutter UI isolate to communicate with the local Rust daemon.
use std::{
    sync::{
        atomic::{AtomicU64, Ordering},
        Arc, LazyLock,
    },
    time::Duration,
};

use anyhow::{bail, Context, Result};
use serde_json::value::RawValue;
use tokio::sync::Mutex;

use crate::{
    daemon::{
        ipc_client::IpcClient,
        paths::{spawn_detached_self, DaemonPaths},
        protocol::{ClientRole, IpcError, IpcMessage, MAX_IPC_FRAME_BYTES},
    },
    frb_generated::StreamSink,
};

const DAEMON_START_TIMEOUT: Duration = Duration::from_secs(8);

struct ActiveClientEntry {
    seq: u64,
    client: Arc<IpcClient>,
    forward_abort: tokio::task::AbortHandle,
}

type ActiveClientSlot = LazyLock<Mutex<Option<ActiveClientEntry>>>;

static ACTIVE_CLIENT: ActiveClientSlot = LazyLock::new(|| Mutex::new(None));
static CLIENT_SEQ: AtomicU64 = AtomicU64::new(1);

pub async fn daemon_ensure_started() -> Result<u32> {
    if let Ok(pid) = ping_existing().await {
        return Ok(pid);
    }
    spawn_detached_self("--pagashell-daemon", "PagaShell 后台守护进程")?;
    let deadline = tokio::time::Instant::now() + DAEMON_START_TIMEOUT;
    loop {
        if let Ok(pid) = ping_existing().await {
            return Ok(pid);
        }
        if tokio::time::Instant::now() >= deadline {
            bail!("后台守护进程启动超时");
        }
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
}

pub async fn daemon_connect(events: StreamSink<String>) -> Result<()> {
    // Reserve the generation before dialing. A slow handshake must never
    // replace a connection established after disconnect or a newer attempt.
    let seq = CLIENT_SEQ.fetch_add(1, Ordering::AcqRel).wrapping_add(1);
    // FRB returns the stream to Dart and does not await the setup future.
    // Report a failed cold-start probe to the listener that handles reconnects.
    let (client, mut incoming) = match IpcClient::connect_default(ClientRole::Ui).await {
        Ok(connection) => connection,
        Err(error) => {
            let _ = events.add_error(error);
            return Ok(());
        }
    };
    let hello_json = serde_json::to_string(&IpcMessage::HelloOk {
        pid: client.hello_ok.pid,
        version: client.hello_ok.version,
        ui_already_attached: client.hello_ok.ui_already_attached,
    })?;
    let mut guard = ACTIVE_CLIENT.lock().await;
    if CLIENT_SEQ.load(Ordering::Acquire) != seq || events.add(hello_json).is_err() {
        client.close();
        return Ok(());
    }
    if let Some(old) = guard.take() {
        old.client.close();
        old.forward_abort.abort();
    }

    let forward_handle = tokio::spawn(async move {
        while let Some(msg) = incoming.recv().await {
            if let Ok(json) = serde_json::to_string(&msg) {
                if events.add(json).is_err() {
                    break;
                }
            }
        }
        clear_client_if_seq(seq).await;
    });

    *guard = Some(ActiveClientEntry {
        seq,
        client,
        forward_abort: forward_handle.abort_handle(),
    });

    Ok(())
}

async fn clear_client_if_seq(seq: u64) {
    let entry = {
        let mut guard = ACTIVE_CLIENT.lock().await;
        if guard.as_ref().is_some_and(|entry| entry.seq == seq) {
            guard.take()
        } else {
            None
        }
    };
    if let Some(entry) = entry {
        entry.client.close();
    }
}

pub async fn daemon_request(method: String, params_json: String) -> Result<String> {
    let client = ACTIVE_CLIENT
        .lock()
        .await
        .as_ref()
        .map(|entry| entry.client.clone())
        .context("daemon_disconnected:尚未连接后台守护进程")?;
    if params_json.len() > MAX_IPC_FRAME_BYTES || method.len() > MAX_IPC_FRAME_BYTES {
        bail!("frame_too_large:IPC 请求超出大小限制");
    }
    let raw = if params_json.trim().is_empty() {
        "{}"
    } else {
        &params_json
    };
    let params: &RawValue = serde_json::from_str(raw).context("无效的 IPC 请求参数")?;
    let timeout = match method.as_str() {
        "projects.connect"
        | "projects.call"
        | "forward.start"
        | "x11.start"
        | "proxy.start"
        | "proxy.stop"
        | "proxy.sync_config"
        | "proxy.set_routing_mode"
        | "proxy.set_gateway_enabled"
        | "proxy.add_gateway"
        | "proxy.reconnect_gateway"
        | "proxy.set_system_proxy"
        | "proxy.set_chain_system_proxy"
        | "proxy.set_tun_enabled"
        | "proxy.tun_install" => Duration::from_secs(180),
        _ => Duration::from_secs(30),
    };
    let result = client
        .request_with_timeout(&method, params, timeout)
        .await?;
    serde_json::to_string(&result).context("序列化 IPC 响应失败")
}

pub async fn daemon_reply_callback(
    id: u64,
    result_json: Option<String>,
    error_code: Option<String>,
    error_message: Option<String>,
) -> Result<()> {
    let client = ACTIVE_CLIENT
        .lock()
        .await
        .as_ref()
        .map(|entry| entry.client.clone())
        .context("daemon_disconnected:尚未连接后台守护进程")?;
    let result = match result_json {
        Some(raw) if !raw.trim().is_empty() => {
            Some(serde_json::from_str(&raw).context("无效的回调响应 JSON")?)
        }
        _ => None,
    };
    let error = error_code
        .map(|code| IpcError::new(code, error_message.unwrap_or_else(|| "操作失败".to_owned())));
    client.reply_callback(id, result, error).await
}

pub async fn daemon_disconnect() -> Result<()> {
    let mut guard = ACTIVE_CLIENT.lock().await;
    CLIENT_SEQ.fetch_add(1, Ordering::AcqRel);
    if let Some(entry) = guard.take() {
        entry.client.close();
        entry.forward_abort.abort();
    }
    Ok(())
}

async fn ping_existing() -> Result<u32> {
    let paths = DaemonPaths::resolve()?;
    let token = paths.read_auth_token()?;
    let (client, _rx) =
        IpcClient::connect_with(&paths.endpoint, &token, ClientRole::Control).await?;
    Ok(client.hello_ok.pid)
}
