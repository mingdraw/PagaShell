//! FRB bridge to the desktop application's in-process Rust services.
use std::{
    sync::{
        atomic::{AtomicU64, Ordering},
        Arc, LazyLock,
    },
    time::Duration,
};

use anyhow::{Context, Result};
use tokio::sync::Mutex;

use crate::{
    daemon::{
        ipc_server::LocalUiSession,
        protocol::{IpcError, IpcMessage},
        runtime,
    },
    frb_generated::StreamSink,
};

struct ActiveClientEntry {
    seq: u64,
    session: Arc<LocalUiSession>,
    forward_abort: tokio::task::AbortHandle,
}

type ActiveClientSlot = LazyLock<Mutex<Option<ActiveClientEntry>>>;

static ACTIVE_CLIENT: ActiveClientSlot = LazyLock::new(|| Mutex::new(None));
static CLIENT_SEQ: AtomicU64 = AtomicU64::new(1);

pub async fn daemon_ensure_started() -> Result<u32> {
    runtime::ensure_started().await
}

pub async fn daemon_connect(events: StreamSink<String>) -> Result<()> {
    // Reserve the generation before dialing. A slow setup must never
    // replace a connection established after disconnect or a newer attempt.
    let seq = CLIENT_SEQ.fetch_add(1, Ordering::AcqRel).wrapping_add(1);
    // FRB returns the stream to Dart and does not await the setup future.
    // Report a failed cold-start probe to the listener that handles reconnects.
    let hub = match runtime::hub().await {
        Ok(hub) => hub,
        Err(error) => {
            let _ = events.add_error(error);
            return Ok(());
        }
    };
    let (session, mut incoming, hello_ok) = hub.open_local_ui_session().await;
    let hello_json = serde_json::to_string(&IpcMessage::HelloOk {
        pid: hello_ok.pid,
        version: hello_ok.version,
        ui_already_attached: hello_ok.ui_already_attached,
    })?;
    let previous = {
        let mut guard = ACTIVE_CLIENT.lock().await;
        if CLIENT_SEQ.load(Ordering::Acquire) != seq || events.add(hello_json).is_err() {
            drop(guard);
            session.close().await;
            return Ok(());
        }
        let previous = guard.take();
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
            session,
            forward_abort: forward_handle.abort_handle(),
        });
        previous
    };
    if let Some(old) = previous {
        old.forward_abort.abort();
        old.session.close().await;
    }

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
        entry.session.close().await;
    }
}

pub async fn daemon_request(method: String, params_json: String) -> Result<String> {
    let session = ACTIVE_CLIENT
        .lock()
        .await
        .as_ref()
        .map(|entry| entry.session.clone())
        .context("daemon_disconnected:尚未连接本地服务")?;
    let raw = if params_json.trim().is_empty() {
        "{}"
    } else {
        &params_json
    };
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
    let result = session.request_json(&method, raw, timeout).await?;
    if method == "daemon.shutdown" {
        runtime::finish_shutdown().await;
    }
    Ok(result)
}

pub async fn daemon_reply_callback(
    id: u64,
    result_json: Option<String>,
    error_code: Option<String>,
    error_message: Option<String>,
) -> Result<()> {
    let session = ACTIVE_CLIENT
        .lock()
        .await
        .as_ref()
        .map(|entry| entry.session.clone())
        .context("daemon_disconnected:尚未连接本地服务")?;
    let result = match result_json {
        Some(raw) if !raw.trim().is_empty() => {
            Some(serde_json::from_str(&raw).context("无效的回调响应 JSON")?)
        }
        _ => None,
    };
    let error = error_code
        .map(|code| IpcError::new(code, error_message.unwrap_or_else(|| "操作失败".to_owned())));
    session.reply_callback(id, result, error).await
}

pub async fn daemon_disconnect() -> Result<()> {
    let entry = {
        let mut guard = ACTIVE_CLIENT.lock().await;
        CLIENT_SEQ.fetch_add(1, Ordering::AcqRel);
        guard.take()
    };
    if let Some(entry) = entry {
        entry.forward_abort.abort();
        entry.session.close().await;
    }
    Ok(())
}
