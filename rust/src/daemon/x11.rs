//! Daemon-owned background SSH X11 forwarding tunnels and tray summary.
use std::{
    collections::{HashMap, HashSet},
    sync::{Arc, Weak},
    time::Duration,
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
    forward::{HostKeyFailurePayload, HostKeyRecordPayload},
    ipc_server::DaemonHub,
    ssh_connect::{
        build_connect_chain_from_override, build_connect_chain_from_state, connect_chain,
        ConnectChainRequest, ConnectError, ConnectedChain, HostKeyConfirmFn, HostKeyPolicy,
        OverrideConnectChain,
    },
    state::{DaemonState, SyncedKnownHost, SyncedUiSession, X11TrayEntry},
};

const MAX_LISTED_SERVICES: usize = 10;
const HOST_KEY_REVIEW_TIMEOUT: Duration = Duration::from_secs(120);
const SECRET_RESOLVE_TIMEOUT: Duration = Duration::from_secs(10);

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
    pub host_key_failure: Option<HostKeyFailurePayload>,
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
    status: String,
    display: Option<String>,
    error: Option<String>,
    host_key_failure: Option<HostKeyFailurePayload>,
    active: bool,
    stopping: bool,
    session_id: Option<u32>,
    cancel: CancellationToken,
}

impl X11TunnelRuntime {
    fn to_snapshot(&self, host_id: &str) -> X11TunnelSnapshot {
        X11TunnelSnapshot {
            host_id: host_id.to_owned(),
            status: self.status.clone(),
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

    pub(crate) async fn sync_config(&self, service_ids: Vec<String>) {
        let mut seen = HashSet::new();
        let deduped: Vec<String> = service_ids
            .into_iter()
            .filter(|id| !id.trim().is_empty() && seen.insert(id.clone()))
            .collect();
        let changed = {
            let mut inner = self.inner.write().await;
            if inner.service_ids == deduped {
                false
            } else {
                inner.service_ids = deduped;
                true
            }
        };
        if changed {
            self.refresh_tray_and_emit().await;
        } else {
            // Host names and UI sessions can change without changing X11 config.
            self.refresh_tray_summary().await;
        }
    }

    pub(crate) async fn sync_from_snapshot(&self, hub: &DaemonHub, service_ids: Vec<String>) {
        let mut seen = HashSet::new();
        let deduped: Vec<String> = service_ids
            .into_iter()
            .filter(|id| !id.trim().is_empty() && seen.insert(id.clone()))
            .collect();
        let changed = {
            let mut inner = self.inner.write().await;
            if inner.service_ids == deduped {
                false
            } else {
                inner.service_ids = deduped;
                true
            }
        };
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
            let host = state
                .hosts
                .get(host_id)
                .ok_or_else(|| "所选服务已不存在".to_owned())?;
            if !host.supports_ssh_channels() {
                return Err(if host.mosh_enabled {
                    "Mosh 模式不支持端口转发、X11 转发和文件传输。"
                } else {
                    "远程桌面服务不支持 SSH 文件传输或端口转发"
                }
                .into());
            }
            if let Some(ref ov) = override_chain {
                if ov.target.host_id != host_id {
                    return Err("服务配置已变更，请重新连接".into());
                }
            }
        }

        let probe_status = self.backend.probe().await;
        if probe_status != SshX11Status::Ready {
            {
                let mut inner = self.inner.write().await;
                inner.generation_seq += 1;
                let gen = inner.generation_seq;
                inner.tunnels.insert(
                    host_id.to_owned(),
                    X11TunnelRuntime {
                        generation: gen,
                        status: x11_status_to_wire(probe_status).to_owned(),
                        display: None,
                        error: None,
                        host_key_failure: None,
                        active: false,
                        stopping: false,
                        session_id: None,
                        cancel: CancellationToken::new(),
                    },
                );
            }
            self.refresh_tray_and_emit().await;
            return Ok(self.status_snapshot().await);
        }

        let cancel = CancellationToken::new();
        let gen = {
            let mut inner = self.inner.write().await;
            if hub.is_shutting_down() {
                return Err("本地服务正在退出".into());
            }
            if inner.tunnels.get(host_id).is_some_and(|rt| rt.active) {
                return Ok(Self::snapshot(&inner));
            }
            inner.generation_seq += 1;
            let gen = inner.generation_seq;
            inner.tunnels.insert(
                host_id.to_owned(),
                X11TunnelRuntime {
                    generation: gen,
                    status: "requesting".into(),
                    display: None,
                    error: None,
                    host_key_failure: None,
                    active: true,
                    stopping: false,
                    session_id: None,
                    cancel: cancel.clone(),
                },
            );
            gen
        };
        self.refresh_tray_and_emit().await;

        let mut chain_res = {
            let state = hub.state.read().await;
            if let Some(ov) = override_chain.clone() {
                build_connect_chain_from_override(&state, ov)
            } else {
                build_connect_chain_from_state(&state, host_id, false).map(|(req, _)| req)
            }
        };

        if override_chain.is_none() {
            if let Err(ConnectError::Other {
                code: "ssh_credentials_unavailable" | "ssh_gateway_unavailable",
                ..
            }) = &chain_res
            {
                let ui_attached = hub.state.read().await.ui_attached;
                if ui_attached && !cancel.is_cancelled() {
                    let _ = hub
                        .call_ui_callback(
                            "ui.resolve_host_secrets",
                            json!({ "hostId": host_id }),
                            false,
                            SECRET_RESOLVE_TIMEOUT,
                        )
                        .await;
                    let state = hub.state.read().await;
                    chain_res =
                        build_connect_chain_from_state(&state, host_id, false).map(|(req, _)| req);
                }
            }
        }

        let request = match chain_res {
            Ok(req) => req,
            Err(err) => {
                self.fail_if_current(host_id, gen, "unavailable", Some(err.message()), None)
                    .await;
                return Err(err.message());
            }
        };

        let policy = if allow_host_key_prompt {
            let hub_cb = hub.clone();
            let hid = host_id.to_owned();
            let confirm: HostKeyConfirmFn = Arc::new(move |prompt| {
                let hub_inner = hub_cb.clone();
                let hid_inner = hid.clone();
                Box::pin(async move {
                    match hub_inner
                        .call_ui_callback(
                            "ui.x11_host_key_review",
                            json!({
                                "hostId": hid_inner,
                                "endpointHostId": prompt.host_id,
                                "hostname": prompt.hostname,
                                "port": prompt.port,
                                "keyType": prompt.key_type,
                                "fingerprint": prompt.fingerprint,
                            }),
                            false,
                            HOST_KEY_REVIEW_TIMEOUT,
                        )
                        .await
                    {
                        Ok(val) => Ok(val.get("approved") == Some(&Value::Bool(true))),
                        Err(_) => Ok(false),
                    }
                })
            });
            HostKeyPolicy::Interactive(confirm)
        } else {
            HostKeyPolicy::StrictTrustedOnly
        };

        let timeout_dur = if allow_host_key_prompt {
            HOST_KEY_REVIEW_TIMEOUT
        } else {
            Duration::from_secs(35)
        };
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
                let (status_str, msg, key_failure, ret_err) = match err {
                    ConnectError::HostKeyChanged {
                        prompt,
                        expected_key_type,
                        expected_fingerprint,
                    } => {
                        let failure = HostKeyFailurePayload {
                            presented: HostKeyRecordPayload {
                                protocol: "ssh".into(),
                                hostname: prompt.hostname.clone(),
                                port: prompt.port,
                                key_type: prompt.key_type.clone(),
                                fingerprint: prompt.fingerprint.clone(),
                            },
                            trusted: Some(HostKeyRecordPayload {
                                protocol: "ssh".into(),
                                hostname: prompt.hostname,
                                port: prompt.port,
                                key_type: expected_key_type,
                                fingerprint: expected_fingerprint,
                            }),
                        };
                        let m = "主机指纹已变化，请确认服务器身份后再连接".to_owned();
                        (
                            "unavailable",
                            m,
                            Some(failure),
                            "ssh_host_key_changed".to_owned(),
                        )
                    }
                    ConnectError::HostKeyUntrusted(_) => {
                        let m = "主机指纹未受信任，请先核验主机身份".to_owned();
                        ("unavailable", m, None, "ssh_host_key_untrusted".to_owned())
                    }
                    other => {
                        let m = other.message();
                        ("unavailable", m.clone(), None, m)
                    }
                };
                self.fail_if_current(host_id, gen, status_str, Some(msg), key_failure)
                    .await;
                return Err(ret_err);
            }
            Ok(Ok(c)) => c,
        };

        if !connected.newly_trusted.is_empty() {
            let mut state = hub.state.write().await;
            for rec in connected.newly_trusted {
                state.record_known_host(SyncedKnownHost {
                    protocol: rec.protocol,
                    hostname: rec.hostname,
                    port: rec.port,
                    key_type: rec.key_type,
                    fingerprint: rec.fingerprint,
                });
            }
        }

        let session_id = connected.session_id;
        {
            let mut inner = self.inner.write().await;
            let still_valid = inner
                .tunnels
                .get(host_id)
                .is_some_and(|rt| rt.generation == gen && !cancel.is_cancelled());
            if !still_valid {
                drop(inner);
                self.backend.disconnect(session_id).await;
                return Err("已取消 X11 转发启动".into());
            }
            if let Some(rt) = inner.tunnels.get_mut(host_id) {
                rt.session_id = Some(session_id);
            }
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

        match self
            .backend
            .start_x11(session_id, on_status, on_closed)
            .await
        {
            Ok(Some(display_opt)) => {
                {
                    let mut inner = self.inner.write().await;
                    if let Some(rt) = inner.tunnels.get_mut(host_id) {
                        if rt.generation == gen && !rt.stopping {
                            if rt.status == "requesting" {
                                rt.status = "ready".into();
                            }
                            rt.display = display_opt;
                            rt.active = true;
                        }
                    }
                }
                self.refresh_tray_and_emit().await;
                Ok(self.status_snapshot().await)
            }
            Ok(None) => {
                {
                    let mut inner = self.inner.write().await;
                    if let Some(rt) = inner.tunnels.get_mut(host_id) {
                        if rt.generation == gen && !rt.stopping {
                            rt.active = false;
                            rt.display = None;
                            rt.session_id = None;
                            if rt.status == "requesting" || rt.status == "ready" {
                                rt.status = "unavailable".into();
                            }
                        }
                    }
                }
                self.backend.disconnect(session_id).await;
                self.refresh_tray_and_emit().await;
                Ok(self.status_snapshot().await)
            }
            Err(err) => {
                let msg = format!("无法启动 X11 转发：{err}");
                self.fail_if_current(host_id, gen, "unavailable", Some(msg.clone()), None)
                    .await;
                self.backend.disconnect(session_id).await;
                Err(msg)
            }
        }
    }

    pub(crate) async fn stop(&self, host_id: &str) -> Value {
        let session_id = {
            let mut inner = self.inner.write().await;
            let Some(mut rt) = inner.tunnels.remove(host_id) else {
                return Self::snapshot(&inner);
            };
            rt.stopping = true;
            rt.cancel.cancel();
            inner.generation_seq += 1;
            rt.session_id.take()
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
            .is_some_and(|rt| rt.active && is_x11_forwarding_wire(&rt.status))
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
        let mut disconnect_after = false;
        let mut changed = false;
        let mut keep_going = true;

        {
            let mut inner = self.inner.write().await;
            let Some(rt) = inner.tunnels.get_mut(host_id) else {
                return false;
            };
            if rt.generation != gen || rt.stopping {
                return false;
            }
            match ev {
                X11RuntimeEvent::Status(st) => {
                    let wire = x11_status_to_wire(st).to_owned();
                    let next_active = matches!(st, SshX11Status::Ready | SshX11Status::Interrupted);
                    if rt.status != wire || rt.active != next_active {
                        rt.status = wire;
                        rt.active = next_active;
                        changed = true;
                    }
                }
                X11RuntimeEvent::Closed => {
                    rt.active = false;
                    rt.display = None;
                    rt.session_id = None;
                    if rt.error.is_none() {
                        rt.error = Some("SSH 会话已关闭".into());
                    }
                    if rt.status == "ready" || rt.status == "requesting" {
                        rt.status = "interrupted".into();
                    }
                    disconnect_after = true;
                    changed = true;
                    keep_going = false;
                }
            }
        }

        if disconnect_after {
            self.backend.disconnect(session_id).await;
        }
        if changed {
            self.refresh_tray_and_emit().await;
        }
        keep_going
    }

    async fn fail_if_current(
        &self,
        host_id: &str,
        gen: u64,
        status: &str,
        error: Option<String>,
        host_key_failure: Option<HostKeyFailurePayload>,
    ) {
        {
            let mut inner = self.inner.write().await;
            let Some(rt) = inner.tunnels.get_mut(host_id) else {
                return;
            };
            if rt.generation != gen || rt.stopping {
                return;
            }
            rt.status = status.to_owned();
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

    let mut ordered_ids: Vec<String> = Vec::new();
    let mut seen: HashSet<String> = HashSet::new();
    for id in &inner.service_ids {
        if seen.insert(id.clone()) {
            ordered_ids.push(id.clone());
        }
    }
    for (hid, rt) in &inner.tunnels {
        if rt.active && seen.insert(hid.clone()) {
            ordered_ids.push(hid.clone());
        }
    }
    for (hid, s) in &ui_by_host {
        if (s.x11_active || s.is_x11_forwarding) && seen.insert((*hid).to_owned()) {
            ordered_ids.push((*hid).to_owned());
        }
    }

    let lang = &state.settings.language_code;
    let mut resolved: Vec<(&str, &str)> = Vec::new();
    for id in &ordered_ids {
        let daemon_rt = inner.tunnels.get(id.as_str());
        let ui_sess = ui_by_host.get(id.as_str()).copied();
        if let Some(s) = ui_sess {
            if s.x11_active || s.is_x11_forwarding {
                let name = state
                    .hosts
                    .get(id.as_str())
                    .map(|h| h.name.as_str())
                    .unwrap_or(s.title.as_str());
                resolved.push((id.as_str(), name));
                continue;
            }
        }
        if let Some(rt) = daemon_rt {
            if rt.active {
                if let Some(h) = state.hosts.get(id.as_str()) {
                    resolved.push((id.as_str(), h.name.as_str()));
                    continue;
                }
            }
        }
        if let Some(h) = state.hosts.get(id.as_str()) {
            if h.supports_ssh_channels() {
                resolved.push((id.as_str(), h.name.as_str()));
            }
        }
    }

    let mut running = 0usize;
    let mut busy = false;
    let mut interrupted = false;
    let mut has_terminals = false;

    for (hid, _) in &resolved {
        let ui = ui_by_host.get(hid).copied();
        let d = inner.tunnels.get(*hid);
        if let Some(s) = ui {
            has_terminals = true;
            if s.is_x11_forwarding {
                running += 1;
                if s.x11_status.as_deref() == Some("interrupted") {
                    interrupted = true;
                }
            } else if s.x11_active {
                busy = true;
            }
        } else if let Some(rt) = d {
            has_terminals = true;
            if rt.active && is_x11_forwarding_wire(&rt.status) {
                running += 1;
                if rt.status == "interrupted" {
                    interrupted = true;
                }
            } else if rt.active && rt.status == "requesting" {
                busy = true;
            }
        }
    }

    let total = resolved.len();
    let overflow = total.saturating_sub(MAX_LISTED_SERVICES);
    let entries = resolved
        .into_iter()
        .take(MAX_LISTED_SERVICES)
        .map(|(hid, name)| {
            if let Some(s) = ui_by_host.get(hid).copied() {
                let suffix = if s.phase == "failed" {
                    Some(tr_lang(lang, "失败", "失敗", "Failed"))
                } else {
                    match s.x11_status.as_deref() {
                        Some("requesting") => Some(tr_lang(lang, "连接中", "連線中", "Connecting")),
                        Some("interrupted") => Some(tr_lang(
                            lang,
                            "本机连接中断",
                            "本機連線中斷",
                            "Display interrupted",
                        )),
                        None | Some("ready") => None,
                        Some(_) => Some(tr_lang(lang, "失败", "失敗", "Failed")),
                    }
                };
                let label = match suffix {
                    Some(suf) => format!("{name} · {suf}"),
                    None => name.to_owned(),
                };
                return X11TrayEntry {
                    id: if s.x11_active {
                        s.id.clone()
                    } else {
                        hid.to_owned()
                    },
                    label,
                    is_stop: s.x11_active,
                    checked: s.is_x11_forwarding,
                    enabled: true,
                };
            }
            if let Some(rt) = inner.tunnels.get(hid) {
                let suffix = match rt.status.as_str() {
                    "requesting" => Some(tr_lang(lang, "连接中", "連線中", "Connecting")),
                    "interrupted" => Some(tr_lang(
                        lang,
                        "本机连接中断",
                        "本機連線中斷",
                        "Display interrupted",
                    )),
                    "ready" => None,
                    _ => Some(tr_lang(lang, "失败", "失敗", "Failed")),
                };
                let label = match suffix {
                    Some(suf) => format!("{name} · {suf}"),
                    None => name.to_owned(),
                };
                return X11TrayEntry {
                    id: hid.to_owned(),
                    label,
                    is_stop: rt.active,
                    checked: rt.active && is_x11_forwarding_wire(&rt.status),
                    enabled: true,
                };
            }
            X11TrayEntry {
                id: hid.to_owned(),
                label: name.to_owned(),
                is_stop: false,
                checked: false,
                enabled: true,
            }
        })
        .collect();

    (running, busy, interrupted, has_terminals, entries, overflow)
}

fn tr_lang<'a>(code: &str, zh_cn: &'a str, zh_tw: &'a str, en: &'a str) -> &'a str {
    let lower = code.trim().to_ascii_lowercase();
    if lower.starts_with("en") {
        en
    } else if lower.contains("tw") || lower.contains("hant") || lower.contains("hk") {
        zh_tw
    } else {
        zh_cn
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::daemon::state::{SyncedHost, SyncedSettings};
    use tokio::sync::{oneshot, Mutex};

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
