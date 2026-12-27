//! Daemon-owned background SSH X11 forwarding tunnels and tray summary.
use std::{
    collections::{HashMap, HashSet},
    sync::{Arc, Weak},
};

use anyhow::Result;
use futures_util::future::BoxFuture;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use tokio::sync::{mpsc, RwLock};
use tokio_util::sync::CancellationToken;

use crate::{
    api::ssh::{ssh_disconnect, ssh_start_daemon_x11, ssh_stop_x11, SshX11Status},
    ssh_x11,
};

use super::{
    forward::{
        forwarding_failure, validate_forward_host, HostKeyRecordPayload, HostKeyReviewPayload,
    },
    ipc_server::{DaemonHub, SshTarget},
    ssh_connect::{
        build_connect_chain_from_override, connect_chain, ConnectChainRequest, ConnectError,
        ConnectedChain, HostKeyPolicy, OverrideConnectChain,
    },
    state::{DaemonState, SyncedUiSession, X11TrayEntry},
};

const MAX_LISTED_SERVICES: usize = 10;

pub(crate) fn x11_status_to_wire(status: SshX11Status) -> &'static str {
    match status {
        SshX11Status::Ready => "ready",
        SshX11Status::NoDisplay => "noDisplay",
        SshX11Status::InvalidDisplay => "invalidDisplay",
        SshX11Status::NoAuthority => "noAuthority",
        SshX11Status::LocalUnavailable => "localUnavailable",
        SshX11Status::AuthRejected => "authRejected",
        SshX11Status::ServerRejected => "serverRejected",
        SshX11Status::Timeout => "timeout",
        SshX11Status::Unavailable => "unavailable",
        SshX11Status::Interrupted => "interrupted",
    }
}

pub(crate) fn is_x11_forwarding_wire(status: &str) -> bool {
    matches!(status, "ready" | "interrupted")
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub(crate) struct X11TunnelSnapshot {
    pub host_id: String,
    pub status: String,
    pub display: Option<String>,
    pub error: Option<String>,
    pub host_key_failure: Option<HostKeyReviewPayload>,
    pub active: bool,
}

pub(crate) type X11StatusCallback = Arc<dyn Fn(SshX11Status) + Send + Sync>;
pub(crate) type X11ClosedCallback = Box<dyn FnOnce() + Send>;

pub(crate) trait X11Backend: Send + Sync {
    fn probe(&self) -> BoxFuture<'static, SshX11Status>;

    fn connect(
        &self,
        request: ConnectChainRequest,
        policy: HostKeyPolicy,
        cancel: CancellationToken,
    ) -> BoxFuture<'static, std::result::Result<ConnectedChain, ConnectError>>;

    fn start_x11(
        &self,
        session_id: u32,
        on_status: X11StatusCallback,
        on_closed: X11ClosedCallback,
    ) -> BoxFuture<'static, Result<Option<Option<String>>>>;

    fn stop_x11(&self, session_id: u32) -> BoxFuture<'static, ()>;

    fn disconnect(&self, session_id: u32) -> BoxFuture<'static, ()>;
}

pub(crate) struct SshX11Backend;

impl X11Backend for SshX11Backend {
    fn probe(&self) -> BoxFuture<'static, SshX11Status> {
        Box::pin(async move { ssh_x11::probe().await })
    }

    fn connect(
        &self,
        request: ConnectChainRequest,
        policy: HostKeyPolicy,
        cancel: CancellationToken,
    ) -> BoxFuture<'static, std::result::Result<ConnectedChain, ConnectError>> {
        Box::pin(async move { connect_chain(request, policy, &cancel).await })
    }

    fn start_x11(
        &self,
        session_id: u32,
        on_status: X11StatusCallback,
        on_closed: X11ClosedCallback,
    ) -> BoxFuture<'static, Result<Option<Option<String>>>> {
        Box::pin(async move {
            ssh_start_daemon_x11(session_id, move |st| on_status(st), on_closed).await
        })
    }

    fn stop_x11(&self, session_id: u32) -> BoxFuture<'static, ()> {
        Box::pin(async move {
            ssh_stop_x11(session_id).await;
        })
    }

    fn disconnect(&self, session_id: u32) -> BoxFuture<'static, ()> {
        Box::pin(async move {
            let _ = ssh_disconnect(session_id).await;
        })
    }
}

struct X11TunnelRuntime {
    generation: u64,
    status: &'static str,
    display: Option<String>,
    error: Option<String>,
    host_key_failure: Option<HostKeyReviewPayload>,
    active: bool,
    session_id: Option<u32>,
    cancel: CancellationToken,
}

impl X11TunnelRuntime {
    fn deactivate(&mut self, fallback: &'static str) {
        self.active = false;
        self.display = None;
        self.session_id = None;
        if matches!(self.status, "requesting" | "ready") {
            self.status = fallback;
        }
    }

    fn to_snapshot(&self, host_id: &str) -> X11TunnelSnapshot {
        X11TunnelSnapshot {
            host_id: host_id.to_owned(),
            status: self.status.to_owned(),
            display: self.display.clone(),
            error: self.error.clone(),
            host_key_failure: self.host_key_failure.clone(),
            active: self.active,
        }
    }
}

#[derive(Default)]
struct X11Inner {
    service_ids: Vec<String>,
    tunnels: HashMap<String, X11TunnelRuntime>,
    generation_seq: u64,
}

impl X11Inner {
    fn current(&mut self, host_id: &str, generation: u64) -> Option<&mut X11TunnelRuntime> {
        self.tunnels
            .get_mut(host_id)
            .filter(|rt| rt.generation == generation)
    }
}

enum X11RuntimeEvent {
    Status(SshX11Status),
    Closed,
}

pub(crate) struct X11Manager {
    hub: Weak<DaemonHub>,
    backend: Arc<dyn X11Backend>,
    inner: RwLock<X11Inner>,
}

impl X11Manager {
    pub(crate) fn new(hub: Weak<DaemonHub>) -> Arc<Self> {
        Self::with_backend(hub, Arc::new(SshX11Backend))
    }

    pub(crate) fn with_backend(hub: Weak<DaemonHub>, backend: Arc<dyn X11Backend>) -> Arc<Self> {
        Arc::new(Self {
            hub,
            backend,
            inner: RwLock::new(X11Inner::default()),
        })
    }

    async fn replace_services(&self, service_ids: Vec<String>) -> bool {
        let mut seen = HashSet::new();
        let deduped: Vec<String> = service_ids
            .into_iter()
            .filter(|id| !id.trim().is_empty() && seen.insert(id.clone()))
            .collect();
        let mut inner = self.inner.write().await;
        if inner.service_ids == deduped {
            return false;
        }
        inner.service_ids = deduped;
        true
    }

    pub(crate) async fn sync_config(&self, service_ids: Vec<String>) {
        if self.replace_services(service_ids).await {
            self.refresh_tray_and_emit().await;
        } else {
            // Host names and UI sessions can change without changing X11 config.
            self.refresh_tray_summary().await;
        }
    }

    pub(crate) async fn sync_from_snapshot(&self, hub: &DaemonHub, service_ids: Vec<String>) {
        let changed = self.replace_services(service_ids).await;
        self.update_tray_summary(hub).await;
        if changed {
            let snap = self.status_snapshot().await;
            hub.send_event_to_ui("x11.state", snap).await;
        }
    }

    pub(crate) async fn probe(&self) -> Value {
        let status = self.backend.probe().await;
        json!({ "status": x11_status_to_wire(status) })
    }

    pub(crate) async fn status_snapshot(&self) -> Value {
        let inner = self.inner.read().await;
        Self::snapshot(&inner)
    }

    fn snapshot(inner: &X11Inner) -> Value {
        let tunnels: serde_json::Map<String, Value> = inner
            .tunnels
            .iter()
            .filter_map(|(id, rt)| {
                serde_json::to_value(rt.to_snapshot(id))
                    .ok()
                    .map(|v| (id.clone(), v))
            })
            .collect();
        json!({
            "serviceIds": inner.service_ids,
            "tunnels": tunnels,
        })
    }

    pub(crate) async fn start(
        self: &Arc<Self>,
        host_id: &str,
        allow_host_key_prompt: bool,
        override_chain: Option<OverrideConnectChain>,
    ) -> std::result::Result<Value, String> {
        let Some(hub) = self.hub.upgrade() else {
            return Err("本地服务未就绪".into());
        };

        {
            let inner = self.inner.read().await;
            if inner.tunnels.get(host_id).is_some_and(|rt| rt.active) {
                return Ok(Self::snapshot(&inner));
            }
        }

        {
            let state = hub.state.read().await;
            validate_forward_host(&state, host_id, override_chain.as_ref())?;
        }

        let probe_status = self.backend.probe().await;
        let ready = probe_status == SshX11Status::Ready;
        let cancel = CancellationToken::new();
        let gen = {
            let mut inner = self.inner.write().await;
            if ready {
                if hub.is_shutting_down() {
                    return Err("本地服务正在退出".into());
                }
                if inner.tunnels.get(host_id).is_some_and(|rt| rt.active) {
                    return Ok(Self::snapshot(&inner));
                }
            }
            inner.generation_seq += 1;
            let gen = inner.generation_seq;
            inner.tunnels.insert(
                host_id.to_owned(),
                X11TunnelRuntime {
                    generation: gen,
                    status: if ready {
                        "requesting"
                    } else {
                        x11_status_to_wire(probe_status)
                    },
                    display: None,
                    error: None,
                    host_key_failure: None,
                    active: ready,
                    session_id: None,
                    cancel: cancel.clone(),
                },
            );
            gen
        };
        self.refresh_tray_and_emit().await;
        if !ready {
            return Ok(self.status_snapshot().await);
        }

        let target = SshTarget::X11(host_id);
        let chain = match override_chain {
            Some(chain) => build_connect_chain_from_override(&*hub.state.read().await, chain),
            None => hub
                .synced_ssh_chain(target, &cancel)
                .await
                .map(|(request, _)| request),
        };
        let request = match chain {
            Ok(req) => req,
            Err(err) => {
                self.fail_if_current(host_id, gen, "unavailable", Some(err.message()), None)
                    .await;
                return Err(err.message());
            }
        };
        let (policy, timeout_dur) = hub.ssh_policy(allow_host_key_prompt, target);
        let connect_fut = self.backend.connect(request, policy, cancel.clone());
        let connect_out = tokio::select! {
            biased;
            _ = cancel.cancelled() => {
                return Err("已取消 X11 转发启动".into());
            }
            res = tokio::time::timeout(timeout_dur, connect_fut) => res,
        };

        let connected = match connect_out {
            Err(_) => {
                cancel.cancel();
                let msg = "SSH 连接超时，请检查网络或主机状态后重试".to_owned();
                self.fail_if_current(host_id, gen, "timeout", Some(msg.clone()), None)
                    .await;
                return Err(msg);
            }
            Ok(Err(err)) => {
                if cancel.is_cancelled() {
                    return Err("已取消 X11 转发启动".into());
                }
                let (msg, key_failure, ret_err) = forwarding_failure(err);
                self.fail_if_current(host_id, gen, "unavailable", Some(msg), key_failure)
                    .await;
                return Err(ret_err);
            }
            Ok(Ok(c)) => c,
        };

        hub.record_known_hosts(connected.newly_trusted).await;

        let session_id = connected.session_id;
        {
            let mut inner = self.inner.write().await;
            let Some(rt) = inner
                .current(host_id, gen)
                .filter(|_| !cancel.is_cancelled())
            else {
                drop(inner);
                self.backend.disconnect(session_id).await;
                return Err("已取消 X11 转发启动".into());
            };
            rt.session_id = Some(session_id);
        }

        let (ev_tx, mut ev_rx) = mpsc::unbounded_channel::<X11RuntimeEvent>();
        let ev_tx_status = ev_tx.clone();
        let on_status: X11StatusCallback = Arc::new(move |st| {
            let _ = ev_tx_status.send(X11RuntimeEvent::Status(st));
        });
        let on_closed: X11ClosedCallback = Box::new(move || {
            let _ = ev_tx.send(X11RuntimeEvent::Closed);
        });

        let mgr = self.clone();
        let hid = host_id.to_owned();
        tokio::spawn(async move {
            while let Some(ev) = ev_rx.recv().await {
                if !mgr.handle_x11_event(&hid, gen, session_id, ev).await {
                    break;
                }
            }
        });

        let display = match self
            .backend
            .start_x11(session_id, on_status, on_closed)
            .await
        {
            Ok(display) => display,
            Err(err) => {
                let msg = format!("无法启动 X11 转发：{err}");
                self.fail_if_current(host_id, gen, "unavailable", Some(msg.clone()), None)
                    .await;
                self.backend.disconnect(session_id).await;
                return Err(msg);
            }
        };
        // Some(None) is still a live tunnel without a known remote DISPLAY.
        let opened = display.is_some();
        if let Some(rt) = self.inner.write().await.current(host_id, gen) {
            if opened {
                if rt.status == "requesting" {
                    rt.status = "ready";
                }
                rt.display = display.flatten();
                rt.active = true;
            } else {
                rt.deactivate("unavailable");
            }
        }
        if !opened {
            self.backend.disconnect(session_id).await;
        }
        self.refresh_tray_and_emit().await;
        Ok(self.status_snapshot().await)
    }

    pub(crate) async fn stop(&self, host_id: &str) -> Value {
        let session_id = {
            let mut inner = self.inner.write().await;
            let Some(rt) = inner.tunnels.remove(host_id) else {
                return Self::snapshot(&inner);
            };
            rt.cancel.cancel();
            inner.generation_seq += 1;
            rt.session_id
        };

        if let Some(sid) = session_id {
            self.backend.stop_x11(sid).await;
            self.backend.disconnect(sid).await;
        }
        self.refresh_tray_and_emit().await;
        self.status_snapshot().await
    }

    pub(crate) async fn stop_all(&self) -> Value {
        let active_ids: Vec<String> = {
            let inner = self.inner.read().await;
            inner
                .tunnels
                .iter()
                .filter(|(_, rt)| rt.active || rt.session_id.is_some())
                .map(|(id, _)| id.clone())
                .collect()
        };
        for id in active_ids {
            let _ = self.stop(&id).await;
        }
        self.status_snapshot().await
    }

    pub(crate) async fn clear_host_key_failure(
        &self,
        host_id: &str,
        trusted_to_remove: Option<HostKeyRecordPayload>,
    ) -> Value {
        if let Some(rec) = trusted_to_remove {
            if let Some(hub) = self.hub.upgrade() {
                hub.state.write().await.remove_known_host_if_matches(
                    &rec.protocol,
                    &rec.hostname,
                    rec.port,
                    &rec.key_type,
                    &rec.fingerprint,
                );
            }
        }
        {
            let mut inner = self.inner.write().await;
            inner.tunnels.remove(host_id);
        }
        self.refresh_tray_and_emit().await;
        self.status_snapshot().await
    }

    pub(crate) async fn handle_tray_start(self: &Arc<Self>, host_id: &str) -> bool {
        let active = {
            let inner = self.inner.read().await;
            inner.tunnels.get(host_id).is_some_and(|rt| rt.active)
        };
        if active {
            return true;
        }
        if self.backend.probe().await != SshX11Status::Ready {
            return false;
        }
        if self.start(host_id, false, None).await.is_err() {
            return false;
        }
        let inner = self.inner.read().await;
        inner
            .tunnels
            .get(host_id)
            .is_some_and(|rt| rt.active && is_x11_forwarding_wire(rt.status))
    }

    pub(crate) async fn handle_tray_stop(&self, target_id: &str) -> bool {
        let is_daemon = {
            let inner = self.inner.read().await;
            inner
                .tunnels
                .get(target_id)
                .is_some_and(|rt| rt.active || rt.session_id.is_some())
        };
        if !is_daemon {
            return false;
        }
        let _ = self.stop(target_id).await;
        true
    }

    pub(crate) async fn shutdown(&self) {
        let _ = self.stop_all().await;
    }

    async fn handle_x11_event(
        &self,
        host_id: &str,
        gen: u64,
        session_id: u32,
        ev: X11RuntimeEvent,
    ) -> bool {
        let closed = matches!(ev, X11RuntimeEvent::Closed);
        {
            let mut inner = self.inner.write().await;
            let Some(rt) = inner.current(host_id, gen) else {
                return false;
            };
            match ev {
                X11RuntimeEvent::Status(st) => {
                    let wire = x11_status_to_wire(st);
                    let active = is_x11_forwarding_wire(wire);
                    if rt.status == wire && rt.active == active {
                        return true;
                    }
                    rt.status = wire;
                    rt.active = active;
                }
                X11RuntimeEvent::Closed => {
                    rt.deactivate("interrupted");
                    rt.error.get_or_insert_with(|| "SSH 会话已关闭".into());
                }
            }
        }
        if closed {
            self.backend.disconnect(session_id).await;
        }
        self.refresh_tray_and_emit().await;
        !closed
    }

    async fn fail_if_current(
        &self,
        host_id: &str,
        gen: u64,
        status: &'static str,
        error: Option<String>,
        host_key_failure: Option<HostKeyReviewPayload>,
    ) {
        {
            let mut inner = self.inner.write().await;
            let Some(rt) = inner.current(host_id, gen) else {
                return;
            };
            rt.status = status;
            rt.active = false;
            rt.display = None;
            rt.error = error;
            rt.host_key_failure = host_key_failure;
            rt.session_id = None;
        }
        self.refresh_tray_and_emit().await;
    }

    pub(crate) async fn refresh_tray_summary(&self) {
        let Some(hub) = self.hub.upgrade() else {
            return;
        };
        self.update_tray_summary(&hub).await;
        hub.refresh_tray().await;
    }

    pub(crate) async fn update_tray_summary(&self, hub: &DaemonHub) {
        let (running, busy, interrupted, has_terminals, entries, overflow) = {
            let state = hub.state.read().await;
            let inner = self.inner.read().await;
            compute_x11_tray_summary(&state, &inner)
        };
        {
            let mut state = hub.state.write().await;
            state.services.x11_supported = true;
            state.services.x11_running = running;
            state.services.x11_busy = busy;
            state.services.x11_interrupted = interrupted;
            state.services.x11_has_terminals = has_terminals;
            state.services.x11_entries = entries;
            state.services.x11_overflow = overflow;
        }
    }

    async fn refresh_tray_and_emit(&self) {
        self.refresh_tray_summary().await;
        if let Some(hub) = self.hub.upgrade() {
            let snap = self.status_snapshot().await;
            hub.send_event_to_ui("x11.state", snap).await;
        }
    }
}

fn compute_x11_tray_summary(
    state: &DaemonState,
    inner: &X11Inner,
) -> (usize, bool, bool, bool, Vec<X11TrayEntry>, usize) {
    let mut ui_by_host: HashMap<&str, &SyncedUiSession> = HashMap::new();
    for s in &state.ui_sessions {
        if let Some(hid) = s.host_id.as_deref() {
            if s.is_x11_forwarding || s.x11_active || s.x11_status.is_some() {
                ui_by_host.insert(hid, s);
            }
        }
    }

    let ids = inner
        .service_ids
        .iter()
        .map(String::as_str)
        .chain(
            inner
                .tunnels
                .iter()
                .filter(|(_, rt)| rt.active)
                .map(|(id, _)| id.as_str()),
        )
        .chain(
            ui_by_host
                .iter()
                .filter(|(_, s)| s.x11_active || s.is_x11_forwarding)
                .map(|(&id, _)| id),
        );
    let lang = super::tray_menu::Lang::from_code(&state.settings.language_code);
    let mut seen = HashSet::new();
    let mut entries = Vec::new();
    let mut overflow = 0;
    let mut running = 0usize;
    let mut busy = false;
    let mut interrupted = false;
    let mut has_terminals = false;

    for hid in ids.filter(|&id| seen.insert(id)) {
        let ui = ui_by_host.get(hid).copied();
        let tunnel = inner.tunnels.get(hid);
        let host = state.hosts.get(hid);
        let name = if let Some(s) = ui.filter(|s| s.x11_active || s.is_x11_forwarding) {
            host.map_or(s.title.as_str(), |h| h.name.as_str())
        } else if let Some(h) =
            host.filter(|h| h.supports_ssh_channels() || tunnel.is_some_and(|rt| rt.active))
        {
            h.name.as_str()
        } else {
            continue;
        };

        // UI sessions take precedence, even if an older daemon tunnel still exists.
        let (id, is_stop, checked, status) = if let Some(s) = ui {
            has_terminals = true;
            interrupted |= s.is_x11_forwarding && s.x11_status.as_deref() == Some("interrupted");
            busy |= s.x11_active && !s.is_x11_forwarding;
            let id = if s.x11_active { s.id.as_str() } else { hid };
            let status = if s.phase == "failed" {
                Some("failed")
            } else {
                s.x11_status.as_deref()
            };
            (id, s.x11_active, s.is_x11_forwarding, status)
        } else if let Some(rt) = tunnel {
            has_terminals = true;
            let checked = rt.active && is_x11_forwarding_wire(rt.status);
            interrupted |= checked && rt.status == "interrupted";
            busy |= rt.active && rt.status == "requesting";
            (hid, rt.active, checked, Some(rt.status))
        } else {
            (hid, false, false, None)
        };
        running += usize::from(checked);
        if entries.len() == MAX_LISTED_SERVICES {
            overflow += 1;
            continue;
        }
        let suffix = match status {
            None | Some("ready") => None,
            Some("requesting") => Some(lang.tr("连接中", "連線中", "Connecting")),
            Some("interrupted") => {
                Some(lang.tr("本机连接中断", "本機連線中斷", "Display interrupted"))
            }
            Some(_) => Some(lang.tr("失败", "失敗", "Failed")),
        };
        entries.push(X11TrayEntry {
            id: id.to_owned(),
            label: match suffix {
                Some(s) => format!("{name} · {s}"),
                None => name.to_owned(),
            },
            is_stop,
            checked,
            enabled: true,
        });
    }

    (running, busy, interrupted, has_terminals, entries, overflow)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::daemon::state::{SyncedHost, SyncedSettings};
    use std::time::Duration;
    use tokio::sync::{oneshot, Mutex};

    #[test]
    fn tray_deduplicates_services_and_counts_hidden_or_unlisted_ui_sessions() {
        let mut state = DaemonState::default();
        state.settings.language_code = "en-US".into();
        let mut inner = X11Inner::default();
        for i in 0..=MAX_LISTED_SERVICES {
            let id = format!("h{i}");
            inner.service_ids.push(id.clone());
            inner.service_ids.push(id.clone());
            state.ui_sessions.push(SyncedUiSession {
                id: format!("tab-{i}"),
                host_id: Some(id),
                title: format!("Title {i}"),
                x11_active: true,
                is_x11_forwarding: i > 0,
                x11_status: Some(
                    if i == 0 {
                        "requesting"
                    } else if i == MAX_LISTED_SERVICES {
                        "interrupted"
                    } else {
                        "ready"
                    }
                    .into(),
                ),
                ..Default::default()
            });
        }
        // Last UI entry for a host wins. Phase failure takes precedence over status text.
        let mut failed = state.ui_sessions[1].clone();
        failed.phase = "failed".into();
        failed.id = "replacement".into();
        state.ui_sessions.push(failed);
        let (running, busy, interrupted, has_terminals, entries, overflow) =
            compute_x11_tray_summary(&state, &inner);
        assert_eq!(running, MAX_LISTED_SERVICES);
        assert!(busy && interrupted && has_terminals);
        assert_eq!((entries.len(), overflow), (MAX_LISTED_SERVICES, 1));
        assert_eq!(entries[0].label, "Title 0 · Connecting");
        assert!(!entries[0].checked && entries[0].is_stop);
        assert_eq!(entries[1].id, "replacement");
        assert_eq!(entries[1].label, "Title 1 · Failed");
        assert!(entries[1].checked && entries[1].is_stop);
    }

    struct FakeX11Backend {
        probe_status: Mutex<SshX11Status>,
        status_cb: Mutex<Option<X11StatusCallback>>,
        closed_cb: Mutex<Option<X11ClosedCallback>>,
        stopped_sessions: Arc<Mutex<Vec<u32>>>,
        disconnected_sessions: Arc<Mutex<Vec<u32>>>,
    }

    impl FakeX11Backend {
        fn new() -> Arc<Self> {
            Arc::new(Self {
                probe_status: Mutex::new(SshX11Status::Ready),
                status_cb: Mutex::new(None),
                closed_cb: Mutex::new(None),
                stopped_sessions: Arc::new(Mutex::new(Vec::new())),
                disconnected_sessions: Arc::new(Mutex::new(Vec::new())),
            })
        }
    }

    impl X11Backend for FakeX11Backend {
        fn probe(&self) -> BoxFuture<'static, SshX11Status> {
            let st = self
                .probe_status
                .try_lock()
                .map(|g| *g)
                .unwrap_or(SshX11Status::Ready);
            Box::pin(async move { st })
        }

        fn connect(
            &self,
            _request: ConnectChainRequest,
            _policy: HostKeyPolicy,
            _cancel: CancellationToken,
        ) -> BoxFuture<'static, std::result::Result<ConnectedChain, ConnectError>> {
            Box::pin(async move {
                Ok(ConnectedChain {
                    session_id: 880,
                    newly_trusted: Vec::new(),
                })
            })
        }

        fn start_x11(
            &self,
            _session_id: u32,
            on_status: X11StatusCallback,
            on_closed: X11ClosedCallback,
        ) -> BoxFuture<'static, Result<Option<Option<String>>>> {
            if let Ok(mut g) = self.status_cb.try_lock() {
                *g = Some(on_status.clone());
            }
            if let Ok(mut g) = self.closed_cb.try_lock() {
                *g = Some(on_closed);
            }
            Box::pin(async move {
                on_status(SshX11Status::Ready);
                Ok(Some(Some("localhost:10.0".into())))
            })
        }

        fn stop_x11(&self, session_id: u32) -> BoxFuture<'static, ()> {
            let s = self.stopped_sessions.clone();
            Box::pin(async move {
                s.lock().await.push(session_id);
            })
        }

        fn disconnect(&self, session_id: u32) -> BoxFuture<'static, ()> {
            let d = self.disconnected_sessions.clone();
            Box::pin(async move {
                d.lock().await.push(session_id);
            })
        }
    }

    #[tokio::test]
    async fn manages_probe_tunnel_display_interruption_tray_and_shutdown() {
        let (tx, _rx) = oneshot::channel();
        let hub = DaemonHub::new(tx);
        {
            let mut state = hub.state.write().await;
            state.settings = SyncedSettings::default();
            state.hosts.insert(
                "h1".into(),
                SyncedHost {
                    id: "h1".into(),
                    name: "Linux GUI".into(),
                    hostname: "10.0.0.8".into(),
                    port: 22,
                    username: "ops".into(),
                    service_type: "ssh".into(),
                    gateway_type: "ssh".into(),
                    ..SyncedHost::default()
                },
            );
            state
                .secrets
                .apply_updates(HashMap::from([("sec-host-h1".into(), Some("pw".into()))]));
        }

        let backend = FakeX11Backend::new();
        let mgr = X11Manager::with_backend(Arc::downgrade(&hub), backend.clone());
        mgr.sync_config(vec!["h1".into()]).await;

        assert_eq!(mgr.probe().await["status"], "ready");

        // Local display unavailable prevents SSH dial & handle_tray_start returns false.
        *backend.probe_status.lock().await = SshX11Status::NoDisplay;
        assert!(!mgr.handle_tray_start("h1").await);
        let snap = mgr.start("h1", false, None).await.unwrap();
        assert_eq!(snap["tunnels"]["h1"]["status"], "noDisplay");
        assert_eq!(snap["tunnels"]["h1"]["active"], false);

        // Ready display opens tunnel and captures remote DISPLAY.
        *backend.probe_status.lock().await = SshX11Status::Ready;
        let started = mgr.start("h1", false, None).await.unwrap();
        assert_eq!(started["tunnels"]["h1"]["status"], "ready");
        assert_eq!(started["tunnels"]["h1"]["display"], "localhost:10.0");
        assert_eq!(started["tunnels"]["h1"]["active"], true);
        assert_eq!(mgr.start("h1", false, None).await.unwrap(), started);
        assert_eq!(hub.state.read().await.services.x11_running, 1);

        // Local X connection interrupted updates tray state.
        backend.status_cb.lock().await.as_ref().unwrap()(SshX11Status::Interrupted);
        tokio::time::sleep(Duration::from_millis(20)).await;
        assert!(hub.state.read().await.services.x11_interrupted);

        // Tray stop directly stops daemon tunnel.
        let old_generation = mgr.inner.read().await.tunnels["h1"].generation;
        assert!(mgr.handle_tray_stop("h1").await);
        let stopped = tokio::time::timeout(Duration::from_secs(1), mgr.stop("h1"))
            .await
            .expect("stopping an already removed tunnel must not relock its state");
        assert_eq!(stopped["tunnels"], json!({}));
        assert!(!backend.stopped_sessions.lock().await.is_empty());
        assert!(!backend.disconnected_sessions.lock().await.is_empty());
        assert_eq!(hub.state.read().await.services.x11_running, 0);

        // Channel close on remote side transitions tunnel inactive and disconnects.
        assert!(mgr.handle_tray_start("h1").await);
        assert!(
            !mgr.handle_x11_event("h1", old_generation, 880, X11RuntimeEvent::Closed)
                .await
        );
        assert_eq!(mgr.status_snapshot().await["tunnels"]["h1"]["active"], true);
        assert_eq!(backend.disconnected_sessions.lock().await.len(), 1);
        let cb = backend.closed_cb.lock().await.take().unwrap();
        cb();
        tokio::time::sleep(Duration::from_millis(20)).await;
        let after_close = mgr.status_snapshot().await;
        assert_eq!(after_close["tunnels"]["h1"]["active"], false);

        // Tray summary merges UI X11 sessions safely.
        {
            let mut state = hub.state.write().await;
            state.ui_sessions.push(SyncedUiSession {
                id: "tab-ui-1".into(),
                title: "UI GUI".into(),
                host_id: Some("h2".into()),
                is_x11_forwarding: true,
                x11_active: true,
                x11_status: Some("ready".into()),
                ..SyncedUiSession::default()
            });
        }
        mgr.refresh_tray_summary().await;
        assert_eq!(hub.state.read().await.services.x11_running, 1);
        assert!(!mgr.handle_tray_stop("tab-ui-1").await);

        mgr.shutdown().await;
    }
}
