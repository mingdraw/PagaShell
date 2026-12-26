//! Service requests and callbacks within the app, plus the local MCP endpoint.
use std::{
    collections::{HashMap, HashSet, VecDeque},
    sync::{
        atomic::{AtomicBool, AtomicU64, Ordering},
        Arc, Mutex as StdMutex, Weak,
    },
    time::Duration,
};

use anyhow::{anyhow, bail, Context, Result};
use serde::Deserialize;
use serde_json::{json, value::RawValue, Value};
use subtle::ConstantTimeEq;
use tokio::{
    io::{AsyncRead, AsyncWrite},
    sync::{mpsc, oneshot, Mutex, Notify, RwLock},
};
use tokio_util::sync::CancellationToken;

use super::{
    forward::{
        HostKeyRecordPayload, PortForwardManager, SyncedForwardPort, SyncedGlobalPortForwardConfig,
    },
    ipc_client::HelloMetadata,
    mcp_ops::OpsMcpManager,
    paths::DaemonPaths,
    projects::ProjectsManager,
    protocol::{
        read_frame, read_packet, write_frame, ClientRole, IpcError, IpcMessage,
        IPC_PROTOCOL_VERSION, MAX_IPC_FRAME_BYTES,
    },
    proxy::{
        map_proxy_ipc_error, DynamicProxyManager, SyncedGlobalDynamicProxyConfig, SyncedProxyRule,
    },
    ssh_connect::OverrideConnectChain,
    state::{DaemonSnapshot, DaemonState, SyncedCodeProject, SyncedUiSession, TrayPreferences},
    tray_menu::{self, TrayMenuState},
    x11::X11Manager,
};

const HELLO_TIMEOUT: Duration = Duration::from_secs(5);
const UI_WAKE_TIMEOUT: Duration = Duration::from_secs(15);

/// After the handshake clients only send requests and callback replies.
/// Keep request parameters raw until the method selects the target type.
#[derive(Deserialize)]
struct ClientPacket {
    #[serde(rename = "type")]
    kind: String,
    id: u64,
    method: Option<String>,
    params: Option<Box<RawValue>>,
    result: Option<Value>,
    error: Option<IpcError>,
}

struct ActiveUiConnection {
    conn_id: u64,
    tx: mpsc::Sender<IpcMessage>,
    callbacks: Arc<UiCallbacks>,
    tray_updates: bool,
}

type UiReply = oneshot::Sender<Result<Value, IpcError>>;
type UiCallbacks = StdMutex<HashMap<u64, UiReply>>;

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

/// Direct in-process UI session bypassing duplex framing and duplicate JSON passes.
pub(crate) struct LocalUiSession {
    hub: Arc<DaemonHub>,
    conn_id: u64,
    tx: mpsc::Sender<IpcMessage>,
    conn_cancel: CancellationToken,
    ui_lifecycle_lock: Mutex<()>,
    closed: AtomicBool,
}

impl LocalUiSession {
    pub(crate) async fn request_json(
        &self,
        method: &str,
        raw_params: &str,
        timeout: Duration,
    ) -> Result<String> {
        if self.closed.load(Ordering::Acquire) {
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
            if self.closed.load(Ordering::Acquire) || self.conn_cancel.is_cancelled() {
                bail!("daemon_disconnected:本地服务连接已断开");
            }
            tokio::select! {
                biased;
                _ = self.conn_cancel.cancelled() => bail!("daemon_disconnected:本地服务连接已断开"),
                res = self.hub.handle_request(
                    self.conn_id,
                    ClientRole::Ui,
                    &self.tx,
                    &self.conn_cancel,
                    method,
                    raw_params,
                ) => res.map_err(|err| anyhow!("{}:{}", err.code, err.message)),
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
        if self.closed.load(Ordering::Acquire) {
            bail!("daemon_disconnected:本地服务连接已关闭");
        }
        self.hub
            .handle_callback_reply(self.conn_id, id, result, error)
            .await;
        Ok(())
    }

    pub(crate) async fn close(&self) {
        if self.closed.swap(true, Ordering::AcqRel) {
            return;
        }
        self.conn_cancel.cancel();
        let _ui_lifecycle = self.ui_lifecycle_lock.lock().await;
        self.hub.detach_ui(self.conn_id).await;
    }
}

pub(crate) struct DaemonHub {
    pub state: RwLock<DaemonState>,
    last_tray: Mutex<Option<(u64, TrayMenuState)>>,
    pub ops_mcp: Arc<OpsMcpManager>,
    // An unlocked UI supplies the first settings snapshot. Starting a
    // command alone must never initialize or unlock a workspace.
    workspace_ready: AtomicBool,
    shutting_down: AtomicBool,
    pub projects: Arc<ProjectsManager>,
    pub forward: Arc<PortForwardManager>,
    pub x11: Arc<X11Manager>,
    pub proxy: Arc<DynamicProxyManager>,
    next_conn_id: AtomicU64,
    next_callback_id: AtomicU64,
    ui_conn: Mutex<Option<ActiveUiConnection>>,
    pending_ui_commands: Mutex<VecDeque<Value>>,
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
                last_tray: Mutex::new(None),
                ops_mcp,
                workspace_ready: AtomicBool::new(false),
                shutting_down: AtomicBool::new(false),
                projects,
                forward,
                x11,
                proxy,
                next_conn_id: AtomicU64::new(1),
                next_callback_id: AtomicU64::new(1),
                ui_conn: Mutex::new(None),
                pending_ui_commands: Mutex::new(VecDeque::new()),
                ui_attached_notify: Notify::new(),
                shutdown_tx: Mutex::new(Some(shutdown_tx)),
            }
        })
    }

    pub(crate) async fn open_local_ui_session(
        self: &Arc<Self>,
    ) -> (
        Arc<LocalUiSession>,
        mpsc::Receiver<IpcMessage>,
        HelloMetadata,
    ) {
        let conn_id = self.next_conn_id.fetch_add(1, Ordering::Relaxed);
        let ui_already_attached = self.ui_conn.lock().await.is_some();
        if ui_already_attached {
            self.send_event_to_ui("ui.focus", json!({})).await;
        }
        let (tx, rx) = mpsc::channel::<IpcMessage>(128);
        let session = Arc::new(LocalUiSession {
            hub: self.clone(),
            conn_id,
            tx,
            conn_cancel: CancellationToken::new(),
            ui_lifecycle_lock: Mutex::new(()),
            closed: AtomicBool::new(false),
        });
        let hello = HelloMetadata {
            pid: std::process::id(),
            version: IPC_PROTOCOL_VERSION,
            ui_already_attached,
        };
        (session, rx, hello)
    }

    pub(crate) async fn refresh_tray(&self) {
        // Only the attached Flutter window owns a tray. Send its initial menu
        // once per connection and suppress identical subsequent updates.
        let mut last = self.last_tray.lock().await;
        let (id, tx) = {
            let ui = self.ui_conn.lock().await;
            let Some(ui) = ui.as_ref().filter(|ui| ui.tray_updates) else {
                return;
            };
            (ui.conn_id, ui.tx.clone())
        };
        let menu = {
            let guard = self.state.read().await;
            tray_menu::build_tray_menu(&guard)
        };
        if last
            .as_ref()
            .is_some_and(|(old_id, old)| *old_id == id && old == &menu)
        {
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
            *last = Some((id, menu));
        }
    }

    pub(crate) async fn send_event_to_ui(&self, event: &str, data: Value) {
        let sender = {
            let guard = self.ui_conn.lock().await;
            guard.as_ref().map(|c| c.tx.clone())
        };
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
        self.ui_conn.lock().await.take();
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

    pub(crate) async fn call_ui_callback(
        &self,
        method: &str,
        params: Value,
        wake_ui: bool,
        timeout: Duration,
    ) -> Result<Value, IpcError> {
        let id = self.next_callback_id.fetch_add(1, Ordering::Relaxed);
        let (reply_tx, mut reply_rx) = oneshot::channel();
        let (tx, _pending) = self.register_ui_callback(wake_ui, id, reply_tx).await?;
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
            if let Some(ui) = self.ui_conn.lock().await.as_ref() {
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
                if self.ui_conn.lock().await.is_some() {
                    self.send_event_to_ui(
                        "ui.command",
                        json!({ "action": tray_menu::ACTION_STOP_ALL_X11 }),
                    )
                    .await;
                }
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
                if self.ui_conn.lock().await.is_some() {
                    self.send_event_to_ui(
                        "ui.command",
                        json!({ "action": tray_menu::ACTION_STOP_ALL_PROXIES }),
                    )
                    .await;
                }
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
        let guard = self.ui_conn.lock().await;
        let Some(tx) = guard.as_ref().map(|ui| ui.tx.clone()) else {
            // Publish the command before attach_ui can drain the queue.
            let mut queue = self.pending_ui_commands.lock().await;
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
        conn_id: u64,
        tx: mpsc::Sender<IpcMessage>,
        conn_cancel: &CancellationToken,
        tray_updates: bool,
    ) -> Result<Value, IpcError> {
        {
            let mut ui_guard = self.ui_conn.lock().await;
            if conn_cancel.is_cancelled() || self.is_shutting_down() {
                return Err(IpcError::new("ui_unavailable", "UI 连接已关闭"));
            }
            let mut guard = self.state.write().await;
            if ui_guard.as_ref().is_none_or(|ui| ui.conn_id != conn_id) {
                if ui_guard.is_some() {
                    guard.ui_sessions.clear();
                }
                *ui_guard = Some(ActiveUiConnection {
                    conn_id,
                    tx: tx.clone(),
                    callbacks: Arc::default(),
                    tray_updates,
                });
            }
            guard.ui_attached = true;
            guard.ui_visible = true;
            drop(guard);
        }
        self.ui_attached_notify.notify_waiters();
        self.refresh_tray().await;

        let queued: Vec<Value> = self.pending_ui_commands.lock().await.drain(..).collect();
        for cmd in &queued {
            let _ = tx
                .send(IpcMessage::Event {
                    event: "ui.command".to_owned(),
                    data: cmd.clone(),
                })
                .await;
        }
        Ok(json!({ "attached": true, "queuedCommands": queued, "uiDelta": true }))
    }

    async fn detach_ui(&self, conn_id: u64) {
        {
            let mut ui_guard = self.ui_conn.lock().await;
            if ui_guard.as_ref().is_none_or(|c| c.conn_id != conn_id) {
                return;
            }
            *ui_guard = None;
            let mut guard = self.state.write().await;
            guard.ui_attached = false;
            guard.ui_visible = false;
            guard.ui_sessions.clear();
            drop(guard);
        }
        self.proxy.on_snapshot_updated().await;
        self.x11.refresh_tray_summary().await;
        self.refresh_tray().await;
    }

    // Startup sends the initial snapshot and secrets before ui.attach. Once
    // attached, only that connection may replace the synchronized state.
    async fn sync_state(
        &self,
        conn_id: u64,
        conn_cancel: &CancellationToken,
    ) -> Result<tokio::sync::RwLockWriteGuard<'_, DaemonState>, IpcError> {
        let ui = self.ui_conn.lock().await;
        if ui.as_ref().is_some_and(|c| c.conn_id != conn_id)
            || conn_cancel.is_cancelled()
            || self.is_shutting_down()
        {
            return Err(IpcError::new("ui_unavailable", "UI 连接已失效"));
        }
        Ok(self.state.write().await)
    }

    async fn handle_sync_request(
        &self,
        conn_id: u64,
        conn_cancel: &CancellationToken,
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
                self.sync_state(conn_id, conn_cancel)
                    .await?
                    .apply_snapshot(snapshot);
                let mcp_mode = resolve_mcp_access_mode(mcp_cfg.as_ref());
                self.ops_mcp
                    .apply_snapshot_settings(rc_enabled, mcp_mode)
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
                self.proxy.on_snapshot_updated_for_snapshot(self).await;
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
                    let ui = self.ui_conn.lock().await;
                    if conn_cancel.is_cancelled()
                        || ui.as_ref().is_none_or(|c| c.conn_id != conn_id)
                    {
                        return Ok(json!({ "ok": false }));
                    }
                    let mut state = self.state.write().await;
                    if let Some(id) = active.as_ref() {
                        let target = id.as_deref();
                        for session in &mut state.ui_sessions {
                            session.active = session.id.as_str() == target.unwrap_or_default()
                                && target.is_some();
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
                    let ui = self.ui_conn.lock().await;
                    if ui.as_ref().is_none_or(|c| c.conn_id != conn_id) {
                        return Ok(json!({ "ok": false }));
                    }
                    let mut guard = self.state.write().await;
                    guard.ui_sessions = sessions;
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
                    let mut guard = self.sync_state(conn_id, conn_cancel).await?;
                    guard.secrets.apply_updates(entries);
                    guard.secrets.len()
                };
                Ok(json!({ "count": count }))
            }
            _ => Err(IpcError::new("method_not_found", "未知同步方法")),
        }
    }

    async fn handle_request(
        &self,
        conn_id: u64,
        role: ClientRole,
        tx: &mpsc::Sender<IpcMessage>,
        conn_cancel: &CancellationToken,
        method: &str,
        raw: &str,
    ) -> Result<Value, IpcError> {
        if self.is_shutting_down() {
            return Err(IpcError::new("daemon_stopped", "本地服务正在退出"));
        }
        if method.starts_with("sync.") {
            return self
                .handle_sync_request(conn_id, conn_cancel, method, raw)
                .await;
        }
        let params: Value = serde_json::from_str(raw)
            .map_err(|_| IpcError::new("invalid_params", "无效的 IPC 请求参数"))?;
        match method {
            "daemon.ping" => {
                let guard = self.state.read().await;
                Ok(json!({
                    "pid": std::process::id(),
                    "version": IPC_PROTOCOL_VERSION,
                    "uiAttached": guard.ui_attached,
                    "uiVisible": guard.ui_visible,
                }))
            }
            "daemon.status" => {
                let guard = self.state.read().await;
                Ok(json!({
                    "pid": std::process::id(),
                    "version": IPC_PROTOCOL_VERSION,
                    "uiAttached": guard.ui_attached,
                    "uiVisible": guard.ui_visible,
                    "hostCount": guard.hosts.len(),
                    "gatewayCount": guard.gateways.len(),
                    "identityCount": guard.identities.len(),
                    "knownHostCount": guard.known_hosts.len(),
                    "uiSessionCount": guard.ui_sessions.len(),
                    "secretCount": guard.secrets.len(),
                    "services": guard.services,
                }))
            }
            "daemon.shutdown" => self.shutdown_services().await,
            "ui.attach" => {
                if role != ClientRole::Ui {
                    return Err(IpcError::new("forbidden", "仅 UI 客户端可执行 ui.attach"));
                }
                let tray_updates = params.get("trayUpdates") == Some(&Value::Bool(true));
                self.attach_ui(conn_id, tx.clone(), conn_cancel, tray_updates)
                    .await
            }
            "ui.set_visible" => {
                if role != ClientRole::Ui {
                    return Err(IpcError::new(
                        "forbidden",
                        "仅 UI 客户端可执行 ui.set_visible",
                    ));
                }
                let visible = params
                    .get("visible")
                    .and_then(Value::as_bool)
                    .ok_or_else(|| IpcError::new("invalid_params", "缺少 visible 布尔值"))?;
                let is_active_ui = {
                    let ui_guard = self.ui_conn.lock().await;
                    if ui_guard.as_ref().is_some_and(|c| c.conn_id == conn_id) {
                        self.state.write().await.ui_visible = visible;
                        true
                    } else {
                        false
                    }
                };
                if is_active_ui {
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
            "mcp.set_access_mode" => {
                let mode = params
                    .get("accessMode")
                    .and_then(Value::as_str)
                    .ok_or_else(|| IpcError::new("invalid_params", "缺少 accessMode"))?
                    .to_owned();
                Ok(self.ops_mcp.set_access_mode(mode).await)
            }
            "mcp.set_remote_code_enabled" => {
                let enabled = params
                    .get("enabled")
                    .and_then(Value::as_bool)
                    .ok_or_else(|| IpcError::new("invalid_params", "缺少 enabled"))?;
                Ok(self.ops_mcp.set_remote_code_enabled(enabled).await)
            }
            "mcp.clear_audit" => Ok(self.ops_mcp.clear_audit().await),
            "mcp.status" => Ok(self.ops_mcp.status_snapshot().await),
            "projects.sync" => {
                let enabled = params
                    .get("enabled")
                    .and_then(Value::as_bool)
                    .ok_or_else(|| IpcError::new("invalid_params", "缺少 enabled"))?;
                let projects: Vec<SyncedCodeProject> = serde_json::from_value(
                    params
                        .get("projects")
                        .cloned()
                        .unwrap_or_else(|| Value::Array(Vec::new())),
                )
                .map_err(|e| IpcError::new("invalid_params", format!("无效项目列表: {e}")))?;
                self.projects.sync(enabled, projects).await;
                Ok(self.projects.status_snapshot().await)
            }
            "projects.status" => Ok(self.projects.status_snapshot().await),
            "projects.connect" => {
                let project_id = params
                    .get("projectId")
                    .and_then(Value::as_str)
                    .ok_or_else(|| IpcError::new("invalid_params", "缺少 projectId"))?;
                let allow_trust = params
                    .get("allowTrustPrompt")
                    .and_then(Value::as_bool)
                    .unwrap_or(false);
                self.projects
                    .connect(project_id, allow_trust)
                    .await
                    .map_err(|code| IpcError::new(code.clone(), code))
            }
            "projects.disconnect" => {
                let project_id = params
                    .get("projectId")
                    .and_then(Value::as_str)
                    .ok_or_else(|| IpcError::new("invalid_params", "缺少 projectId"))?;
                self.projects.disconnect(project_id).await;
                Ok(self.projects.status_snapshot().await)
            }
            "projects.call" => {
                let project_id = params
                    .get("projectId")
                    .and_then(Value::as_str)
                    .ok_or_else(|| IpcError::new("invalid_params", "缺少 projectId"))?;
                let tool = params
                    .get("tool")
                    .and_then(Value::as_str)
                    .ok_or_else(|| IpcError::new("invalid_params", "缺少 tool"))?;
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
                let project_id = params
                    .get("projectId")
                    .and_then(Value::as_str)
                    .ok_or_else(|| IpcError::new("invalid_params", "缺少 projectId"))?;
                let caller = params
                    .get("caller")
                    .and_then(Value::as_str)
                    .unwrap_or("desktop");
                self.projects.cancel_approval(project_id, caller).await;
                Ok(json!({ "ok": true }))
            }
            "forward.sync_config" => {
                let config: SyncedGlobalPortForwardConfig = serde_json::from_value(params)
                    .map_err(|e| {
                        IpcError::new("invalid_params", format!("无效端口转发配置: {e}"))
                    })?;
                self.forward.sync_config(config).await;
                Ok(self.forward.status_snapshot().await)
            }
            "forward.status" => Ok(self.forward.status_snapshot().await),
            "forward.start" => {
                let host_id = params
                    .get("hostId")
                    .and_then(Value::as_str)
                    .ok_or_else(|| IpcError::new("invalid_params", "缺少 hostId"))?;
                let ports: Option<Vec<SyncedForwardPort>> = match params.get("ports") {
                    None | Some(Value::Null) => None,
                    Some(v) => Some(serde_json::from_value(v.clone()).map_err(|e| {
                        IpcError::new("invalid_params", format!("无效端口映射: {e}"))
                    })?),
                };
                let allow_prompt = params
                    .get("allowHostKeyPrompt")
                    .and_then(Value::as_bool)
                    .unwrap_or(false);
                let override_chain: Option<OverrideConnectChain> = match params.get("overrideChain")
                {
                    None | Some(Value::Null) => None,
                    Some(v) => Some(serde_json::from_value(v.clone()).map_err(|e| {
                        IpcError::new("invalid_params", format!("无效连接链参数: {e}"))
                    })?),
                };
                self.forward
                    .start(
                        host_id,
                        ports,
                        allow_prompt,
                        override_chain,
                        params.get("commandId").and_then(Value::as_u64),
                    )
                    .await
                    .map_err(map_forward_ipc_error)
            }
            "forward.stop" => {
                let host_id = params
                    .get("hostId")
                    .and_then(Value::as_str)
                    .ok_or_else(|| IpcError::new("invalid_params", "缺少 hostId"))?;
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
                let host_id = params
                    .get("hostId")
                    .and_then(Value::as_str)
                    .ok_or_else(|| IpcError::new("invalid_params", "缺少 hostId"))?;
                let trusted: Option<HostKeyRecordPayload> = match params.get("trusted") {
                    None | Some(Value::Null) => None,
                    Some(v) => Some(serde_json::from_value(v.clone()).map_err(|e| {
                        IpcError::new("invalid_params", format!("无效主机指纹参数: {e}"))
                    })?),
                };
                Ok(self.forward.clear_host_key_failure(host_id, trusted).await)
            }
            "x11.sync_config" => {
                let service_ids: Vec<String> = serde_json::from_value(
                    params
                        .get("serviceIds")
                        .cloned()
                        .unwrap_or_else(|| Value::Array(Vec::new())),
                )
                .map_err(|e| IpcError::new("invalid_params", format!("无效 X11 服务列表: {e}")))?;
                self.x11.sync_config(service_ids).await;
                Ok(self.x11.status_snapshot().await)
            }
            "x11.probe" => Ok(self.x11.probe().await),
            "x11.status" => Ok(self.x11.status_snapshot().await),
            "x11.start" => {
                let host_id = params
                    .get("hostId")
                    .and_then(Value::as_str)
                    .ok_or_else(|| IpcError::new("invalid_params", "缺少 hostId"))?;
                let allow_prompt = params
                    .get("allowHostKeyPrompt")
                    .and_then(Value::as_bool)
                    .unwrap_or(false);
                let override_chain: Option<OverrideConnectChain> = match params.get("overrideChain")
                {
                    None | Some(Value::Null) => None,
                    Some(v) => Some(serde_json::from_value(v.clone()).map_err(|e| {
                        IpcError::new("invalid_params", format!("无效连接链参数: {e}"))
                    })?),
                };
                self.x11
                    .start(host_id, allow_prompt, override_chain)
                    .await
                    .map_err(map_x11_ipc_error)
            }
            "x11.stop" => {
                let host_id = params
                    .get("hostId")
                    .and_then(Value::as_str)
                    .ok_or_else(|| IpcError::new("invalid_params", "缺少 hostId"))?;
                Ok(self.x11.stop(host_id).await)
            }
            "x11.stop_all" => Ok(self.x11.stop_all().await),
            "x11.clear_host_key_failure" => {
                let host_id = params
                    .get("hostId")
                    .and_then(Value::as_str)
                    .ok_or_else(|| IpcError::new("invalid_params", "缺少 hostId"))?;
                let trusted: Option<HostKeyRecordPayload> = match params.get("trusted") {
                    None | Some(Value::Null) => None,
                    Some(v) => Some(serde_json::from_value(v.clone()).map_err(|e| {
                        IpcError::new("invalid_params", format!("无效主机指纹参数: {e}"))
                    })?),
                };
                Ok(self.x11.clear_host_key_failure(host_id, trusted).await)
            }
            "proxy.sync_config" => {
                let raw_cfg = params.get("config").cloned().unwrap_or(params);
                let cfg: SyncedGlobalDynamicProxyConfig =
                    serde_json::from_value(raw_cfg).map_err(|e| {
                        IpcError::new("invalid_params", format!("无效动态代理配置: {e}"))
                    })?;
                self.proxy
                    .sync_config(cfg)
                    .await
                    .map_err(map_proxy_ipc_error)
            }
            "proxy.status" => Ok(self.proxy.status_snapshot().await),
            "proxy.start" => {
                let config_override: Option<SyncedGlobalDynamicProxyConfig> =
                    match params.get("config") {
                        None | Some(Value::Null) => None,
                        Some(v) => Some(serde_json::from_value(v.clone()).map_err(|e| {
                            IpcError::new("invalid_params", format!("无效动态代理配置: {e}"))
                        })?),
                    };
                let allow_prompt = params
                    .get("allowHostKeyPrompt")
                    .or_else(|| params.get("allowPrompt"))
                    .and_then(Value::as_bool)
                    .unwrap_or(false);
                let override_chains: HashMap<String, OverrideConnectChain> =
                    match params.get("overrideChains") {
                        None | Some(Value::Null) => HashMap::new(),
                        Some(v) => serde_json::from_value(v.clone()).map_err(|e| {
                            IpcError::new("invalid_params", format!("无效网关链路参数: {e}"))
                        })?,
                    };
                let failed_gateways: HashSet<String> = match params.get("failedGateways") {
                    None | Some(Value::Null) => HashSet::new(),
                    Some(v) => serde_json::from_value(v.clone()).map_err(|e| {
                        IpcError::new("invalid_params", format!("无效失败网关参数: {e}"))
                    })?,
                };
                self.proxy
                    .start(
                        config_override,
                        allow_prompt,
                        override_chains,
                        failed_gateways,
                    )
                    .await
                    .map_err(map_proxy_ipc_error)
            }
            "proxy.cancel_start" => {
                self.proxy.cancel_start().await;
                Ok(json!({ "ok": true }))
            }
            "proxy.stop" => self.proxy.stop().await.map_err(map_proxy_ipc_error),
            "proxy.set_routing_mode" => {
                let mode = params
                    .get("mode")
                    .and_then(Value::as_str)
                    .ok_or_else(|| IpcError::new("invalid_params", "缺少 mode"))?;
                let global_gateway_id = params
                    .get("globalGatewayId")
                    .and_then(Value::as_str)
                    .map(ToOwned::to_owned);
                let allow_prompt = params
                    .get("allowHostKeyPrompt")
                    .or_else(|| params.get("allowPrompt"))
                    .and_then(Value::as_bool)
                    .unwrap_or(false);
                let override_chains: HashMap<String, OverrideConnectChain> =
                    match params.get("overrideChains") {
                        None | Some(Value::Null) => HashMap::new(),
                        Some(v) => serde_json::from_value(v.clone()).map_err(|e| {
                            IpcError::new("invalid_params", format!("无效网关链路参数: {e}"))
                        })?,
                    };
                self.proxy
                    .set_routing_mode(mode, global_gateway_id, allow_prompt, override_chains)
                    .await
                    .map_err(map_proxy_ipc_error)
            }
            "proxy.add_gateway" => {
                let gateway_id = params
                    .get("gatewayId")
                    .and_then(Value::as_str)
                    .ok_or_else(|| IpcError::new("invalid_params", "缺少 gatewayId"))?;
                let insert_at = params
                    .get("insertAt")
                    .and_then(Value::as_u64)
                    .map(|v| v as usize);
                let enabled = params
                    .get("enabled")
                    .and_then(Value::as_bool)
                    .unwrap_or(true);
                let rules: Vec<SyncedProxyRule> = match params.get("rules") {
                    None | Some(Value::Null) => Vec::new(),
                    Some(v) => serde_json::from_value(v.clone()).map_err(|e| {
                        IpcError::new("invalid_params", format!("无效代理规则: {e}"))
                    })?,
                };
                let allow_prompt = params
                    .get("allowHostKeyPrompt")
                    .or_else(|| params.get("allowPrompt"))
                    .and_then(Value::as_bool)
                    .unwrap_or(false);
                let override_chain: Option<OverrideConnectChain> = match params.get("overrideChain")
                {
                    None | Some(Value::Null) => None,
                    Some(v) => Some(serde_json::from_value(v.clone()).map_err(|e| {
                        IpcError::new("invalid_params", format!("无效网关链路参数: {e}"))
                    })?),
                };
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
                    .map_err(map_proxy_ipc_error)
            }
            "proxy.remove_gateway" => {
                let gateway_id = params
                    .get("gatewayId")
                    .and_then(Value::as_str)
                    .ok_or_else(|| IpcError::new("invalid_params", "缺少 gatewayId"))?;
                self.proxy
                    .remove_gateway(gateway_id)
                    .await
                    .map_err(map_proxy_ipc_error)
            }
            "proxy.set_gateway_enabled" => {
                let gateway_id = params
                    .get("gatewayId")
                    .and_then(Value::as_str)
                    .ok_or_else(|| IpcError::new("invalid_params", "缺少 gatewayId"))?;
                let enabled = params
                    .get("enabled")
                    .and_then(Value::as_bool)
                    .ok_or_else(|| IpcError::new("invalid_params", "缺少 enabled"))?;
                let allow_prompt = params
                    .get("allowHostKeyPrompt")
                    .or_else(|| params.get("allowPrompt"))
                    .and_then(Value::as_bool)
                    .unwrap_or(false);
                let override_chain: Option<OverrideConnectChain> = match params.get("overrideChain")
                {
                    None | Some(Value::Null) => None,
                    Some(v) => Some(serde_json::from_value(v.clone()).map_err(|e| {
                        IpcError::new("invalid_params", format!("无效网关链路参数: {e}"))
                    })?),
                };
                self.proxy
                    .set_gateway_enabled(gateway_id, enabled, allow_prompt, override_chain)
                    .await
                    .map_err(map_proxy_ipc_error)
            }
            "proxy.reconnect_gateway" => {
                let gateway_id = params
                    .get("gatewayId")
                    .and_then(Value::as_str)
                    .ok_or_else(|| IpcError::new("invalid_params", "缺少 gatewayId"))?;
                let allow_prompt = params
                    .get("allowHostKeyPrompt")
                    .or_else(|| params.get("allowPrompt"))
                    .and_then(Value::as_bool)
                    .unwrap_or(false);
                let override_chain: Option<OverrideConnectChain> = match params.get("overrideChain")
                {
                    None | Some(Value::Null) => None,
                    Some(v) => Some(serde_json::from_value(v.clone()).map_err(|e| {
                        IpcError::new("invalid_params", format!("无效网关链路参数: {e}"))
                    })?),
                };
                self.proxy
                    .reconnect_gateway(gateway_id, allow_prompt, override_chain)
                    .await
                    .map_err(map_proxy_ipc_error)
            }
            "proxy.set_system_proxy" => {
                let enabled = params
                    .get("enabled")
                    .and_then(Value::as_bool)
                    .ok_or_else(|| IpcError::new("invalid_params", "缺少 enabled"))?;
                self.proxy
                    .set_system_proxy(enabled)
                    .await
                    .map_err(map_proxy_ipc_error)
            }
            "proxy.set_chain_system_proxy" => {
                let enabled = params
                    .get("enabled")
                    .or_else(|| params.get("chain"))
                    .and_then(Value::as_bool)
                    .ok_or_else(|| IpcError::new("invalid_params", "缺少 enabled"))?;
                self.proxy
                    .set_chain_system_proxy(enabled)
                    .await
                    .map_err(map_proxy_ipc_error)
            }
            "proxy.set_tun_enabled" => {
                let enabled = params
                    .get("enabled")
                    .and_then(Value::as_bool)
                    .ok_or_else(|| IpcError::new("invalid_params", "缺少 enabled"))?;
                self.proxy
                    .set_tun_enabled(enabled)
                    .await
                    .map_err(map_proxy_ipc_error)
            }
            "proxy.tun_inspect" => self
                .proxy
                .inspect_tun_installation()
                .await
                .map_err(map_proxy_ipc_error),
            "proxy.tun_install" => {
                let install = params
                    .get("install")
                    .and_then(Value::as_bool)
                    .ok_or_else(|| IpcError::new("invalid_params", "缺少 install"))?;
                self.proxy
                    .change_tun_installation(install)
                    .await
                    .map_err(map_proxy_ipc_error)
            }
            _ => Err(IpcError::new(
                "method_not_found",
                format!("未知方法: {method}"),
            )),
        }
    }

    async fn handle_callback_reply(
        &self,
        conn_id: u64,
        id: u64,
        result: Option<Value>,
        error: Option<IpcError>,
    ) {
        let waiter = self
            .ui_conn
            .lock()
            .await
            .as_ref()
            .filter(|ui| ui.conn_id == conn_id)
            .and_then(|ui| {
                ui.callbacks
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .remove(&id)
            });
        if let Some(tx) = waiter {
            let payload = match error {
                Some(err) => Err(err),
                None => Ok(result.unwrap_or(Value::Null)),
            };
            let _ = tx.send(payload);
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
                            handle_client_stream(hub_clone, Some(token_clone), stream).await;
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
                            handle_client_stream(hub_clone, Some(token_clone), client).await;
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

/// The UI command channel never leaves this process. External endpoints accept
/// only authenticated MCP and an activation handshake from a second launch.
#[cfg(test)]
pub(super) fn open_ui_stream(hub: Arc<DaemonHub>) -> tokio::io::DuplexStream {
    let (ui, services) = tokio::io::duplex(64 * 1024);
    tokio::spawn(handle_client_stream(hub, None, services));
    ui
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

async fn handle_client_stream<S>(hub: Arc<DaemonHub>, external_token: Option<String>, stream: S)
where
    S: AsyncRead + AsyncWrite + Unpin + Send + 'static,
{
    let (mut reader, mut writer) = tokio::io::split(stream);
    let hello = match tokio::time::timeout(HELLO_TIMEOUT, read_frame(&mut reader)).await {
        Ok(Ok(Some(IpcMessage::McpHello {
            version,
            token,
            project_id,
        }))) => {
            if version != IPC_PROTOCOL_VERSION
                || !external_token
                    .as_ref()
                    .is_some_and(|expected| constant_time_eq(&token, expected))
                || !hub.workspace_ready.load(Ordering::Acquire)
                || hub.is_shutting_down()
            {
                return;
            }
            let connection = match &project_id {
                Some(id) => hub.projects.connect_mcp(id).await,
                None => hub.ops_mcp.connect_mcp(),
            };
            // A command connection cannot attach a UI, sync secrets, or send
            // daemon control requests. Only the selected delegate sees stdin.
            if let Some(connection) = connection {
                let _ = connection.serve(reader, writer).await;
                if project_id.is_none() {
                    hub.ops_mcp.release_idle_sessions().await;
                }
            }
            return;
        }
        Ok(Ok(Some(IpcMessage::Hello {
            token,
            role,
            version,
        }))) => (token, role, version),
        _ => return,
    };
    let (token, role, version) = hello;
    if hub.is_shutting_down()
        || version != IPC_PROTOCOL_VERSION
        || external_token
            .as_ref()
            .is_some_and(|expected| !constant_time_eq(&token, expected))
    {
        return;
    }

    if external_token.is_some() {
        if role == ClientRole::Ui {
            hub.send_ui_action(tray_menu::ACTION_SHOW_WINDOW).await;
        }
        let _ = write_frame(
            &mut writer,
            &IpcMessage::HelloOk {
                pid: std::process::id(),
                version: IPC_PROTOCOL_VERSION,
                ui_already_attached: true,
            },
        )
        .await;
        return;
    }

    let conn_id = hub.next_conn_id.fetch_add(1, Ordering::Relaxed);
    let ui_already_attached = hub.ui_conn.lock().await.is_some();
    if write_frame(
        &mut writer,
        &IpcMessage::HelloOk {
            pid: std::process::id(),
            version: IPC_PROTOCOL_VERSION,
            ui_already_attached,
        },
    )
    .await
    .is_err()
    {
        return;
    }
    if role == ClientRole::Ui && ui_already_attached {
        hub.send_event_to_ui("ui.focus", json!({})).await;
    }

    let conn_cancel = CancellationToken::new();
    let conn_ui_lock = Arc::new(Mutex::new(()));
    let (tx, mut rx) = mpsc::channel::<IpcMessage>(128);
    let writer_cancel = conn_cancel.clone();
    let writer_task = tokio::spawn(async move {
        while let Some(msg) = rx.recv().await {
            if write_frame(&mut writer, &msg).await.is_err() {
                break;
            }
        }
        writer_cancel.cancel();
    });

    loop {
        let frame = tokio::select! {
            biased;
            _ = conn_cancel.cancelled() => break,
            result = read_packet::<ClientPacket, _>(&mut reader) => match result {
                Ok(Some(frame)) => frame,
                _ => break,
            }
        };
        let id = frame.id;
        match frame.kind.as_str() {
            "request" => {
                let Some(method) = frame.method else { break };
                let params = frame.params;
                let hub_req = hub.clone();
                let tx_req = tx.clone();
                let cancel_req = conn_cancel.clone();
                let ui_lock_req = conn_ui_lock.clone();
                tokio::spawn(async move {
                    let is_ui_lifecycle = matches!(method.as_str(), "ui.attach" | "ui.set_visible");
                    let _ui_lifecycle = if is_ui_lifecycle {
                        Some(ui_lock_req.lock().await)
                    } else {
                        None
                    };
                    let raw = params.as_deref().map_or("null", RawValue::get);
                    let reply = match hub_req
                        .handle_request(conn_id, role, &tx_req, &cancel_req, &method, raw)
                        .await
                    {
                        Ok(result) => IpcMessage::Response {
                            id,
                            result: Some(result),
                            error: None,
                        },
                        Err(err) => IpcMessage::Response {
                            id,
                            result: None,
                            error: Some(err),
                        },
                    };
                    let _ = tx_req.send(reply).await;
                });
            }
            "callback_reply" => {
                hub.handle_callback_reply(conn_id, id, frame.result, frame.error)
                    .await;
            }
            _ => {}
        }
    }

    conn_cancel.cancel();
    // The active UI and outstanding requests can still own senders. Waiting
    // for rx to close before detaching would leave a dead UI attached forever.
    writer_task.abort();
    let _ui_lifecycle = conn_ui_lock.lock().await;
    hub.detach_ui(conn_id).await;
    drop(tx);
    let _ = writer_task.await;
}

fn constant_time_eq(a: &str, b: &str) -> bool {
    !b.is_empty() && a.len() == b.len() && bool::from(a.as_bytes().ct_eq(b.as_bytes()))
}

fn map_forward_ipc_error(err: String) -> IpcError {
    match err.as_str() {
        "ssh_host_key_changed" => IpcError::new(
            "ssh_host_key_changed",
            "主机指纹已变化，请确认服务器身份后再连接",
        ),
        "ssh_host_key_untrusted" => IpcError::new(
            "ssh_host_key_untrusted",
            "主机指纹未受信任，请先核验主机身份",
        ),
        _ => IpcError::new("forward_error", err),
    }
}

fn map_x11_ipc_error(err: String) -> IpcError {
    match err.as_str() {
        "ssh_host_key_changed" => IpcError::new(
            "ssh_host_key_changed",
            "主机指纹已变化，请确认服务器身份后再连接",
        ),
        "ssh_host_key_untrusted" => IpcError::new(
            "ssh_host_key_untrusted",
            "主机指纹未受信任，请先核验主机身份",
        ),
        _ => IpcError::new("x11_error", err),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::daemon::ipc_client::IpcClient;

    #[tokio::test(start_paused = true)]
    async fn ui_callback_cleanup_covers_cancel_timeout_and_replacement() {
        let (shutdown, _) = oneshot::channel();
        let hub = DaemonHub::new(shutdown);
        let (tx, mut rx) = mpsc::channel(1);
        hub.attach_ui(1, tx, &CancellationToken::new(), false)
            .await
            .unwrap();
        let callback =
            || hub.call_ui_callback("ui.mcp_ops_call", json!({}), false, Duration::from_secs(30));
        let mut cancelled = Box::pin(callback());
        assert!(futures_util::poll!(&mut cancelled).is_pending());
        drop(cancelled);
        {
            let ui = hub.ui_conn.lock().await;
            assert!(ui.as_ref().unwrap().callbacks.lock().unwrap().is_empty());
        }

        // The cancelled callback still occupies the only outbound queue slot.
        assert_eq!(callback().await.unwrap_err().code, "callback_timeout");
        assert!(matches!(rx.recv().await, Some(IpcMessage::Callback { .. })));
        let mut pending = Box::pin(callback());
        assert!(futures_util::poll!(&mut pending).is_pending());
        let (tx2, _rx2) = mpsc::channel(1);
        hub.attach_ui(2, tx2, &CancellationToken::new(), false)
            .await
            .unwrap();
        assert_eq!(pending.await.unwrap_err().code, "ui_unavailable");
    }

    #[tokio::test]
    async fn broken_writer_detaches_ui_even_if_client_keeps_sending() {
        let (shutdown, _) = oneshot::channel();
        let hub = DaemonHub::new(shutdown);
        let (mut client_tx, server_rx) = tokio::io::duplex(4096);
        let (server_tx, mut client_rx) = tokio::io::duplex(4096);
        let server = tokio::spawn(handle_client_stream(
            hub.clone(),
            None,
            tokio::io::join(server_rx, server_tx),
        ));
        write_frame(
            &mut client_tx,
            &IpcMessage::Hello {
                token: "test-token".into(),
                role: ClientRole::Ui,
                version: IPC_PROTOCOL_VERSION,
            },
        )
        .await
        .unwrap();
        assert!(matches!(
            read_frame(&mut client_rx).await.unwrap(),
            Some(IpcMessage::HelloOk { .. })
        ));
        write_frame(
            &mut client_tx,
            &IpcMessage::Request {
                id: 1,
                method: "ui.attach".into(),
                params: json!({}),
            },
        )
        .await
        .unwrap();
        assert!(matches!(
            read_frame(&mut client_rx).await.unwrap(),
            Some(IpcMessage::Response { id: 1, .. })
        ));
        assert!(hub.state.read().await.ui_attached);
        drop(client_rx);
        hub.send_event_to_ui("ui.focus", json!({})).await;
        tokio::time::timeout(Duration::from_secs(2), server)
            .await
            .expect("broken writer did not close the UI")
            .unwrap();
        assert!(!hub.state.read().await.ui_attached);
        drop(client_tx);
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

        let wrong =
            IpcClient::connect_with(&paths.endpoint, &"0".repeat(64), ClientRole::Control).await;
        assert!(wrong.is_err());

        let (ui_client, mut ui_events) = IpcClient::connect_local(&hub, ClientRole::Ui)
            .await
            .unwrap();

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
        let (external, _events) = IpcClient::connect_with(&paths.endpoint, &token, ClientRole::Ui)
            .await
            .unwrap();
        assert!(external.hello_ok.ui_already_attached);
        assert_eq!(external.hello_ok.pid, std::process::id());
        assert!(external
            .request("daemon.shutdown", json!({}))
            .await
            .is_err());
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
        assert!(hub.state.read().await.ui_attached);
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

        let (client, _rx) = IpcClient::connect_local(&hub, ClientRole::Ui)
            .await
            .unwrap();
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
                let mut stream = IpcClient::open_stream(&endpoint).await.unwrap();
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

        let (client, _rx) = IpcClient::connect_local(&hub, ClientRole::Ui)
            .await
            .unwrap();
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
    async fn ui_detach_and_set_visible_guard_against_stale_or_non_ui_conns() {
        let (tx, _shutdown) = oneshot::channel();
        let hub = DaemonHub::new(tx);

        let (ui1, _rx1) = IpcClient::connect_local(&hub, ClientRole::Ui)
            .await
            .unwrap();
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

        let (ctl, _rx_ctl) = IpcClient::connect_local(&hub, ClientRole::Control)
            .await
            .unwrap();
        assert!(ctl
            .request("ui.set_visible", json!({ "visible": false }))
            .await
            .is_err());

        let (ui2, mut rx2) = IpcClient::connect_local(&hub, ClientRole::Ui)
            .await
            .unwrap();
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
        drop(ui1);
        assert!(!cb_task.is_finished());

        {
            let st = hub.state.read().await;
            assert!(st.ui_attached);
            assert!(st.ui_visible);
            assert_eq!(st.ui_sessions.len(), 1);
            assert_eq!(st.ui_sessions[0].id, "s-new");
        }

        ui2.reply_callback(cb_msg, Some(json!({ "ok": true })), None)
            .await
            .unwrap();
        assert_eq!(cb_task.await.unwrap().unwrap()["ok"], true);

        // An unexpected EOF must detach even if the hub still owns the UI sender.
        ui2.close();
        tokio::time::timeout(Duration::from_secs(2), async {
            while hub.state.read().await.ui_attached {
                tokio::task::yield_now().await;
            }
        })
        .await
        .expect("UI remained attached after disconnect");
        assert!(hub.state.read().await.ui_sessions.is_empty());
        let _ = ctl.request("daemon.shutdown", json!({})).await;
    }

    #[tokio::test]
    async fn local_ui_session_deduplicates_tray_state_validates_delta_and_closes_cleanly() {
        let (tx, _shutdown) = oneshot::channel();
        let hub = DaemonHub::new(tx);
        let (session, mut incoming, hello) = hub.open_local_ui_session().await;
        assert_eq!(hello.pid, std::process::id());
        assert!(!hello.ui_already_attached);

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
        assert!(!hub.state.read().await.ui_attached);
        assert!(session
            .request_json("daemon.ping", "{}", Duration::from_secs(5))
            .await
            .unwrap_err()
            .to_string()
            .starts_with("daemon_disconnected:"));
    }
}
