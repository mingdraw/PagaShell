//! Service requests and callbacks within the app, plus the local MCP endpoint.
use std::{
    collections::HashMap,
    sync::{
        atomic::{AtomicBool, AtomicU64, Ordering},
        Arc, Weak,
    },
    time::Duration,
};

use anyhow::{anyhow, bail, Context, Result};
use serde::Deserialize;
use serde_json::{json, Value};
use subtle::ConstantTimeEq;
use tokio::{
    io::{AsyncRead, AsyncWrite},
    sync::{mpsc, oneshot, Mutex, Notify, RwLock},
};
use tokio_util::sync::CancellationToken;

use super::{
    ai_catalog::{lookup, OpsTool, ToolGroup},
    forward::{PortForwardManager, SyncedGlobalPortForwardConfig},
    mcp_ops::OpsMcpManager,
    paths::DaemonPaths,
    projects::ProjectsManager,
    protocol::{
        read_frame, write_frame, ClientRole, IpcError, IpcMessage, IPC_PROTOCOL_VERSION,
        MAX_IPC_FRAME_BYTES,
    },
    proxy::DynamicProxyManager,
    ssh_connect::{
        build_connect_chain_from_state, ConnectChainRequest, ConnectError, HostKeyConfirmFn,
        HostKeyPolicy,
    },
    state::{
        ActiveUiConnection, DaemonSnapshot, DaemonState, SyncedCodeProject, SyncedKnownHost,
        SyncedUiSession, TrayPreferences, UiCallbacks, UiReply,
    },
    tray_menu,
    x11::X11Manager,
};

const HELLO_TIMEOUT: Duration = Duration::from_secs(5);
const UI_WAKE_TIMEOUT: Duration = Duration::from_secs(15);

// Only the attached UI owns the reply senders. Replacing or detaching it
// wakes every waiter, while cancelling an individual call removes just its ID.
struct PendingUiCallback {
    id: u64,
    callbacks: Weak<UiCallbacks>,
}

impl Drop for PendingUiCallback {
    fn drop(&mut self) {
        if let Some(callbacks) = self.callbacks.upgrade() {
            callbacks
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .remove(&self.id);
        }
    }
}

fn deserialize_optional_session_id<'de, D>(
    deserializer: D,
) -> std::result::Result<Option<Option<String>>, D::Error>
where
    D: serde::Deserializer<'de>,
{
    Option::<String>::deserialize(deserializer).map(Some)
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct UiDeltaParams {
    #[serde(default, deserialize_with = "deserialize_optional_session_id")]
    active_session_id: Option<Option<String>>,
    #[serde(default)]
    preferences: Option<TrayPreferences>,
}

/// Only an in-process session can submit requests. Its event channel also
/// identifies it across reattaches, replacements and delayed replies.
pub(crate) struct LocalUiSession {
    hub: Arc<DaemonHub>,
    tx: mpsc::Sender<IpcMessage>,
    conn_cancel: CancellationToken,
    ui_lifecycle_lock: Mutex<()>,
}

impl LocalUiSession {
    fn owns(&self, ui: &ActiveUiConnection) -> bool {
        self.tx.same_channel(&ui.tx)
    }

    pub(crate) async fn closed(&self) {
        self.conn_cancel.cancelled().await;
    }

    #[cfg(test)]
    pub(crate) async fn request(&self, method: &str, params: Value) -> Result<Value> {
        let raw = self
            .request_json(method, &params.to_string(), Duration::from_secs(30))
            .await?;
        Ok(serde_json::from_str(&raw)?)
    }

    pub(crate) async fn request_json(
        &self,
        method: &str,
        raw_params: &str,
        timeout: Duration,
    ) -> Result<String> {
        if self.conn_cancel.is_cancelled() {
            bail!("daemon_disconnected:本地服务连接已关闭");
        }
        if raw_params.len() > MAX_IPC_FRAME_BYTES || method.len() > MAX_IPC_FRAME_BYTES {
            bail!("frame_too_large:IPC 请求超出大小限制");
        }
        let is_ui_lifecycle = matches!(method, "ui.attach" | "ui.set_visible");
        let value = tokio::time::timeout(timeout, async {
            let _ui_lifecycle = if is_ui_lifecycle {
                Some(self.ui_lifecycle_lock.lock().await)
            } else {
                None
            };
            tokio::select! {
                biased;
                _ = self.closed() => bail!("daemon_disconnected:本地服务连接已断开"),
                res = self.hub.handle_request(self, method, raw_params) =>
                    res.map_err(|err| anyhow!("{}:{}", err.code, err.message)),
            }
        })
        .await
        .map_err(|_| anyhow!("daemon_timeout:请求本地服务超时"))??;
        serde_json::to_string(&value).context("序列化 IPC 响应失败")
    }

    pub(crate) async fn reply_callback(
        &self,
        id: u64,
        result: Option<Value>,
        error: Option<IpcError>,
    ) -> Result<()> {
        if self.conn_cancel.is_cancelled() {
            bail!("daemon_disconnected:本地服务连接已关闭");
        }
        let waiter = self
            .hub
            .state
            .read()
            .await
            .ui
            .as_ref()
            .filter(|ui| self.owns(ui))
            .and_then(|ui| {
                ui.callbacks
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .remove(&id)
            });
        if let Some(waiter) = waiter {
            let payload = match error {
                Some(err) => Err(err),
                None => Ok(result.unwrap_or(Value::Null)),
            };
            let _ = waiter.tx.send(payload);
        }
        Ok(())
    }

    pub(crate) async fn close(&self) {
        self.conn_cancel.cancel();
        let _ui_lifecycle = self.ui_lifecycle_lock.lock().await;
        self.hub.detach_ui(self).await;
    }
}

#[derive(Clone, Copy)]
pub(super) enum SshTarget<'a> {
    Ports(&'a str, Option<u64>),
    X11(&'a str),
    Project(&'a SyncedCodeProject),
}

pub(crate) struct DaemonHub {
    pub state: RwLock<DaemonState>,
    pub ops_mcp: Arc<OpsMcpManager>,
    // An unlocked UI supplies the first settings snapshot. Starting a
    // command alone must never initialize or unlock a workspace.
    workspace_ready: AtomicBool,
    shutting_down: AtomicBool,
    pub projects: Arc<ProjectsManager>,
    pub forward: Arc<PortForwardManager>,
    pub x11: Arc<X11Manager>,
    pub proxy: Arc<DynamicProxyManager>,
    next_callback_id: AtomicU64,
    ui_attached_notify: Notify,
    shutdown_tx: Mutex<Option<oneshot::Sender<()>>>,
}

impl DaemonHub {
    pub(crate) fn new(shutdown_tx: oneshot::Sender<()>) -> Arc<Self> {
        Arc::new_cyclic(|weak| {
            let ops_mcp = OpsMcpManager::new(weak.clone());
            let projects = ProjectsManager::new(weak.clone());
            let forward = PortForwardManager::new(weak.clone());
            let x11 = X11Manager::new(weak.clone());
            let proxy = DynamicProxyManager::new(weak.clone());
            Self {
                state: RwLock::new(DaemonState::default()),
                ops_mcp,
                workspace_ready: AtomicBool::new(false),
                shutting_down: AtomicBool::new(false),
                projects,
                forward,
                x11,
                proxy,
                next_callback_id: AtomicU64::new(1),
                ui_attached_notify: Notify::new(),
                shutdown_tx: Mutex::new(Some(shutdown_tx)),
            }
        })
    }

    pub(crate) async fn open_local_ui_session(
        self: &Arc<Self>,
    ) -> (Arc<LocalUiSession>, mpsc::Receiver<IpcMessage>, IpcMessage) {
        let ui_already_attached = self.state.read().await.ui.is_some();
        if ui_already_attached {
            self.send_event_to_ui("ui.focus", json!({})).await;
        }
        let (tx, rx) = mpsc::channel(128);
        let session = Arc::new(LocalUiSession {
            hub: self.clone(),
            tx,
            conn_cancel: CancellationToken::new(),
            ui_lifecycle_lock: Mutex::new(()),
        });
        (session, rx, hello_ok(ui_already_attached))
    }

    pub(crate) async fn refresh_tray(&self) {
        // Serialize updates only for the same tray. No global lock is held
        // while waiting for capacity on a slow or superseded UI.
        let (tx, tray) = {
            let state = self.state.read().await;
            let Some(ActiveUiConnection {
                tx,
                tray: Some(tray),
                ..
            }) = state.ui.as_ref()
            else {
                return;
            };
            (tx.clone(), tray.clone())
        };
        let mut last = tray.lock().await;
        let menu = {
            let guard = self.state.read().await;
            tray_menu::build_tray_menu(&guard)
        };
        if last.as_ref() == Some(&menu) {
            return;
        }
        if tx
            .send(IpcMessage::Event {
                event: "tray.state".into(),
                data: json!(&menu),
            })
            .await
            .is_ok()
        {
            *last = Some(menu);
        }
    }

    pub(crate) async fn send_event_to_ui(&self, event: &str, data: Value) {
        let sender = self.state.read().await.ui.as_ref().map(|ui| ui.tx.clone());
        if let Some(tx) = sender {
            let _ = tx
                .send(IpcMessage::Event {
                    event: event.to_owned(),
                    data,
                })
                .await;
        }
    }

    pub(crate) fn is_shutting_down(&self) -> bool {
        self.shutting_down.load(Ordering::Acquire)
    }

    async fn shutdown_services(&self) -> Result<Value, IpcError> {
        // Only one caller owns the shutdown reply and the endpoint cleanup.
        if self.shutting_down.swap(true, Ordering::AcqRel) {
            return Err(IpcError::new("daemon_stopped", "本地服务正在退出"));
        }
        self.workspace_ready.store(false, Ordering::Release);
        // Release pending approvals before waiting for services to finish.
        self.state.write().await.ui.take();
        self.ui_attached_notify.notify_waiters();
        tokio::join!(
            self.proxy.shutdown(),
            self.x11.shutdown(),
            self.forward.shutdown(),
            self.projects.shutdown(),
            self.ops_mcp.shutdown()
        );
        self.clear_secrets().await;
        if let Some(tx) = self.shutdown_tx.lock().await.take() {
            let _ = tx.send(());
        }
        Ok(json!({ "shuttingDown": true }))
    }

    pub(crate) async fn clear_secrets(&self) {
        self.state.write().await.secrets.clear();
    }

    pub(super) async fn record_known_hosts(&self, records: Vec<SyncedKnownHost>) {
        if records.is_empty() {
            return;
        }
        let mut state = self.state.write().await;
        for record in records {
            state.record_known_host(record);
        }
    }

    /// Retry missing credentials once without holding a state lock across the UI round trip.
    pub(super) async fn synced_ssh_chain(
        &self,
        target: SshTarget<'_>,
        cancel: &CancellationToken,
    ) -> Result<(ConnectChainRequest, String), ConnectError> {
        let host_id = match target {
            SshTarget::Ports(id, _) | SshTarget::X11(id) => id,
            SshTarget::Project(project) => &project.host_id,
        };
        let build = |state: &DaemonState| {
            build_connect_chain_from_state(state, host_id, matches!(target, SshTarget::Project(_)))
        };
        let initial = build(&*self.state.read().await);
        if !matches!(
            &initial,
            Err(ConnectError::Other {
                code: "ssh_credentials_unavailable" | "ssh_gateway_unavailable",
                ..
            })
        ) || self.state.read().await.ui.is_none()
        {
            return initial;
        }

        let resolve = self.call_ui_callback(
            "ui.resolve_host_secrets",
            json!({ "hostId": host_id }),
            false,
            Duration::from_secs(10),
        );
        // Ports interrupt the callback. X11 checks cancellation before sending it.
        match target {
            SshTarget::Ports(..) => {
                if cancel.run_until_cancelled(resolve).await.is_none() {
                    return Err(ConnectError::other("cancelled", "已取消端口转发启动"));
                }
            }
            SshTarget::X11(_) if cancel.is_cancelled() => return initial,
            _ => {
                let _ = resolve.await;
            }
        }
        build(&*self.state.read().await)
    }

    pub(super) fn ssh_policy(
        self: &Arc<Self>,
        allow_prompt: bool,
        target: SshTarget<'_>,
    ) -> (HostKeyPolicy, Duration) {
        if !allow_prompt {
            return (HostKeyPolicy::StrictTrustedOnly, Duration::from_secs(35));
        }
        const TIMEOUT: Duration = Duration::from_secs(120);
        // Only port forwarding sends commandId (including null). Projects use hostId for the hop.
        let (method, base, endpoint) = match target {
            SshTarget::Ports(host, id) => (
                "ui.forward_host_key_review",
                json!({"hostId": host, "commandId": id}),
                "endpointHostId",
            ),
            SshTarget::X11(host) => (
                "ui.x11_host_key_review",
                json!({"hostId": host}),
                "endpointHostId",
            ),
            SshTarget::Project(project) => (
                "ssh.host_key_review",
                json!({"projectId": project.id}),
                "hostId",
            ),
        };
        let hub = self.clone();
        let confirm: HostKeyConfirmFn = Arc::new(move |prompt| {
            let hub = hub.clone();
            let mut params = base.clone();
            params[endpoint] = prompt.host_id.into();
            params["hostname"] = prompt.hostname.into();
            params["port"] = prompt.port.into();
            params["keyType"] = prompt.key_type.into();
            params["fingerprint"] = prompt.fingerprint.into();
            Box::pin(async move {
                let reply = hub.call_ui_callback(method, params, false, TIMEOUT).await;
                Ok(reply.is_ok_and(|v| v.get("approved") == Some(&Value::Bool(true))))
            })
        });
        (HostKeyPolicy::Interactive(confirm), TIMEOUT)
    }

    pub(crate) async fn call_ui_callback(
        &self,
        method: &str,
        params: Value,
        wake_ui: bool,
        timeout: Duration,
    ) -> Result<Value, IpcError> {
        self.call_ui_callback_with_id(
            self.reserve_ui_callback_id(),
            method,
            params,
            wake_ui,
            timeout,
            None,
        )
        .await
    }

    pub(super) fn reserve_ui_callback_id(&self) -> u64 {
        self.next_callback_id.fetch_add(1, Ordering::Relaxed)
    }

    pub(super) async fn call_ui_callback_with_id(
        &self,
        id: u64,
        method: &str,
        params: Value,
        wake_ui: bool,
        timeout: Duration,
        desktop_open: Option<Weak<super::mcp::McpSessionHandle>>,
    ) -> Result<Value, IpcError> {
        let (reply_tx, mut reply_rx) = oneshot::channel();
        let reply = UiReply {
            tx: reply_tx,
            desktop_open,
            notified: false,
        };
        let (tx, _pending) = self.register_ui_callback(wake_ui, id, reply).await?;
        let unavailable = || IpcError::new("ui_unavailable", "UI 连接已断开");
        tokio::time::timeout(timeout, async {
            // A full outbound queue must not keep a detached UI alive.
            tokio::select! {
                biased;
                reply = &mut reply_rx => return reply.unwrap_or_else(|_| Err(unavailable())),
                permit = tx.reserve() => permit.map_err(|_| unavailable())?.send(IpcMessage::Callback {
                    id,
                    method: method.to_owned(),
                    params,
                }),
            }
            reply_rx.await.unwrap_or_else(|_| Err(unavailable()))
        })
        .await
        .map_err(|_| IpcError::new("callback_timeout", "等待 UI 确认超时"))?
    }

    async fn register_ui_callback(
        &self,
        wake_ui: bool,
        id: u64,
        reply: UiReply,
    ) -> Result<(mpsc::Sender<IpcMessage>, PendingUiCallback), IpcError> {
        let deadline = tokio::time::Instant::now() + UI_WAKE_TIMEOUT;
        loop {
            let attached = self.ui_attached_notify.notified();
            if let Some(ui) = self.state.read().await.ui.as_ref() {
                ui.callbacks
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .insert(id, reply);
                let pending = PendingUiCallback {
                    id,
                    callbacks: Arc::downgrade(&ui.callbacks),
                };
                return Ok((ui.tx.clone(), pending));
            }
            if !wake_ui || self.is_shutting_down() {
                return Err(IpcError::new("ui_unavailable", "UI 未连接"));
            }
            if tokio::time::timeout_at(deadline, attached).await.is_err() {
                return Err(IpcError::new("ui_unavailable", "等待 UI 启动超时"));
            }
        }
    }

    pub(crate) async fn handle_tray_menu_selected(&self, action_id: &str) {
        match action_id {
            tray_menu::ACTION_SHOW_WINDOW
            | tray_menu::ACTION_HIDE_WINDOW
            | tray_menu::ACTION_QUIT
            | tray_menu::ACTION_QUICK_CONNECT
            | tray_menu::ACTION_SETTINGS
            | tray_menu::ACTION_GLOBAL_FORWARD_OPEN_CENTER
            | tray_menu::ACTION_OPEN_X11_CENTER
            | tray_menu::ACTION_GLOBAL_PROXY_OPEN_CENTER => {
                self.send_ui_action(action_id).await;
            }
            id if id.starts_with(tray_menu::SESSION_FOCUS_PREFIX) => {
                self.send_ui_action(id).await;
            }
            tray_menu::ACTION_STOP_ALL_FORWARDS => {
                self.forward.stop_all(None).await;
            }
            id if id.starts_with(tray_menu::GLOBAL_FORWARD_SERVICE_PREFIX) => {
                let host_id = &id[tray_menu::GLOBAL_FORWARD_SERVICE_PREFIX.len()..];
                if !self.forward.handle_tray_toggle(host_id).await {
                    self.send_ui_action(id).await;
                }
            }
            tray_menu::ACTION_STOP_ALL_X11 => {
                self.x11.stop_all().await;
                self.send_event_to_ui("ui.command", json!({ "action": action_id }))
                    .await;
            }
            id if id.starts_with(tray_menu::X11_STOP_PREFIX) => {
                let target = &id[tray_menu::X11_STOP_PREFIX.len()..];
                if !self.x11.handle_tray_stop(target).await {
                    self.send_event_to_ui("ui.command", json!({ "action": id }))
                        .await;
                }
            }
            id if id.starts_with(tray_menu::X11_START_PREFIX) => {
                let host_id = &id[tray_menu::X11_START_PREFIX.len()..];
                if !self.x11.handle_tray_start(host_id).await {
                    self.send_ui_action(id).await;
                }
            }
            tray_menu::ACTION_GLOBAL_PROXY_TOGGLE => {
                if !self.proxy.handle_tray_toggle().await {
                    self.send_ui_action(tray_menu::ACTION_GLOBAL_PROXY_OPEN_CENTER)
                        .await;
                }
            }
            tray_menu::ACTION_GLOBAL_PROXY_TOGGLE_SYSTEM_PROXY => {
                if !self.proxy.handle_tray_toggle_system_proxy().await {
                    self.send_ui_action(tray_menu::ACTION_GLOBAL_PROXY_OPEN_CENTER)
                        .await;
                }
            }
            tray_menu::ACTION_GLOBAL_PROXY_TOGGLE_TUN => {
                if !self.proxy.handle_tray_toggle_tun().await {
                    self.send_ui_action(tray_menu::ACTION_GLOBAL_PROXY_OPEN_CENTER)
                        .await;
                }
            }
            id if id.starts_with(tray_menu::GLOBAL_PROXY_GATEWAY_PREFIX) => {
                let gw_id = &id[tray_menu::GLOBAL_PROXY_GATEWAY_PREFIX.len()..];
                if !self.proxy.handle_tray_toggle_gateway(gw_id).await {
                    self.send_ui_action(tray_menu::ACTION_GLOBAL_PROXY_OPEN_CENTER)
                        .await;
                }
            }
            tray_menu::ACTION_STOP_ALL_PROXIES => {
                let _ = self.proxy.stop().await;
                self.send_event_to_ui("ui.command", json!({ "action": action_id }))
                    .await;
            }
            tray_menu::ACTION_TOGGLE_MINIMIZE_TO_TRAY => {
                let next = {
                    let mut guard = self.state.write().await;
                    guard.settings.minimize_to_tray_on_close =
                        !guard.settings.minimize_to_tray_on_close;
                    guard.settings.minimize_to_tray_on_close
                };
                self.refresh_tray().await;
                self.send_event_to_ui(
                    "settings.minimize_to_tray_changed",
                    json!({ "minimizeToTrayOnClose": next }),
                )
                .await;
            }
            other => {
                self.send_event_to_ui("tray.action", json!({ "id": other }))
                    .await;
            }
        }
    }

    async fn send_ui_action(&self, action: &str) {
        let data = json!({ "action": action });
        let mut guard = self.state.write().await;
        let Some(tx) = guard.ui.as_ref().map(|ui| ui.tx.clone()) else {
            // Publish the command before attach_ui can drain the queue.
            let queue = &mut guard.pending_ui_commands;
            if queue.len() >= 16 {
                queue.pop_front();
            }
            queue.push_back(data);
            return;
        };
        drop(guard);
        let _ = tx
            .send(IpcMessage::Event {
                event: "ui.command".into(),
                data,
            })
            .await;
    }

    async fn attach_ui(
        &self,
        session: &LocalUiSession,
        tray_updates: bool,
    ) -> Result<Value, IpcError> {
        {
            let mut state = self.state.write().await;
            if session.conn_cancel.is_cancelled() || self.is_shutting_down() {
                return Err(IpcError::new("ui_unavailable", "UI 连接已关闭"));
            }
            if let Some(ui) = state.ui.as_mut().filter(|ui| session.owns(ui)) {
                ui.visible = true;
            } else {
                if state.ui.is_some() {
                    state.ui_sessions.clear();
                }
                state.ui = Some(ActiveUiConnection {
                    tx: session.tx.clone(),
                    callbacks: Arc::default(),
                    tray: tray_updates.then(Arc::default),
                    visible: true,
                });
            }
        }
        self.ui_attached_notify.notify_waiters();
        self.refresh_tray().await;

        let queued = std::mem::take(&mut self.state.write().await.pending_ui_commands);
        for cmd in &queued {
            let _ = session
                .tx
                .send(IpcMessage::Event {
                    event: "ui.command".to_owned(),
                    data: cmd.clone(),
                })
                .await;
        }
        Ok(json!({ "attached": true, "queuedCommands": queued, "uiDelta": true }))
    }

    async fn detach_ui(&self, session: &LocalUiSession) {
        {
            let mut state = self.state.write().await;
            if state.ui.as_ref().is_none_or(|ui| !session.owns(ui)) {
                return;
            }
            state.ui = None;
            state.ui_sessions.clear();
        }
        self.proxy.on_snapshot_updated(self, true).await;
        self.x11.refresh_tray_summary().await;
        self.refresh_tray().await;
    }

    // Startup sends the initial snapshot and secrets before ui.attach. Once
    // attached, only that connection may replace the synchronized state.
    async fn sync_state(
        &self,
        session: &LocalUiSession,
    ) -> Result<tokio::sync::RwLockWriteGuard<'_, DaemonState>, IpcError> {
        let state = self.state.write().await;
        if state.ui.as_ref().is_some_and(|c| !session.owns(c))
            || session.conn_cancel.is_cancelled()
            || self.is_shutting_down()
        {
            return Err(IpcError::new("ui_unavailable", "UI 连接已失效"));
        }
        Ok(state)
    }

    async fn handle_sync_request(
        &self,
        session: &LocalUiSession,
        method: &str,
        raw: &str,
    ) -> Result<Value, IpcError> {
        match method {
            "sync.snapshot" => {
                let mut snapshot: DaemonSnapshot = serde_json::from_str(raw)
                    .map_err(|_| IpcError::new("invalid_params", "无效快照"))?;
                let rc_enabled = snapshot.settings.experimental_remote_code;
                let code_projects_val = snapshot.settings.code_projects.take();
                let forward_cfg_val = snapshot.settings.port_forward_config.take();
                let x11_ids = std::mem::take(&mut snapshot.settings.x11_service_ids);
                let mcp_cfg = snapshot.settings.mcp_config.take();
                self.sync_state(session).await?.apply_snapshot(snapshot);
                let mcp_mode = resolve_mcp_access_mode(mcp_cfg.as_ref());
                let desktop_tools =
                    mcp_cfg.and_then(|mut cfg| cfg.get_mut("desktopTools").map(Value::take));
                self.ops_mcp
                    .apply_snapshot_settings(rc_enabled, mcp_mode, desktop_tools)
                    .await;
                if let Some(Value::Array(items)) = code_projects_val {
                    let parsed: Vec<SyncedCodeProject> = items
                        .into_iter()
                        .filter_map(|v| serde_json::from_value(v).ok())
                        .collect();
                    self.projects.sync_from_snapshot(rc_enabled, parsed).await;
                } else {
                    self.projects.set_enabled(rc_enabled).await;
                    self.projects.reconcile_hosts().await;
                }
                let forward_cfg = forward_cfg_val
                    .and_then(|v| serde_json::from_value::<SyncedGlobalPortForwardConfig>(v).ok());
                self.forward.sync_from_snapshot(self, forward_cfg).await;
                self.x11.sync_from_snapshot(self, x11_ids).await;
                self.proxy.on_snapshot_updated(self, false).await;
                self.workspace_ready
                    .store(!self.is_shutting_down(), Ordering::Release);
                self.refresh_tray().await;
                Ok(json!({ "ok": true }))
            }
            "sync.ui_delta" => {
                let UiDeltaParams {
                    active_session_id: active,
                    preferences,
                } = serde_json::from_str(raw)
                    .map_err(|_| IpcError::new("invalid_params", "无效的 UI 变更"))?;
                let (refresh, language_changed) = {
                    let mut state = self.state.write().await;
                    if session.conn_cancel.is_cancelled()
                        || state.ui.as_ref().is_none_or(|ui| !session.owns(ui))
                    {
                        return Ok(json!({ "ok": false }));
                    }
                    if let Some(id) = active {
                        for row in &mut state.ui_sessions {
                            row.active = Some(row.id.as_str()) == id.as_deref();
                        }
                    }
                    let language_changed = preferences
                        .as_ref()
                        .is_some_and(|prefs| prefs.language_code != state.settings.language_code);
                    (
                        preferences.is_some_and(|prefs| state.apply_tray_preferences(prefs)),
                        language_changed,
                    )
                };
                // Focus is only reported by MCP. It does not change the tray or X11.
                if language_changed {
                    self.forward.update_tray_summary(self).await;
                    self.x11.update_tray_summary(self).await;
                    self.proxy.update_tray_summary(self).await;
                }
                if refresh {
                    self.refresh_tray().await;
                }
                Ok(json!({ "ok": true }))
            }
            "sync.ui_sessions" => {
                #[derive(Deserialize)]
                struct Sessions {
                    #[serde(default)]
                    sessions: Vec<SyncedUiSession>,
                }
                let Sessions { sessions } = serde_json::from_str(raw)
                    .map_err(|_| IpcError::new("invalid_params", "无效会话列表"))?;
                {
                    let mut state = self.state.write().await;
                    if state.ui.as_ref().is_none_or(|ui| !session.owns(ui)) {
                        return Ok(json!({ "ok": false }));
                    }
                    state.ui_sessions = sessions;
                }
                self.x11.refresh_tray_summary().await;
                Ok(json!({ "ok": true }))
            }
            "sync.secrets" => {
                #[derive(Deserialize)]
                struct Secrets {
                    #[serde(default)]
                    entries: HashMap<String, Option<String>>,
                }
                let Secrets { entries } = serde_json::from_str(raw)
                    .map_err(|_| IpcError::new("invalid_params", "无效凭据更新参数"))?;
                let count = {
                    let mut guard = self.sync_state(session).await?;
                    guard.secrets.apply_updates(entries);
                    guard.secrets.len()
                };
                self.projects.reconcile_nodes().await;
                Ok(json!({ "count": count }))
            }
            _ => Err(IpcError::new("method_not_found", "未知同步方法")),
        }
    }

    async fn handle_request(
        &self,
        session: &LocalUiSession,
        method: &str,
        raw: &str,
    ) -> Result<Value, IpcError> {
        if self.is_shutting_down() {
            return Err(IpcError::new("daemon_stopped", "本地服务正在退出"));
        }
        if method.starts_with("sync.") {
            return self.handle_sync_request(session, method, raw).await;
        }
        let params: Value = serde_json::from_str(raw)
            .map_err(|_| IpcError::new("invalid_params", "无效的 IPC 请求参数"))?;
        let missing = |name: &str| IpcError::new("invalid_params", format!("缺少 {name}"));
        let required_str = |name: &str| {
            params
                .get(name)
                .and_then(Value::as_str)
                .ok_or_else(|| missing(name))
        };
        let required_bool = |name: &str| {
            params
                .get(name)
                .and_then(Value::as_bool)
                .ok_or_else(|| missing(name))
        };
        // The legacy allowPrompt alias is accepted only by proxy methods.
        let proxy_prompt = || {
            params
                .get("allowHostKeyPrompt")
                .or_else(|| params.get("allowPrompt"))
                == Some(&Value::Bool(true))
        };
        match method {
            "daemon.ping" | "daemon.status" => {
                let state = self.state.read().await;
                let mut status = json!({
                    "pid": std::process::id(),
                    "version": IPC_PROTOCOL_VERSION,
                    "uiAttached": state.ui.is_some(),
                    "uiVisible": state.ui_visible(),
                });
                if method == "daemon.status" {
                    status["hostCount"] = state.hosts.len().into();
                    status["gatewayCount"] = state.gateways.len().into();
                    status["identityCount"] = state.identities.len().into();
                    status["knownHostCount"] = state.known_hosts.len().into();
                    status["uiSessionCount"] = state.ui_sessions.len().into();
                    status["secretCount"] = state.secrets.len().into();
                    status["services"] = state.services.snapshot();
                }
                Ok(status)
            }
            "daemon.shutdown" => self.shutdown_services().await,
            "ui.attach" => {
                let tray_updates = params.get("trayUpdates") == Some(&Value::Bool(true));
                self.attach_ui(session, tray_updates).await
            }
            "ui.set_visible" => {
                let visible = params
                    .get("visible")
                    .and_then(Value::as_bool)
                    .ok_or_else(|| IpcError::new("invalid_params", "缺少 visible 布尔值"))?;
                let mut state = self.state.write().await;
                if let Some(ui) = state.ui.as_mut().filter(|ui| session.owns(ui)) {
                    ui.visible = visible;
                    drop(state);
                    self.refresh_tray().await;
                }
                Ok(json!({ "visible": visible }))
            }
            "tray.action" => {
                let action = params
                    .get("id")
                    .and_then(Value::as_str)
                    .ok_or_else(|| IpcError::new("invalid_params", "缺少托盘动作 id"))?;
                self.handle_tray_menu_selected(action).await;
                Ok(json!({ "ok": true }))
            }
            "tray.menu_state" => {
                let guard = self.state.read().await;
                let menu = tray_menu::build_tray_menu(&guard);
                serde_json::to_value(menu).map_err(|e| IpcError::new("internal", e.to_string()))
            }
            // Private UI request, never a public MCP tool. Check the original
            // callback is still pending after local approval or a screen wait.
            "mcp.desktop_active" => {
                let id = params
                    .get("callbackId")
                    .and_then(Value::as_u64)
                    .ok_or_else(|| missing("callbackId"))?;
                let tool = required_str("tool")?;
                let spec = lookup(tool);
                let opening = spec.is_some_and(|s| s.group == ToolGroup::Ops(OpsTool::OpenService));
                let allowed = match spec {
                    Some(spec) => opening || self.ops_mcp.desktop_enabled(spec).await,
                    None => false,
                };
                let active = allowed
                    && self.state.read().await.ui.as_ref().is_some_and(|ui| {
                        if !session.owns(ui) {
                            return false;
                        }
                        let mut callbacks = ui.callbacks.lock().unwrap_or_else(|e| e.into_inner());
                        let Some(reply) = callbacks.get_mut(&id) else {
                            return false;
                        };
                        if !opening {
                            return reply.desktop_open.is_none();
                        }
                        let Some(request) = reply
                            .desktop_open
                            .as_ref()
                            .and_then(Weak::upgrade)
                            .filter(|s| s.is_active())
                        else {
                            return false;
                        };
                        if !reply.notified && params["certificatePending"] == true {
                            reply.notified = true;
                            request.progress(
                                "Review the RDP certificate in the PagaShell session to continue.",
                            );
                        }
                        true
                    });
                Ok(json!({"active": active}))
            }
            "mcp.set_access_mode" => {
                let mode = required_str("accessMode")?.to_owned();
                Ok(self.ops_mcp.set_access_mode(mode).await)
            }
            "mcp.set_remote_code_enabled" => {
                let enabled = required_bool("enabled")?;
                Ok(self.ops_mcp.set_remote_code_enabled(enabled).await)
            }
            "mcp.clear_audit" => Ok(self.ops_mcp.clear_audit().await),
            "mcp.status" => Ok(self.ops_mcp.status_snapshot().await),
            "projects.sync" => {
                let enabled = required_bool("enabled")?;
                if let Some(nodes) = params.get("nodes") {
                    self.sync_state(session).await?.settings.code_nodes =
                        decode_param(nodes, "节点列表")?;
                }
                let projects = params
                    .get("projects")
                    .map(|v| decode_param(v, "项目列表"))
                    .transpose()?
                    .unwrap_or_default();
                self.projects.sync(enabled, projects).await;
                Ok(self.projects.status_snapshot().await)
            }
            "projects.status" => Ok(self.projects.status_snapshot().await),
            "projects.verify_node" => {
                self.projects
                    .verify_node(required_str("nodeId")?)
                    .await
                    .map_err(|code| IpcError::new(code.clone(), code))?;
                Ok(json!({"verified":true}))
            }
            "projects.connect" => {
                let project_id = required_str("projectId")?;
                let allow_trust = params.get("allowTrustPrompt") == Some(&Value::Bool(true));
                self.projects
                    .connect(project_id, allow_trust)
                    .await
                    .map_err(|code| IpcError::new(code.clone(), code))
            }
            "projects.disconnect" => {
                let project_id = required_str("projectId")?;
                self.projects.disconnect(project_id).await;
                Ok(self.projects.status_snapshot().await)
            }
            "projects.call" => {
                let project_id = required_str("projectId")?;
                let tool = required_str("tool")?;
                let args = params
                    .get("arguments")
                    .and_then(Value::as_object)
                    .cloned()
                    .unwrap_or_default();
                let caller = params
                    .get("caller")
                    .and_then(Value::as_str)
                    .unwrap_or("desktop");
                self.projects
                    .call(project_id, tool, args, caller)
                    .await
                    .map_err(|code| IpcError::new(code.clone(), code))
            }
            "projects.cancel_approval" => {
                let project_id = required_str("projectId")?;
                let caller = params
                    .get("caller")
                    .and_then(Value::as_str)
                    .unwrap_or("desktop");
                self.projects.cancel_approval(project_id, caller).await;
                Ok(json!({ "ok": true }))
            }
            "forward.sync_config" => {
                let config = decode_param(&params, "端口转发配置")?;
                self.forward.sync_config(config).await;
                Ok(self.forward.status_snapshot().await)
            }
            "forward.status" => Ok(self.forward.status_snapshot().await),
            "forward.start" => {
                let host_id = required_str("hostId")?;
                let ports = optional_param(&params, "ports", "端口映射")?;
                let allow_prompt = params.get("allowHostKeyPrompt") == Some(&Value::Bool(true));
                let override_chain = optional_param(&params, "overrideChain", "连接链参数")?;
                self.forward
                    .start(
                        host_id,
                        ports,
                        allow_prompt,
                        override_chain,
                        params.get("commandId").and_then(Value::as_u64),
                    )
                    .await
                    .map_err(|err| forwarding_error(err, "forward_error"))
            }
            "forward.stop" => {
                let host_id = required_str("hostId")?;
                Ok(self
                    .forward
                    .stop(host_id, params.get("commandId").and_then(Value::as_u64))
                    .await)
            }
            "forward.stop_all" => Ok(self
                .forward
                .stop_all(params.get("commandId").and_then(Value::as_u64))
                .await),
            "forward.clear_host_key_failure" => {
                let host_id = required_str("hostId")?;
                let trusted = optional_param(&params, "trusted", "主机指纹参数")?;
                Ok(self.forward.clear_host_key_failure(host_id, trusted).await)
            }
            "x11.sync_config" => {
                let service_ids = params
                    .get("serviceIds")
                    .map(|v| decode_param(v, " X11 服务列表"))
                    .transpose()?
                    .unwrap_or_default();
                self.x11.sync_config(service_ids).await;
                Ok(self.x11.status_snapshot().await)
            }
            "x11.probe" => Ok(self.x11.probe().await),
            "x11.status" => Ok(self.x11.status_snapshot().await),
            "x11.start" => {
                let host_id = required_str("hostId")?;
                let allow_prompt = params.get("allowHostKeyPrompt") == Some(&Value::Bool(true));
                let override_chain = optional_param(&params, "overrideChain", "连接链参数")?;
                self.x11
                    .start(host_id, allow_prompt, override_chain)
                    .await
                    .map_err(|err| forwarding_error(err, "x11_error"))
            }
            "x11.stop" => {
                let host_id = required_str("hostId")?;
                Ok(self.x11.stop(host_id).await)
            }
            "x11.stop_all" => Ok(self.x11.stop_all().await),
            "x11.clear_host_key_failure" => {
                let host_id = required_str("hostId")?;
                let trusted = optional_param(&params, "trusted", "主机指纹参数")?;
                Ok(self.x11.clear_host_key_failure(host_id, trusted).await)
            }
            "proxy.sync_config" => {
                let cfg = decode_param(params.get("config").unwrap_or(&params), "动态代理配置")?;
                self.proxy.sync_config(cfg).await
            }
            "proxy.status" => Ok(self.proxy.status_snapshot().await),
            "proxy.start" => {
                let config_override = optional_param(&params, "config", "动态代理配置")?;
                let allow_prompt = proxy_prompt();
                let override_chains =
                    optional_param(&params, "overrideChains", "网关链路参数")?.unwrap_or_default();
                let failed_gateways =
                    optional_param(&params, "failedGateways", "失败网关参数")?.unwrap_or_default();
                self.proxy
                    .start(
                        config_override,
                        allow_prompt,
                        override_chains,
                        failed_gateways,
                    )
                    .await
            }
            "proxy.cancel_start" => {
                self.proxy.cancel_start();
                Ok(json!({ "ok": true }))
            }
            "proxy.stop" => self.proxy.stop().await,
            "proxy.set_routing_mode" => {
                let mode = required_str("mode")?;
                let global_gateway_id = params
                    .get("globalGatewayId")
                    .and_then(Value::as_str)
                    .map(ToOwned::to_owned);
                let allow_prompt = proxy_prompt();
                let override_chains =
                    optional_param(&params, "overrideChains", "网关链路参数")?.unwrap_or_default();
                self.proxy
                    .set_routing_mode(mode, global_gateway_id, allow_prompt, override_chains)
                    .await
            }
            "proxy.add_gateway" => {
                let gateway_id = required_str("gatewayId")?;
                let insert_at = params
                    .get("insertAt")
                    .and_then(Value::as_u64)
                    .map(|v| v as usize);
                let enabled = params
                    .get("enabled")
                    .and_then(Value::as_bool)
                    .unwrap_or(true);
                let rules = optional_param(&params, "rules", "代理规则")?.unwrap_or_default();
                let allow_prompt = proxy_prompt();
                let override_chain = optional_param(&params, "overrideChain", "网关链路参数")?;
                self.proxy
                    .add_gateway(
                        gateway_id,
                        insert_at,
                        enabled,
                        rules,
                        allow_prompt,
                        override_chain,
                    )
                    .await
            }
            "proxy.remove_gateway" => {
                let gateway_id = required_str("gatewayId")?;
                self.proxy.remove_gateway(gateway_id).await
            }
            "proxy.set_gateway_enabled" => {
                let gateway_id = required_str("gatewayId")?;
                let enabled = required_bool("enabled")?;
                let allow_prompt = proxy_prompt();
                let override_chain = optional_param(&params, "overrideChain", "网关链路参数")?;
                self.proxy
                    .set_gateway_enabled(gateway_id, enabled, allow_prompt, override_chain)
                    .await
            }
            "proxy.reconnect_gateway" => {
                let gateway_id = required_str("gatewayId")?;
                let allow_prompt = proxy_prompt();
                let override_chain = optional_param(&params, "overrideChain", "网关链路参数")?;
                self.proxy
                    .reconnect_gateway(gateway_id, allow_prompt, override_chain)
                    .await
            }
            "proxy.set_system_proxy" => {
                let enabled = required_bool("enabled")?;
                self.proxy.set_system_proxy(enabled).await
            }
            "proxy.set_chain_system_proxy" => {
                let enabled = params
                    .get("enabled")
                    .or_else(|| params.get("chain"))
                    .and_then(Value::as_bool)
                    .ok_or_else(|| IpcError::new("invalid_params", "缺少 enabled"))?;
                self.proxy.set_chain_system_proxy(enabled).await
            }
            "proxy.set_tun_enabled" => {
                let enabled = required_bool("enabled")?;
                self.proxy.set_tun_enabled(enabled).await
            }
            "proxy.tun_inspect" => self.proxy.inspect_tun_installation().await,
            "proxy.tun_install" => {
                let install = required_bool("install")?;
                self.proxy.change_tun_installation(install).await
            }
            _ => Err(IpcError::new(
                "method_not_found",
                format!("未知方法: {method}"),
            )),
        }
    }
}

/// Wait for the socket/pipe to be bound before making the workspace available.
pub(crate) async fn start_listener(
    hub: Arc<DaemonHub>,
    paths: DaemonPaths,
    token: String,
    shutdown_rx: oneshot::Receiver<()>,
) -> Result<tokio::task::JoinHandle<Result<()>>> {
    let (ready, started) = oneshot::channel();
    let task = tokio::spawn(serve_ipc(hub, paths, token, shutdown_rx, ready));
    if started.await.is_err() {
        task.await??;
        anyhow::bail!("本地服务未启动");
    }
    Ok(task)
}

#[cfg(unix)]
async fn serve_ipc(
    hub: Arc<DaemonHub>,
    paths: DaemonPaths,
    token: String,
    mut shutdown_rx: oneshot::Receiver<()>,
    ready: oneshot::Sender<()>,
) -> Result<()> {
    use std::os::unix::fs::PermissionsExt;
    use tokio::net::UnixListener;

    paths.ensure_secure_dir()?;
    let _ = std::fs::remove_file(&paths.endpoint);
    let listener = UnixListener::bind(&paths.endpoint).context("无法绑定本地服务 Unix 套接字")?;
    std::fs::set_permissions(&paths.endpoint, std::fs::Permissions::from_mode(0o600))
        .context("无法设置本地服务套接字权限")?;

    let expected_uid = unsafe { libc::geteuid() };
    let _ = ready.send(());
    loop {
        tokio::select! {
            _ = &mut shutdown_rx => break,
            accepted = listener.accept() => {
                match accepted {
                    Ok((stream, _)) => {
                        match stream.peer_cred() {
                            Ok(cred) if cred.uid() == expected_uid => {}
                            Ok(_) | Err(_) => {
                                continue;
                            }
                        }
                        let hub_clone = hub.clone();
                        let token_clone = token.clone();
                        tokio::spawn(async move {
                            handle_client_stream(hub_clone, token_clone, stream).await;
                        });
                    }
                    Err(err) => {
                        tracing::warn!("daemon accept error: {err}");
                        tokio::time::sleep(Duration::from_millis(50)).await;
                    }
                }
            }
        }
    }
    Ok(())
}

#[cfg(windows)]
async fn serve_ipc(
    hub: Arc<DaemonHub>,
    paths: DaemonPaths,
    token: String,
    mut shutdown_rx: oneshot::Receiver<()>,
    ready: oneshot::Sender<()>,
) -> Result<()> {
    use tokio::net::windows::named_pipe::{NamedPipeServer, ServerOptions};

    let security = CurrentUserSecurityDescriptor::for_current_process()?;
    let create_instance = |first: bool| -> Result<NamedPipeServer> {
        let mut opts = ServerOptions::new();
        opts.first_pipe_instance(first).reject_remote_clients(true);
        let mut attrs = security.as_attributes();
        let server = unsafe {
            opts.create_with_security_attributes_raw(&paths.endpoint, (&raw mut attrs).cast())
        }
        .context("无法创建本地服务命名管道")?;
        Ok(server)
    };

    let mut server = create_instance(true)?;
    let _ = ready.send(());
    loop {
        tokio::select! {
            _ = &mut shutdown_rx => break,
            connected = server.connect() => {
                match connected {
                    Ok(()) => {
                        let client = server;
                        server = create_instance(false)?;
                        let hub_clone = hub.clone();
                        let token_clone = token.clone();
                        tokio::spawn(async move {
                            handle_client_stream(hub_clone, token_clone, client).await;
                        });
                    }
                    Err(err) => {
                        tracing::warn!("daemon pipe connect error: {err}");
                        server = create_instance(false)?;
                    }
                }
            }
        }
    }
    Ok(())
}

#[cfg(windows)]
struct CurrentUserSecurityDescriptor {
    raw: windows_sys::Win32::Security::PSECURITY_DESCRIPTOR,
}

#[cfg(windows)]
unsafe impl Send for CurrentUserSecurityDescriptor {}
#[cfg(windows)]
unsafe impl Sync for CurrentUserSecurityDescriptor {}

#[cfg(windows)]
impl Drop for CurrentUserSecurityDescriptor {
    fn drop(&mut self) {
        if !self.raw.is_null() {
            unsafe {
                windows_sys::Win32::Foundation::LocalFree(self.raw.cast());
            }
        }
    }
}

#[cfg(windows)]
impl CurrentUserSecurityDescriptor {
    fn for_current_process() -> Result<Self> {
        use std::os::windows::io::{AsRawHandle, FromRawHandle, OwnedHandle};
        use windows_sys::Win32::Foundation::{GetLastError, LocalFree, ERROR_INSUFFICIENT_BUFFER};
        use windows_sys::Win32::Security::Authorization::{
            ConvertSidToStringSidW, ConvertStringSecurityDescriptorToSecurityDescriptorW,
            SDDL_REVISION_1,
        };
        use windows_sys::Win32::Security::{
            GetTokenInformation, TokenUser, TOKEN_QUERY, TOKEN_USER,
        };
        use windows_sys::Win32::System::Threading::{GetCurrentProcess, OpenProcessToken};

        let mut token_raw = std::ptr::null_mut();
        if unsafe { OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &mut token_raw) } == 0 {
            return Err(
                anyhow::Error::new(std::io::Error::last_os_error()).context("无法打开当前进程令牌")
            );
        }
        let token = unsafe { OwnedHandle::from_raw_handle(token_raw) };

        let mut needed: u32 = 0;
        let _ = unsafe {
            GetTokenInformation(
                token.as_raw_handle(),
                TokenUser,
                std::ptr::null_mut(),
                0,
                &mut needed,
            )
        };
        let err = unsafe { GetLastError() };
        anyhow::ensure!(
            err == ERROR_INSUFFICIENT_BUFFER && needed > 0,
            "无法查询进程用户 SID"
        );
        let mut buf = vec![0u8; needed as usize];
        if unsafe {
            GetTokenInformation(
                token.as_raw_handle(),
                TokenUser,
                buf.as_mut_ptr().cast(),
                needed,
                &mut needed,
            )
        } == 0
        {
            return Err(
                anyhow::Error::new(std::io::Error::last_os_error()).context("无法读取进程用户 SID")
            );
        }

        let token_user = unsafe { &*(buf.as_ptr().cast::<TOKEN_USER>()) };
        let mut sid_wstr: windows_sys::core::PWSTR = std::ptr::null_mut();
        if unsafe { ConvertSidToStringSidW(token_user.User.Sid, &mut sid_wstr) } == 0
            || sid_wstr.is_null()
        {
            return Err(
                anyhow::Error::new(std::io::Error::last_os_error()).context("无法格式化用户 SID")
            );
        }
        let sid_len = (0..)
            .take_while(|&i| unsafe { *sid_wstr.add(i) } != 0)
            .count();
        let sid_slice = unsafe { std::slice::from_raw_parts(sid_wstr, sid_len) };
        let sid = String::from_utf16_lossy(sid_slice);
        unsafe { LocalFree(sid_wstr.cast()) };

        let sddl = format!("D:(A;;GA;;;{sid})");
        let wide: Vec<u16> = sddl.encode_utf16().chain(std::iter::once(0)).collect();
        let mut sd = std::ptr::null_mut();
        if unsafe {
            ConvertStringSecurityDescriptorToSecurityDescriptorW(
                wide.as_ptr(),
                SDDL_REVISION_1,
                &mut sd,
                std::ptr::null_mut(),
            )
        } == 0
            || sd.is_null()
        {
            return Err(anyhow::Error::new(std::io::Error::last_os_error())
                .context("无法创建管道安全描述符"));
        }
        Ok(Self { raw: sd })
    }

    fn as_attributes(&self) -> windows_sys::Win32::Security::SECURITY_ATTRIBUTES {
        windows_sys::Win32::Security::SECURITY_ATTRIBUTES {
            nLength: std::mem::size_of::<windows_sys::Win32::Security::SECURITY_ATTRIBUTES>()
                as u32,
            lpSecurityDescriptor: self.raw,
            bInheritHandle: 0,
        }
    }
}

fn hello_ok(ui_already_attached: bool) -> IpcMessage {
    IpcMessage::HelloOk {
        pid: std::process::id(),
        version: IPC_PROTOCOL_VERSION,
        ui_already_attached,
    }
}

fn resolve_mcp_access_mode(mcp_cfg: Option<&Value>) -> String {
    // Legacy grants required a separate HTTP secret. A local command must
    // receive its own explicit grant before it can expose write tools.
    mcp_cfg
        .and_then(Value::as_object)
        .filter(|cfg| {
            !["enabled", "port", "tokenSecretRef"]
                .iter()
                .any(|key| cfg.contains_key(*key))
        })
        .and_then(|cfg| cfg.get("accessMode")?.as_str())
        .unwrap_or("readOnly")
        .to_owned()
}

/// External endpoints accept only an activation handshake or a dedicated
/// MCP connection. Neither path can obtain a LocalUiSession.
async fn handle_client_stream<S>(hub: Arc<DaemonHub>, expected: String, mut stream: S)
where
    S: AsyncRead + AsyncWrite + Unpin + Send + 'static,
{
    let Ok(Ok(Some(hello))) = tokio::time::timeout(HELLO_TIMEOUT, read_frame(&mut stream)).await
    else {
        return;
    };
    let authenticated = |token: &str, version| {
        version == IPC_PROTOCOL_VERSION
            && constant_time_eq(token, &expected)
            && !hub.is_shutting_down()
    };
    match hello {
        IpcMessage::Hello {
            token,
            role,
            version,
        } if authenticated(&token, version) => {
            if role == ClientRole::Ui {
                hub.send_ui_action(tray_menu::ACTION_SHOW_WINDOW).await;
            }
            let _ = write_frame(&mut stream, &hello_ok(true)).await;
        }
        IpcMessage::McpHello {
            token,
            version,
            project_id,
        } if authenticated(&token, version) && hub.workspace_ready.load(Ordering::Acquire) => {
            let connection = match &project_id {
                Some(id) => hub.projects.connect_mcp(id).await,
                None => hub.ops_mcp.connect_mcp(),
            };
            if let Some(connection) = connection {
                let (reader, writer) = tokio::io::split(stream);
                let _ = connection.serve(reader, writer).await;
                if project_id.is_none() {
                    hub.ops_mcp.release_idle_sessions().await;
                }
            }
        }
        _ => {}
    }
}

fn constant_time_eq(a: &str, b: &str) -> bool {
    !b.is_empty() && a.len() == b.len() && bool::from(a.as_bytes().ct_eq(b.as_bytes()))
}

fn decode_param<T: serde::de::DeserializeOwned>(value: &Value, label: &str) -> Result<T, IpcError> {
    T::deserialize(value).map_err(|e| IpcError::new("invalid_params", format!("无效{label}: {e}")))
}

fn optional_param<T: serde::de::DeserializeOwned>(
    params: &Value,
    field: &str,
    label: &str,
) -> Result<Option<T>, IpcError> {
    params
        .get(field)
        .filter(|v| !v.is_null())
        .map(|v| decode_param(v, label))
        .transpose()
}

fn forwarding_error(err: String, fallback: &'static str) -> IpcError {
    match err.as_str() {
        "ssh_host_key_changed" => IpcError::new(
            "ssh_host_key_changed",
            "主机指纹已变化，请确认服务器身份后再连接",
        ),
        "ssh_host_key_untrusted" => IpcError::new(
            "ssh_host_key_untrusted",
            "主机指纹未受信任，请先核验主机身份",
        ),
        _ => IpcError::new(fallback, err),
    }
}

#[cfg(test)]
#[path = "ssh_review_tests.rs"]
mod ssh_review_tests;

#[cfg(test)]
mod tests {
    use super::*;
    use crate::daemon::ipc_client::{activate_existing, open_stream};

    #[tokio::test]
    async fn list_parameters_distinguish_omitted_and_null_but_optional_fields_accept_both() {
        let (shutdown, _) = oneshot::channel();
        let hub = DaemonHub::new(shutdown);
        let (ui, _rx, _) = hub.open_local_ui_session().await;
        for (method, key, label) in [
            ("projects.sync", "projects", "项目列表"),
            ("x11.sync_config", "serviceIds", " X11 服务列表"),
        ] {
            let mut params = json!({"enabled":false});
            let default = ui.request(method, params.clone()).await.unwrap();
            params[key] = json!([]);
            assert_eq!(default, ui.request(method, params.clone()).await.unwrap());
            for value in [Value::Null, json!({}), json!([123])] {
                params[key] = value;
                let err = ui.request(method, params.clone()).await.unwrap_err();
                assert!(err
                    .to_string()
                    .starts_with(&format!("invalid_params:无效{label}: ")));
            }
        }
        for params in [json!({}), json!({"rules":null})] {
            assert_eq!(
                optional_param::<Vec<String>>(&params, "rules", "代理规则").unwrap(),
                None
            );
        }
        ui.close().await;
        hub.shutdown_services().await.unwrap();
    }

    #[tokio::test(start_paused = true)]
    async fn ui_callback_cleanup_covers_cancel_timeout_and_replacement() {
        let (shutdown, _) = oneshot::channel();
        let hub = DaemonHub::new(shutdown);
        let (ui, mut rx, _) = hub.open_local_ui_session().await;
        ui.request("ui.attach", json!({})).await.unwrap();
        let callback =
            || hub.call_ui_callback("ui.mcp_ops_call", json!({}), false, Duration::from_secs(30));
        let mut cancelled = Box::pin(callback());
        assert!(futures_util::poll!(&mut cancelled).is_pending());
        drop(cancelled);
        {
            let state = hub.state.read().await;
            assert!(state
                .ui
                .as_ref()
                .unwrap()
                .callbacks
                .lock()
                .unwrap()
                .is_empty());
        }

        // A cancelled call leaves its event in the queue. Fill the remaining slots.
        while rx.capacity() > 0 {
            hub.send_event_to_ui("test", Value::Null).await;
        }
        assert_eq!(callback().await.unwrap_err().code, "callback_timeout");
        assert!(matches!(rx.recv().await, Some(IpcMessage::Callback { .. })));
        while rx.try_recv().is_ok() {}
        let mut pending = Box::pin(callback());
        assert!(futures_util::poll!(&mut pending).is_pending());
        let (other, _rx, _) = hub.open_local_ui_session().await;
        other.request("ui.attach", json!({})).await.unwrap();
        assert_eq!(pending.await.unwrap_err().code, "ui_unavailable");
    }

    #[tokio::test(start_paused = true)]
    async fn lifecycle_timeout_and_cancellation_do_not_leave_requests_behind() {
        let (shutdown, _) = oneshot::channel();
        let hub = DaemonHub::new(shutdown);
        let (session, _rx, _) = hub.open_local_ui_session().await;
        let lock = session.ui_lifecycle_lock.lock().await;
        let err = session.request("ui.attach", json!({})).await.unwrap_err();
        assert!(err.to_string().starts_with("daemon_timeout:"));
        drop(lock);
        assert!(hub.state.read().await.ui.is_none());
        session.request("ui.attach", json!({})).await.unwrap();

        let state = hub.state.write().await;
        let mut pending = Box::pin(session.request("daemon.status", json!({})));
        assert!(futures_util::poll!(&mut pending).is_pending());
        let mut closing = Box::pin(session.close());
        assert!(futures_util::poll!(&mut closing).is_pending());
        assert!(pending
            .await
            .unwrap_err()
            .to_string()
            .starts_with("daemon_disconnected:"));
        drop(state);
        closing.await;
        session.close().await;
        assert!(hub.state.read().await.ui.is_none());
    }

    #[tokio::test]
    async fn queued_actions_and_tray_state_belong_to_the_attached_window() {
        let (shutdown, _) = oneshot::channel();
        let hub = DaemonHub::new(shutdown);
        for n in 0..18 {
            hub.send_ui_action(&n.to_string()).await;
        }
        let (first, mut old_events, _) = hub.open_local_ui_session().await;
        let (next, mut new_events, _) = hub.open_local_ui_session().await;
        let options = json!({"trayUpdates": true});
        let attached = first.request("ui.attach", options.clone()).await.unwrap();
        let actions = attached["queuedCommands"].as_array().unwrap();
        assert_eq!(actions.len(), 16);
        assert!(
            matches!(old_events.recv().await, Some(IpcMessage::Event {event, ..}) if event == "tray.state")
        );
        for (n, action) in (2..18).zip(actions) {
            assert_eq!(action["action"], n.to_string());
            assert_eq!(
                old_events.recv().await,
                Some(IpcMessage::Event {
                    event: "ui.command".into(),
                    data: action.clone(),
                })
            );
        }
        let again = first.request("ui.attach", options.clone()).await.unwrap();
        assert_eq!(again["queuedCommands"], json!([]));
        assert!(old_events.try_recv().is_err());

        while old_events.capacity() > 0 {
            hub.send_event_to_ui("test", Value::Null).await;
        }
        let mut blocked = Box::pin(first.request("ui.set_visible", json!({"visible": false})));
        assert!(futures_util::poll!(&mut blocked).is_pending());
        let replacement = next.request("ui.attach", options).await.unwrap();
        assert_eq!(replacement["queuedCommands"], json!([]));
        assert!(
            matches!(new_events.recv().await, Some(IpcMessage::Event {event, ..}) if event == "tray.state")
        );
        drop(old_events);
        blocked.await.unwrap();
        first.close().await;
        hub.refresh_tray().await;
        assert!(new_events.try_recv().is_err());
        assert!(hub.state.read().await.ui_visible());
    }

    #[tokio::test]
    async fn authenticated_external_clients_cannot_issue_ui_or_service_commands() {
        let (shutdown, _) = oneshot::channel();
        let hub = DaemonHub::new(shutdown);
        let (ui, mut events, _) = hub.open_local_ui_session().await;
        ui.request("ui.attach", json!({})).await.unwrap();

        for role in [ClientRole::Control, ClientRole::Ui] {
            let (mut caller, server) = tokio::io::duplex(4096);
            write_frame(
                &mut caller,
                &IpcMessage::Hello {
                    token: "local".into(),
                    role,
                    version: IPC_PROTOCOL_VERSION,
                },
            )
            .await
            .unwrap();
            for method in ["ui.attach", "ui.set_visible", "daemon.shutdown"] {
                write_frame(
                    &mut caller,
                    &IpcMessage::Request {
                        id: 1,
                        method: method.into(),
                        params: json!({"visible": false}),
                    },
                )
                .await
                .unwrap();
            }
            handle_client_stream(hub.clone(), "local".into(), server).await;
            assert_eq!(read_frame(&mut caller).await.unwrap(), Some(hello_ok(true)));
            assert!(read_frame(&mut caller).await.unwrap().is_none());
            assert!(!hub.is_shutting_down());
            assert!(hub.state.read().await.ui_visible());
            assert!(ui.owns(hub.state.read().await.ui.as_ref().unwrap()));
            assert_eq!(events.try_recv().is_ok(), role == ClientRole::Ui);
        }
    }

    #[tokio::test]
    async fn only_the_in_process_ui_can_control_services_and_receive_callbacks() {
        let temp = tempfile::tempdir().unwrap();
        let paths = DaemonPaths::in_directory(temp.path().join("ipc")).unwrap();
        let _lock = paths.acquire_lock().unwrap();
        let token = paths.write_auth_token().unwrap();
        let (tx, rx) = oneshot::channel();
        let hub = DaemonHub::new(tx);
        let server_task = start_listener(hub.clone(), paths.clone(), token.clone(), rx)
            .await
            .unwrap();

        let mut wrong = open_stream(&paths.endpoint).await.unwrap();
        write_frame(
            &mut wrong,
            &IpcMessage::Hello {
                token: "0".repeat(64),
                role: ClientRole::Control,
                version: IPC_PROTOCOL_VERSION,
            },
        )
        .await
        .unwrap();
        assert!(!matches!(read_frame(&mut wrong).await, Ok(Some(_))));

        let (ui_client, mut ui_events, _) = hub.open_local_ui_session().await;

        let ping = ui_client.request("daemon.ping", json!({})).await.unwrap();
        assert_eq!(ping["version"], IPC_PROTOCOL_VERSION);

        ui_client
            .request("ui.attach", json!({"trayUpdates": true}))
            .await
            .unwrap();
        let Some(IpcMessage::Event { event, data }) = ui_events.recv().await else {
            panic!("missing initial tray menu");
        };
        assert_eq!(event, "tray.state");
        assert_eq!(data["items"][0]["id"], tray_menu::ACTION_HIDE_WINDOW);
        let status = ui_client.request("daemon.status", json!({})).await.unwrap();
        assert_eq!(status["uiAttached"], true);
        assert_eq!(status["uiVisible"], true);
        assert_eq!(activate_existing(&paths).await.unwrap(), std::process::id());
        let Some(IpcMessage::Event { event, data }) = ui_events.recv().await else {
            panic!("second launch did not activate the existing window");
        };
        assert_eq!(event, "ui.command");
        assert_eq!(data["action"], tray_menu::ACTION_SHOW_WINDOW);

        // Toggle minimize-to-tray via tray action and check tray menu state + event.
        ui_client
            .request(
                "tray.action",
                json!({ "id": tray_menu::ACTION_TOGGLE_MINIMIZE_TO_TRAY }),
            )
            .await
            .unwrap();
        let menu = ui_client
            .request("tray.menu_state", json!({}))
            .await
            .unwrap();
        assert_eq!(menu["items"][0]["id"], tray_menu::ACTION_HIDE_WINDOW);

        // Reverse callback from daemon to UI.
        let hub_cb = hub.clone();
        let cb_task = tokio::spawn(async move {
            hub_cb
                .call_ui_callback(
                    "project.review",
                    json!({ "tool": "apply" }),
                    false,
                    Duration::from_secs(5),
                )
                .await
        });
        let incoming = tokio::time::timeout(Duration::from_secs(2), async {
            loop {
                match ui_events.recv().await {
                    Some(IpcMessage::Callback { id, method, params }) => {
                        assert_eq!(method, "project.review");
                        assert_eq!(params["tool"], "apply");
                        ui_client
                            .reply_callback(id, Some(json!({ "approved": true })), None)
                            .await
                            .unwrap();
                        break;
                    }
                    Some(_) => continue,
                    None => panic!("event stream closed unexpectedly"),
                }
            }
        })
        .await;
        incoming.unwrap();
        assert_eq!(cb_task.await.unwrap().unwrap()["approved"], true);

        ui_client
            .request("ui.set_visible", json!({"visible": false}))
            .await
            .unwrap();
        assert!(hub.state.read().await.ui.is_some());
        let hidden_menu = ui_client
            .request("tray.menu_state", json!({}))
            .await
            .unwrap();
        assert_eq!(hidden_menu["items"][0]["id"], tray_menu::ACTION_SHOW_WINDOW);

        let _ = ui_client.request("daemon.shutdown", json!({})).await;
        let _ = server_task.await;
        paths.cleanup_runtime_files();
    }

    #[tokio::test]
    async fn ipc_manages_mcp_commands_and_project_scopes_end_to_end() {
        use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

        let temp = tempfile::tempdir().unwrap();
        let paths = DaemonPaths::in_directory(temp.path().join("ipc_mcp")).unwrap();
        let _lock = paths.acquire_lock().unwrap();
        let token = paths.write_auth_token().unwrap();
        let (tx, rx) = oneshot::channel();
        let hub = DaemonHub::new(tx);
        let server_task = start_listener(hub.clone(), paths.clone(), token.clone(), rx)
            .await
            .unwrap();

        let (client, _rx, _) = hub.open_local_ui_session().await;
        client.request("ui.attach", json!({})).await.unwrap();

        let proj = SyncedCodeProject {
            id: "proj_0123456789abcdefg".into(),
            name: "demo".into(),
            host_id: "h1".into(),
            address: "dev@127.0.0.1".into(),
            selector: "demo-repo".into(),
            access: "view".into(),
            writable: false,
            run: false,
            ..Default::default()
        };
        let sync_res = client
            .request(
                "projects.sync",
                json!({ "enabled": true, "projects": [proj] }),
            )
            .await
            .unwrap();
        assert_eq!(sync_res["enabled"], true);

        let open = |project_id: Option<&str>, ipc_token: &str| {
            let hello = IpcMessage::McpHello {
                version: IPC_PROTOCOL_VERSION,
                token: ipc_token.to_owned(),
                project_id: project_id.map(str::to_owned),
            };
            let endpoint = paths.endpoint.clone();
            async move {
                let mut stream = open_stream(&endpoint).await.unwrap();
                write_frame(&mut stream, &hello).await.unwrap();
                matches!(
                    read_frame(&mut stream).await,
                    Ok(Some(IpcMessage::McpReady))
                )
                .then(|| BufReader::new(stream))
            }
        };
        let project_id = Some("proj_0123456789abcdefg");
        assert!(
            open(None, &token).await.is_none(),
            "No workspace snapshot yet"
        );
        client
            .request(
                "sync.snapshot",
                json!({"settings":{
                    "experimentalRemoteCode":true,"codeProjects":[proj],
                    "mcpConfig":{"accessMode":"readOnly"}
                }}),
            )
            .await
            .unwrap();
        assert!(open(None, "invalid-ipc").await.is_none());
        assert!(open(Some(""), &token).await.is_none());
        assert!(open(Some("aaaaaaaaaaaaaaaaaaaaaa"), &token).await.is_none());
        let mut ops = open(None, &token).await.unwrap();
        let mut project = open(project_id, &token).await.unwrap();
        for (stream, name) in [(&mut ops, "pagashell"), (&mut project, "pagacode_proj_012")] {
            stream
                .write_all(b"{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\"}\n")
                .await
                .unwrap();
            let mut response = String::new();
            stream.read_line(&mut response).await.unwrap();
            let response: Value = serde_json::from_str(&response).unwrap();
            assert_eq!(response["result"]["serverInfo"]["name"], name);
        }
        let menu = client.request("tray.menu_state", json!({})).await.unwrap();
        assert!(!menu.to_string().to_lowercase().contains("mcp"));
        client
            .request("mcp.set_access_mode", json!({"accessMode":"fullAccess"}))
            .await
            .unwrap();
        let mut line = String::new();
        tokio::time::timeout(Duration::from_secs(2), ops.read_line(&mut line))
            .await
            .unwrap()
            .unwrap();
        assert!(line.contains("notifications/tools/list_changed"));
        drop(ops);
        line.clear();
        project
            .write_all(b"{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\"}\n")
            .await
            .unwrap();
        project.read_line(&mut line).await.unwrap();
        assert!(line.contains("project_status"));
        assert!(!line.contains("list_hosts"));
        client
            .request("projects.disconnect", json!({"projectId":project_id}))
            .await
            .unwrap();
        assert_eq!(
            tokio::time::timeout(Duration::from_secs(2), project.read_line(&mut line))
                .await
                .unwrap()
                .unwrap(),
            0
        );

        // Sync forward and x11 configs & inspect status and rendered tray menu.
        client
            .request(
                "sync.snapshot",
                json!({
                    "hosts": [{
                        "id": "h-fwd",
                        "name": "Prod Bastion",
                        "hostname": "10.0.0.5",
                        "port": 22,
                        "username": "ops",
                        "serviceType": "ssh",
                        "gatewayType": "ssh"
                    }],
                    "gateways": [{
                        "id": "gw-proxy",
                        "name": "Edge HK",
                        "hostname": "hk.example.com",
                        "port": 22,
                        "username": "ops",
                        "isGateway": true,
                        "serviceType": "ssh",
                        "gatewayType": "ssh"
                    }],
                }),
            )
            .await
            .unwrap();
        let fwd_status = client
            .request(
                "forward.sync_config",
                json!({
                    "schemaVersion": 2,
                    "services": [{
                        "hostId": "h-fwd",
                        "ports": [{ "localPort": 15432, "targetPort": 5432 }]
                    }]
                }),
            )
            .await
            .unwrap();
        assert!(fwd_status["runtimes"].is_object());
        let x11_status = client
            .request("x11.sync_config", json!({ "serviceIds": ["h-fwd"] }))
            .await
            .unwrap();
        assert_eq!(x11_status["serviceIds"], json!(["h-fwd"]));
        let proxy_status = client
            .request(
                "proxy.sync_config",
                json!({
                    "schemaVersion": 3,
                    "mode": "rule",
                    "httpEnabled": true,
                    "httpPort": 18080,
                    "gateways": [{
                        "gatewayId": "gw-proxy",
                        "enabled": true,
                        "rules": [{ "type": "domainSuffix", "value": "internal.example" }]
                    }]
                }),
            )
            .await
            .unwrap();
        assert_eq!(proxy_status["phase"], "stopped");
        let proxy_status_2 = client.request("proxy.status", json!({})).await.unwrap();
        assert_eq!(proxy_status_2["config"]["httpPort"], 18080);
        let menu = client.request("tray.menu_state", json!({})).await.unwrap();
        let serialized_menu = menu.to_string();
        assert!(serialized_menu.contains("Prod Bastion (:15432)"));
        assert!(serialized_menu.contains("Prod Bastion"));
        assert!(serialized_menu.contains("Edge HK"));

        let _ = client.request("daemon.shutdown", json!({})).await;
        let _ = server_task.await;
        paths.cleanup_runtime_files();
    }

    #[tokio::test]
    async fn ipc_ignores_legacy_mcp_port_and_does_not_publish_tray_state() {
        let (tx, _shutdown) = oneshot::channel();
        let hub = DaemonHub::new(tx);

        let (client, _rx, _) = hub.open_local_ui_session().await;
        client.request("ui.attach", json!({})).await.unwrap();
        client
            .request(
                "sync.snapshot",
                json!({
                    "settings": {
                        "languageCode": "en_US",
                        "mcpConfig": {
                            "enabled": false,
                            "port": 48123,
                            "accessMode": "fullAccess"
                        }
                    }
                }),
            )
            .await
            .unwrap();

        let status = client.request("daemon.status", json!({})).await.unwrap();
        assert!(!status["services"]
            .to_string()
            .to_lowercase()
            .contains("mcp"));

        let mcp_status = client.request("mcp.status", json!({})).await.unwrap();
        assert_eq!(mcp_status["accessMode"], "readOnly");
        let status = client
            .request("mcp.set_access_mode", json!({"accessMode":"invalid"}))
            .await
            .unwrap();
        assert_eq!(status["accessMode"], "readOnly");

        let menu = client.request("tray.menu_state", json!({})).await.unwrap();
        assert!(!menu.to_string().to_lowercase().contains("mcp"));

        let _ = client.request("daemon.shutdown", json!({})).await;
    }

    #[tokio::test]
    async fn ui_detach_and_set_visible_guard_against_stale_sessions() {
        let (tx, _shutdown) = oneshot::channel();
        let hub = DaemonHub::new(tx);

        let (ui1, _rx1, _) = hub.open_local_ui_session().await;
        ui1.request("sync.secrets", json!({ "entries": { "startup": "ready" } }))
            .await
            .unwrap();
        ui1.request(
            "sync.snapshot",
            json!({ "uiSessions": [{
            "id": "s-old", "title": "old", "kind": "terminal", "phase": "ready"
        }] }),
        )
        .await
        .unwrap();
        ui1.request("ui.attach", json!({})).await.unwrap();
        assert!(hub.state.read().await.secrets.contains("startup"));
        assert_eq!(hub.state.read().await.ui_sessions[0].id, "s-old");

        let (ui2, mut rx2, _) = hub.open_local_ui_session().await;
        let attached = ui2.request("ui.attach", json!({})).await.unwrap();
        assert_eq!(attached["uiDelta"], true);
        assert!(hub.state.read().await.ui_sessions.is_empty());
        ui2.request(
            "sync.ui_sessions",
            json!({ "sessions": [{ "id": "s-new", "title": "srv", "kind": "terminal", "phase": "ready" }] }),
        )
        .await
        .unwrap();

        hub.state.write().await.settings.experimental_remote_code = true;
        ui2.request("sync.ui_delta", json!({"activeSessionId":"s-new"}))
            .await
            .unwrap();
        ui2.request(
            "sync.ui_delta",
            json!({"preferences":{
                "languageCode": "en_US",
                "minimizeToTrayOnClose": true,
                "savingMinimizeToTrayOnClose": false
            }}),
        )
        .await
        .unwrap();
        {
            let state = hub.state.read().await;
            assert!(state.ui_sessions[0].active);
            assert!(state.settings.experimental_remote_code);
            assert!(state.settings.minimize_to_tray_on_close);
            assert_eq!(state.settings.language_code, "en_US");
        }
        assert!(ui2
            .request("sync.ui_delta", json!({"activeSessionId":123}))
            .await
            .is_err());
        assert!(ui2
            .request(
                "sync.ui_delta",
                json!({"preferences":{"experimentalRemoteCode":false}})
            )
            .await
            .is_err());
        assert_eq!(
            ui1.request("sync.ui_delta", json!({"activeSessionId":null}))
                .await
                .unwrap()["ok"],
            false
        );
        assert!(hub.state.read().await.ui_sessions[0].active);
        ui2.request("sync.ui_delta", json!({"activeSessionId":null}))
            .await
            .unwrap();
        assert!(!hub.state.read().await.ui_sessions[0].active);

        // A stale UI disconnecting or hiding must not affect the current UI.
        let hub_cb = hub.clone();
        let cb_task = tokio::spawn(async move {
            hub_cb
                .call_ui_callback("ui.mcp_ops_call", json!({}), false, Duration::from_secs(5))
                .await
        });
        let cb_msg = tokio::time::timeout(Duration::from_secs(2), async {
            loop {
                match rx2.recv().await {
                    Some(IpcMessage::Callback { id, .. }) => break id,
                    Some(_) => continue,
                    None => panic!("ui2 closed unexpectedly"),
                }
            }
        })
        .await
        .unwrap();

        ui1.reply_callback(cb_msg, Some(json!({ "ok": false })), None)
            .await
            .unwrap();
        assert!(ui1
            .request("sync.snapshot", json!({"uiSessions": []}))
            .await
            .is_err());
        assert!(ui1
            .request("sync.secrets", json!({"entries": {"old-ref": "stale"}}))
            .await
            .is_err());
        assert!(!hub.state.read().await.secrets.contains("old-ref"));
        ui1.request("sync.ui_sessions", json!({ "sessions": [] }))
            .await
            .unwrap();
        ui1.request("ui.set_visible", json!({ "visible": false }))
            .await
            .unwrap();
        ui1.close().await;
        assert!(!cb_task.is_finished());

        {
            let st = hub.state.read().await;
            assert!(st.ui.is_some());
            assert!(st.ui_visible());
            assert_eq!(st.ui_sessions.len(), 1);
            assert_eq!(st.ui_sessions[0].id, "s-new");
        }

        ui2.reply_callback(cb_msg, Some(json!({ "ok": true })), None)
            .await
            .unwrap();
        assert_eq!(cb_task.await.unwrap().unwrap()["ok"], true);

        ui2.close().await;
        assert!(hub.state.read().await.ui.is_none());
        assert!(hub.state.read().await.ui_sessions.is_empty());
        hub.shutdown_services().await.unwrap();
    }

    #[tokio::test]
    async fn local_ui_session_deduplicates_tray_state_validates_delta_and_closes_cleanly() {
        let (tx, _shutdown) = oneshot::channel();
        let hub = DaemonHub::new(tx);
        let (session, mut incoming, hello) = hub.open_local_ui_session().await;
        assert_eq!(hello, hello_ok(false));

        let attached: Value = serde_json::from_str(
            &session
                .request_json(
                    "ui.attach",
                    r#"{"trayUpdates":true}"#,
                    Duration::from_secs(5),
                )
                .await
                .unwrap(),
        )
        .unwrap();
        assert_eq!(attached["attached"], true);
        assert_eq!(attached["uiDelta"], true);
        // Drain initial tray.state emitted by ui.attach.
        let Some(IpcMessage::Event { event, .. }) = incoming.recv().await else {
            panic!("missing initial tray state");
        };
        assert_eq!(event, "tray.state");

        // Snapshot updates forward/x11/proxy/projects/mcp and must emit tray.state only once.
        let snapshot = json!({
            "settings": {
                "languageCode": "zh_CN",
                "experimentalRemoteCode": true,
                "portForwardConfig": {
                    "schemaVersion": 2,
                    "services": [{
                        "hostId": "h1",
                        "ports": [{ "localPort": 15432, "targetPort": 5432 }]
                    }]
                },
                "x11ServiceIds": ["h1"],
                "mcpConfig": { "accessMode": "fullAccess" },
                "codeProjects": []
            },
            "hosts": [{
                "id": "h1",
                "name": "App",
                "hostname": "10.0.0.1",
                "port": 22,
                "username": "ops"
            }],
            "uiSessions": [{
                "id": "s1",
                "title": "App",
                "kind": "terminal",
                "phase": "ready"
            }]
        });
        session
            .request_json(
                "sync.snapshot",
                &snapshot.to_string(),
                Duration::from_secs(5),
            )
            .await
            .unwrap();
        let mut tray_updates = 0usize;
        while let Ok(msg) = incoming.try_recv() {
            if matches!(msg, IpcMessage::Event { ref event, .. } if event == "tray.state") {
                tray_updates += 1;
            }
        }
        assert_eq!(tray_updates, 1);

        // Typed sync.ui_delta handles focus, explicit null, preferences, and rejects invalid IDs.
        session
            .request_json(
                "sync.ui_delta",
                r#"{"activeSessionId":"s1"}"#,
                Duration::from_secs(5),
            )
            .await
            .unwrap();
        assert!(hub.state.read().await.ui_sessions[0].active);
        session
            .request_json(
                "sync.ui_delta",
                r#"{"activeSessionId":null}"#,
                Duration::from_secs(5),
            )
            .await
            .unwrap();
        assert!(!hub.state.read().await.ui_sessions[0].active);
        session
            .request_json(
                "sync.ui_delta",
                r#"{"preferences":{"languageCode":"en_US","minimizeToTrayOnClose":true,"savingMinimizeToTrayOnClose":false}}"#,
                Duration::from_secs(5),
            )
            .await
            .unwrap();
        assert_eq!(hub.state.read().await.settings.language_code, "en_US");
        assert!(session
            .request_json(
                "sync.ui_delta",
                r#"{"activeSessionId":123}"#,
                Duration::from_secs(5),
            )
            .await
            .unwrap_err()
            .to_string()
            .starts_with("invalid_params:"));

        // Oversize requests fail before dispatching.
        let oversize = format!(r#"{{"x":"{}"}}"#, "a".repeat(MAX_IPC_FRAME_BYTES));
        assert!(session
            .request_json("daemon.ping", &oversize, Duration::from_secs(5))
            .await
            .unwrap_err()
            .to_string()
            .starts_with("frame_too_large:"));
        assert_eq!(
            session.request("daemon.ping", json!({})).await.unwrap()["uiAttached"],
            true
        );

        // Reverse callback round-trip works without duplex framing.
        let hub_cb = hub.clone();
        let cb_task = tokio::spawn(async move {
            hub_cb
                .call_ui_callback(
                    "project.review",
                    json!({ "ok": true }),
                    false,
                    Duration::from_secs(5),
                )
                .await
        });
        let cb_id = tokio::time::timeout(Duration::from_secs(2), async {
            loop {
                if let Some(IpcMessage::Callback { id, method, .. }) = incoming.recv().await {
                    assert_eq!(method, "project.review");
                    return id;
                }
            }
        })
        .await
        .unwrap();
        session
            .reply_callback(cb_id, Some(json!({ "approved": true })), None)
            .await
            .unwrap();
        assert_eq!(cb_task.await.unwrap().unwrap()["approved"], true);

        // Closing detaches the UI and rejects subsequent calls.
        session.close().await;
        assert!(hub.state.read().await.ui.is_none());
        assert!(session
            .request_json("daemon.ping", "{}", Duration::from_secs(5))
            .await
            .unwrap_err()
            .to_string()
            .starts_with("daemon_disconnected:"));
    }
}
