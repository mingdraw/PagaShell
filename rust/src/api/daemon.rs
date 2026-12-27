//! FRB bridge to the desktop application's in-process Rust services.
use anyhow::{Context, Result};
use std::{sync::Arc, time::Duration};
use tokio::sync::Mutex;

use crate::{
    daemon::{
        ipc_server::{DaemonHub, LocalUiSession},
        protocol::IpcError,
        runtime,
    },
    frb_generated::StreamSink,
};

struct Client {
    generation: u64,
    session: Option<Arc<LocalUiSession>>,
}

static CLIENT: Mutex<Client> = Mutex::const_new(Client {
    generation: 0,
    session: None,
});

impl Client {
    fn reserve(&mut self) -> u64 {
        self.generation = self.generation.wrapping_add(1);
        self.generation
    }
}

async fn active_session() -> Result<Arc<LocalUiSession>> {
    CLIENT
        .lock()
        .await
        .session
        .clone()
        .context("daemon_disconnected:尚未连接本地服务")
}

pub async fn daemon_ensure_started() -> Result<u32> {
    runtime::ensure_started().await
}

pub async fn daemon_connect(events: StreamSink<String>) -> Result<()> {
    // Reserve the generation before dialing. A slow setup must never
    // replace a connection established after disconnect or a newer attempt.
    let seq = CLIENT.lock().await.reserve();
    // FRB returns the stream to Dart and does not await the setup future.
    // Report a failed cold-start probe to the listener that handles reconnects.
    let hub = match runtime::hub().await {
        Ok(hub) => hub,
        Err(error) => {
            let _ = events.add_error(error);
            return Ok(());
        }
    };
    bind_ui(hub, seq, move |json| events.add(json).is_ok()).await
}

async fn bind_ui(
    hub: Arc<DaemonHub>,
    seq: u64,
    mut emit: impl FnMut(String) -> bool + Send + 'static,
) -> Result<()> {
    let (session, mut incoming, hello) = hub.open_local_ui_session().await;
    let hello = serde_json::to_string(&hello)?;
    let previous = {
        let mut client = CLIENT.lock().await;
        if client.generation != seq || !emit(hello) {
            drop(client);
            session.close().await;
            return Ok(());
        }
        client.session.replace(session.clone())
    };
    tokio::spawn(async move {
        loop {
            let msg = tokio::select! {
                biased;
                _ = session.closed() => return,
                msg = incoming.recv() => msg,
            };
            let Some(msg) = msg else { break };
            if serde_json::to_string(&msg).is_ok_and(|json| !emit(json)) {
                break;
            }
        }
        // A failed listener may belong to a window that has since reconnected.
        let old = CLIENT
            .lock()
            .await
            .session
            .take_if(|s| Arc::ptr_eq(s, &session));
        if let Some(old) = old {
            old.close().await;
        }
    });
    if let Some(old) = previous {
        old.close().await;
    }
    Ok(())
}

pub async fn daemon_request(method: String, params_json: String) -> Result<String> {
    let session = active_session().await?;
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
    let session = active_session().await?;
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
    let session = {
        let mut client = CLIENT.lock().await;
        client.reserve();
        client.session.take()
    };
    if let Some(session) = session {
        session.close().await;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn late_setup_and_failed_delivery_cannot_leave_a_dead_ui_attached() {
        let (shutdown, _) = tokio::sync::oneshot::channel();
        let hub = DaemonHub::new(shutdown);
        let late = CLIENT.lock().await.reserve();
        let current = CLIENT.lock().await.reserve();
        bind_ui(hub.clone(), current, |_| true).await.unwrap();
        let first = active_session().await.unwrap();
        bind_ui(hub.clone(), late, |_| panic!("late hello"))
            .await
            .unwrap();
        assert!(Arc::ptr_eq(&first, &active_session().await.unwrap()));

        let next = CLIENT.lock().await.reserve();
        bind_ui(hub.clone(), next, |raw| {
            serde_json::from_str::<serde_json::Value>(&raw).unwrap()["type"] == "hello_ok"
        })
        .await
        .unwrap();
        assert!(first
            .request("daemon.ping", serde_json::Value::Null)
            .await
            .is_err());
        let active = active_session().await.unwrap();
        daemon_request("ui.attach".into(), String::new())
            .await
            .unwrap();
        assert!(hub.state.read().await.ui.is_some());
        hub.send_event_to_ui("ui.focus", serde_json::Value::Null)
            .await;
        tokio::time::timeout(Duration::from_secs(2), async {
            active.closed().await;
            while hub.state.read().await.ui.is_some() {
                tokio::task::yield_now().await;
            }
        })
        .await
        .expect("failed event delivery did not detach the UI");
        assert!(active_session().await.is_err());
        assert!(active
            .request("daemon.ping", serde_json::Value::Null)
            .await
            .is_err());
        let abandoned = CLIENT.lock().await.reserve();
        daemon_disconnect().await.unwrap();
        bind_ui(hub, abandoned, |_| panic!("hello after disconnect"))
            .await
            .unwrap();
        assert!(active_session().await.is_err());
    }
}
