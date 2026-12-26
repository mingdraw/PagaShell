//! Daemon-owned global SSH port forwarding lifecycle, conflict detection, and tray summary.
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

use crate::api::ssh::{
    ssh_disconnect, start_port_forwards, ForwardPortDirection, ForwardPortSpec, PortForwardEvent,
};

use super::{
    ipc_server::DaemonHub,
    ssh_connect::{
        build_connect_chain_from_override, build_connect_chain_from_state, connect_chain,
        ConnectChainRequest, ConnectError, ConnectedChain, HostKeyConfirmFn, HostKeyPolicy,
        OverrideConnectChain,
    },
    state::{DaemonState, ForwardTrayEntry, SyncedKnownHost},
};

const MAX_LISTED_SERVICES: usize = 10;
const HOST_KEY_REVIEW_TIMEOUT: Duration = Duration::from_secs(120);
const SECRET_RESOLVE_TIMEOUT: Duration = Duration::from_secs(10);

fn default_bind_host() -> String {
    "127.0.0.1".into()
}

fn default_target_host() -> String {
    "127.0.0.1".into()
}

fn default_schema_version() -> u32 {
    2
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct SyncedForwardPort {
    pub direction: String,
    pub listen_port: u16,
    pub bind_host: String,
    pub target_host: String,
    pub target_port: u16,
    pub enabled: bool,
    pub note: String,
}

impl<'de> Deserialize<'de> for SyncedForwardPort {
    fn deserialize<D>(deserializer: D) -> std::result::Result<Self, D::Error>
    where
        D: serde::Deserializer<'de>,
    {
        #[derive(Deserialize)]
        #[serde(rename_all = "camelCase")]
        struct RawPort {
            direction: Option<String>,
            listen_port: Option<u16>,
            local_port: Option<u16>,
            remote_port: Option<u16>,
            bind_host: Option<String>,
            target_host: Option<String>,
            target_port: u16,
            enabled: Option<bool>,
            note: Option<String>,
        }

        let raw = RawPort::deserialize(deserializer)?;
        let is_remote = raw
            .direction
            .as_deref()
            .is_some_and(|d| d.trim().eq_ignore_ascii_case("remote"));
        let direction = if is_remote {
            "remote".to_owned()
        } else {
            "local".to_owned()
        };
        let listen_port = if is_remote {
            raw.remote_port.or(raw.listen_port).or(raw.local_port)
        } else {
            raw.local_port.or(raw.listen_port)
        }
        .ok_or_else(|| serde::de::Error::missing_field("listenPort"))?;
        let bind_host = raw
            .bind_host
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map_or_else(default_bind_host, ToOwned::to_owned);
        let target_host = raw.target_host.unwrap_or_else(default_target_host);
        Ok(Self {
            direction,
            listen_port,
            bind_host,
            target_host,
            target_port: raw.target_port,
            enabled: raw.enabled.unwrap_or(true),
            note: raw.note.map(|s| s.trim().to_owned()).unwrap_or_default(),
        })
    }
}

impl SyncedForwardPort {
    pub(crate) fn is_remote(&self) -> bool {
        self.direction == "remote"
    }

    pub(crate) fn is_local(&self) -> bool {
        !self.is_remote()
    }

    fn to_spec(&self) -> ForwardPortSpec {
        ForwardPortSpec {
            direction: if self.is_remote() {
                ForwardPortDirection::Remote
            } else {
                ForwardPortDirection::Local
            },
            listen_port: self.listen_port,
            target_host: self.target_host.trim().to_owned(),
            target_port: self.target_port,
            bind_host: self.bind_host.trim().to_owned(),
        }
    }
}

#[derive(Clone, Debug, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub(crate) struct SyncedForwardServiceEntry {
    pub host_id: String,
    #[serde(default)]
    pub ports: Vec<SyncedForwardPort>,
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub(crate) struct SyncedGlobalPortForwardConfig {
    #[serde(default = "default_schema_version")]
    pub schema_version: u32,
    #[serde(default)]
    pub services: Vec<SyncedForwardServiceEntry>,
}

impl Default for SyncedGlobalPortForwardConfig {
    fn default() -> Self {
        Self {
            schema_version: default_schema_version(),
            services: Vec::new(),
        }
    }
}

impl SyncedGlobalPortForwardConfig {
    pub(crate) fn ports_for(&self, host_id: &str) -> Vec<SyncedForwardPort> {
        self.services
            .iter()
            .find(|e| e.host_id == host_id)
            .map(|e| e.ports.clone())
            .unwrap_or_default()
    }
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub(crate) struct ForwardPortError {
    pub direction: String,
    pub listen_port: u16,
    pub message: String,
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub(crate) struct HostKeyRecordPayload {
    pub protocol: String,
    pub hostname: String,
    pub port: u16,
    pub key_type: String,
    pub fingerprint: String,
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub(crate) struct HostKeyFailurePayload {
    pub presented: HostKeyRecordPayload,
    pub trusted: Option<HostKeyRecordPayload>,
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub(crate) struct ForwardServiceRuntimeSnapshot {
    pub host_id: String,
    pub phase: String,
    pub error: Option<String>,
    pub port_errors: Vec<ForwardPortError>,
    pub host_key_failure: Option<HostKeyFailurePayload>,
    pub active_ports: Vec<SyncedForwardPort>,
}

pub(crate) fn validate_forward_ports(
    ports: &[SyncedForwardPort],
    allow_empty: bool,
) -> std::result::Result<(), String> {
    if !allow_empty {
        if ports.is_empty() {
            return Err("请添加至少一组端口映射".into());
        }
        if ports.iter().all(|p| !p.enabled) {
            return Err("请至少启用一组端口映射".into());
        }
    }
    let mut local_ports = HashSet::new();
    let mut remote_ports = HashSet::new();
    for port in ports {
        if port.bind_host != "127.0.0.1" && port.bind_host != "0.0.0.0" {
            return Err(if port.is_remote() {
                "请填写有效的远端监听地址"
            } else {
                "请填写有效的本地监听地址"
            }
            .into());
        }
        if port.target_host.trim().is_empty()
            || port
                .target_host
                .chars()
                .any(|c| c.is_whitespace() || c == '/' || c == '\\')
        {
            return Err("请填写有效的目标地址".into());
        }
        if port.listen_port == 0 || port.target_port == 0 {
            return Err("请填写有效的端口（1-65535）".into());
        }
        if port.note.encode_utf16().count() > 200
            || port.note.contains('\n')
            || port.note.contains('\r')
        {
            return Err("备注长度不能超过 200 个字符".into());
        }
        if port.is_remote() {
            if !remote_ports.insert(port.listen_port) {
                return Err("远程监听端口不能重复".into());
            }
        } else if !local_ports.insert(port.listen_port) {
            return Err("本地端口不能重复".into());
        }
    }
    Ok(())
}

pub(crate) type ForwardEventSink = Arc<dyn Fn(PortForwardEvent) -> bool + Send + Sync>;

pub(crate) trait ForwardBackend: Send + Sync {
    fn connect(
        &self,
        request: ConnectChainRequest,
        policy: HostKeyPolicy,
        cancel: CancellationToken,
    ) -> BoxFuture<'static, std::result::Result<ConnectedChain, ConnectError>>;

    fn start_forwards(
        &self,
        session_id: u32,
        specs: Vec<ForwardPortSpec>,
        on_event: ForwardEventSink,
    ) -> BoxFuture<'static, Result<()>>;

    fn disconnect(&self, session_id: u32) -> BoxFuture<'static, ()>;
}

pub(crate) struct SshForwardBackend;

impl ForwardBackend for SshForwardBackend {
    fn connect(
        &self,
        request: ConnectChainRequest,
        policy: HostKeyPolicy,
        cancel: CancellationToken,
    ) -> BoxFuture<'static, std::result::Result<ConnectedChain, ConnectError>> {
        Box::pin(async move { connect_chain(request, policy, &cancel).await })
    }

    fn start_forwards(
        &self,
        session_id: u32,
        specs: Vec<ForwardPortSpec>,
        on_event: ForwardEventSink,
    ) -> BoxFuture<'static, Result<()>> {
        Box::pin(
            async move { start_port_forwards(session_id, specs, move |ev| on_event(ev)).await },
        )
    }

    fn disconnect(&self, session_id: u32) -> BoxFuture<'static, ()> {
        Box::pin(async move {
            let _ = ssh_disconnect(session_id).await;
        })
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Phase {
    Stopped,
    Connecting,
    Ready,
    Stopping,
    Failed,
}

impl Phase {
    fn as_wire(self) -> &'static str {
        match self {
            Self::Stopped => "stopped",
            Self::Connecting => "connecting",
            Self::Ready => "ready",
            Self::Stopping => "stopping",
            Self::Failed => "failed",
        }
    }

    fn is_alive(self) -> bool {
        matches!(self, Self::Connecting | Self::Ready | Self::Stopping)
    }

    fn is_busy(self) -> bool {
        matches!(self, Self::Connecting | Self::Stopping)
    }
}

struct ServiceRuntime {
    generation: u64,
    command_id: Option<u64>,
    phase: Phase,
    error: Option<String>,
    port_errors: HashMap<(String, u16), String>,
    host_key_failure: Option<HostKeyFailurePayload>,
    active_ports: Vec<SyncedForwardPort>,
    session_id: Option<u32>,
    cancel: CancellationToken,
    cleanup_done: Option<CancellationToken>,
}

impl ServiceRuntime {
    fn to_snapshot(&self, host_id: &str) -> ForwardServiceRuntimeSnapshot {
        let mut errs: Vec<ForwardPortError> = self
            .port_errors
            .iter()
            .map(|((dir, port), msg)| ForwardPortError {
                direction: dir.clone(),
                listen_port: *port,
                message: msg.clone(),
            })
            .collect();
        errs.sort_by(|a, b| {
            a.direction
                .cmp(&b.direction)
                .then(a.listen_port.cmp(&b.listen_port))
        });
        ForwardServiceRuntimeSnapshot {
            host_id: host_id.to_owned(),
            phase: self.phase.as_wire().to_owned(),
            error: self.error.clone(),
            port_errors: errs,
            host_key_failure: self.host_key_failure.clone(),
            active_ports: self.active_ports.clone(),
        }
    }
}

#[derive(Default)]
struct ForwardInner {
    config: SyncedGlobalPortForwardConfig,
    runtimes: HashMap<String, ServiceRuntime>,
    generation_seq: u64,
    // The UI can issue stop before a pending start acquires the state lock.
    // Retain the stop order even if no listener has been registered yet.
    stopped_through: HashMap<String, u64>,
    stopped_all_through: u64,
}

pub(crate) struct PortForwardManager {
    hub: Weak<DaemonHub>,
    backend: Arc<dyn ForwardBackend>,
    inner: RwLock<ForwardInner>,
}

impl PortForwardManager {
    pub(crate) fn new(hub: Weak<DaemonHub>) -> Arc<Self> {
        Self::with_backend(hub, Arc::new(SshForwardBackend))
    }

    pub(crate) fn with_backend(
        hub: Weak<DaemonHub>,
        backend: Arc<dyn ForwardBackend>,
    ) -> Arc<Self> {
        Arc::new(Self {
            hub,
            backend,
            inner: RwLock::new(ForwardInner::default()),
        })
    }

    pub(crate) async fn sync_config(&self, config: SyncedGlobalPortForwardConfig) {
        {
            let mut inner = self.inner.write().await;
            inner.config = config;
        }
        self.refresh_tray_and_emit().await;
    }

    pub(crate) async fn sync_from_snapshot(
        &self,
        hub: &DaemonHub,
        config: Option<SyncedGlobalPortForwardConfig>,
    ) {
        let changed = if let Some(cfg) = config {
            let mut inner = self.inner.write().await;
            if inner.config == cfg {
                false
            } else {
                inner.config = cfg;
                true
            }
        } else {
            false
        };
        self.update_tray_summary(hub).await;
        if changed {
            let snap = self.status_snapshot().await;
            hub.send_event_to_ui("forward.state", snap).await;
        }
    }

    pub(crate) async fn status_snapshot(&self) -> Value {
        let inner = self.inner.read().await;
        Self::snapshot(&inner)
    }

    fn snapshot(inner: &ForwardInner) -> Value {
        let runtimes: serde_json::Map<String, Value> = inner
            .runtimes
            .iter()
            .filter_map(|(id, rt)| {
                (rt.phase != Phase::Stopped)
                    .then(|| {
                        serde_json::to_value(rt.to_snapshot(id))
                            .ok()
                            .map(|v| (id.clone(), v))
                    })
                    .flatten()
            })
            .collect();
        json!({ "runtimes": runtimes })
    }

    pub(crate) async fn start(
        self: &Arc<Self>,
        host_id: &str,
        override_ports: Option<Vec<SyncedForwardPort>>,
        allow_host_key_prompt: bool,
        override_chain: Option<OverrideConnectChain>,
        command_id: Option<u64>,
    ) -> std::result::Result<Value, String> {
        let Some(hub) = self.hub.upgrade() else {
            return Err("本地服务未就绪".into());
        };

        // Reserve the ports and the runtime together. Snapshot directly from the
        // guard: taking another read lock can deadlock behind a queued writer.
        let cancel = CancellationToken::new();
        let (gen, enabled_ports) = loop {
            let state = hub.state.read().await;
            let mut inner = self.inner.write().await;
            if hub.is_shutting_down()
                || command_id.is_some_and(|id| {
                    id <= inner.stopped_all_through
                        || inner
                            .stopped_through
                            .get(host_id)
                            .is_some_and(|stop| id <= *stop)
                })
            {
                return Err("已取消端口转发启动".into());
            }
            if let Some(existing) = inner.runtimes.get(host_id) {
                if let Some(done) = existing.cleanup_done.clone() {
                    drop(inner);
                    drop(state);
                    done.cancelled().await;
                    continue;
                }
                if existing.phase.is_alive() {
                    return Ok(Self::snapshot(&inner));
                }
            }
            let ports = override_ports.unwrap_or_else(|| inner.config.ports_for(host_id));
            validate_forward_ports(&ports, false)?;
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
            let enabled_ports: Vec<_> = ports.into_iter().filter(|p| p.enabled).collect();
            if enabled_ports.is_empty() {
                return Err("请至少启用一组端口映射".into());
            }
            if let Some((port, host_name)) =
                find_running_local_conflict(&state, &inner, host_id, &enabled_ports)
            {
                return Err(format!(
                    "本地端口 {port} 已被运行中的服务「{host_name}」占用"
                ));
            }
            inner.generation_seq += 1;
            let gen = inner.generation_seq;
            inner.runtimes.insert(
                host_id.to_owned(),
                ServiceRuntime {
                    generation: gen,
                    command_id,
                    phase: Phase::Connecting,
                    error: None,
                    port_errors: HashMap::new(),
                    host_key_failure: None,
                    active_ports: enabled_ports.clone(),
                    session_id: None,
                    cancel: cancel.clone(),
                    cleanup_done: None,
                },
            );
            break (gen, enabled_ports);
        };
        self.refresh_tray_and_emit().await;

        let use_synced_credentials = override_chain.is_none();
        let mut chain_res = {
            let state = hub.state.read().await;
            if let Some(ov) = override_chain {
                build_connect_chain_from_override(&state, ov)
            } else {
                build_connect_chain_from_state(&state, host_id, false).map(|(req, _)| req)
            }
        };

        if use_synced_credentials {
            if let Err(ConnectError::Other {
                code: "ssh_credentials_unavailable" | "ssh_gateway_unavailable",
                ..
            }) = &chain_res
            {
                let ui_attached = hub.state.read().await.ui_attached;
                if ui_attached {
                    let resolve = hub.call_ui_callback(
                        "ui.resolve_host_secrets",
                        json!({ "hostId": host_id }),
                        false,
                        SECRET_RESOLVE_TIMEOUT,
                    );
                    if cancel.run_until_cancelled(resolve).await.is_none() {
                        return Err("已取消端口转发启动".into());
                    }
                    let state = hub.state.read().await;
                    chain_res =
                        build_connect_chain_from_state(&state, host_id, false).map(|(req, _)| req);
                }
            }
        }

        let request = match chain_res {
            Ok(req) => req,
            Err(err) => {
                self.fail_if_current(host_id, gen, err.message(), None)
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
                            "ui.forward_host_key_review",
                            json!({
                                "hostId": hid_inner,
                                "commandId": command_id,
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
                return Err("已取消端口转发启动".into());
            }
            res = tokio::time::timeout(timeout_dur, connect_fut) => res,
        };

        let connected = match connect_out {
            Err(_) => {
                cancel.cancel();
                let msg = "SSH 连接超时，请检查网络或主机状态后重试".to_owned();
                self.fail_if_current(host_id, gen, msg.clone(), None).await;
                return Err(msg);
            }
            Ok(Err(err)) => {
                if cancel.is_cancelled() {
                    return Err("已取消端口转发启动".into());
                }
                let (msg, key_failure, err_ret) = match err {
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
                        (m, Some(failure), "ssh_host_key_changed".to_owned())
                    }
                    ConnectError::HostKeyUntrusted(_) => {
                        let m = "主机指纹未受信任，请先核验主机身份".to_owned();
                        (m, None, "ssh_host_key_untrusted".to_owned())
                    }
                    other => {
                        let m = other.message();
                        (m.clone(), None, m)
                    }
                };
                self.fail_if_current(host_id, gen, msg, key_failure).await;
                return Err(err_ret);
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
                .runtimes
                .get(host_id)
                .is_some_and(|rt| rt.generation == gen && !cancel.is_cancelled());
            if !still_valid {
                drop(inner);
                self.backend.disconnect(session_id).await;
                return Err("已取消端口转发启动".into());
            }
            if let Some(rt) = inner.runtimes.get_mut(host_id) {
                rt.session_id = Some(session_id);
            }
        }

        let specs: Vec<ForwardPortSpec> = enabled_ports
            .iter()
            .map(SyncedForwardPort::to_spec)
            .collect();
        let (ev_tx, mut ev_rx) = mpsc::unbounded_channel::<PortForwardEvent>();
        let sink: ForwardEventSink = Arc::new(move |ev| ev_tx.send(ev).is_ok());

        if let Err(err) = self.backend.start_forwards(session_id, specs, sink).await {
            let msg = format!("端口转发启动失败：{err}");
            self.fail_and_disconnect_if_current(host_id, gen, session_id, msg.clone())
                .await;
            return Err(msg);
        }

        let mgr = self.clone();
        let hid = host_id.to_owned();
        tokio::spawn(async move {
            while let Some(ev) = ev_rx.recv().await {
                if !mgr.handle_forward_event(&hid, gen, session_id, ev).await {
                    break;
                }
            }
        });

        Ok(self.status_snapshot().await)
    }

    pub(crate) async fn stop(&self, host_id: &str, command_id: Option<u64>) -> Value {
        self.stop_one(host_id, command_id).await;
        self.status_snapshot().await
    }

    async fn stop_one(&self, host_id: &str, command_id: Option<u64>) {
        let (session_id, done) = {
            let mut inner = self.inner.write().await;
            if let Some(id) = command_id.filter(|id| *id > inner.stopped_all_through) {
                let last = inner.stopped_through.entry(host_id.to_owned()).or_default();
                *last = (*last).max(id);
            }
            let next_gen = inner.generation_seq + 1;
            let Some(rt) = inner.runtimes.get_mut(host_id) else {
                return;
            };
            if command_id
                .zip(rt.command_id)
                .is_some_and(|(stop, start)| stop < start)
            {
                return;
            }
            if let Some(done) = rt.cleanup_done.clone() {
                // Unlike notify_waiters, completion is visible to late waiters.
                drop(inner);
                done.cancelled().await;
                return;
            }
            if !rt.phase.is_alive() && rt.session_id.is_none() {
                inner.runtimes.remove(host_id);
                drop(inner);
                self.refresh_tray_and_emit().await;
                return;
            }
            rt.phase = Phase::Stopping;
            rt.cancel.cancel();
            rt.generation = next_gen;
            let sid = rt.session_id.take();
            let done = CancellationToken::new();
            rt.cleanup_done = Some(done.clone());
            inner.generation_seq = next_gen;
            (sid, done)
        };

        self.refresh_tray_and_emit().await;
        if let Some(sid) = session_id {
            self.backend.disconnect(sid).await;
        }

        {
            let mut inner = self.inner.write().await;
            if let Some(rt) = inner.runtimes.get(host_id) {
                if rt.phase == Phase::Stopping {
                    inner.runtimes.remove(host_id);
                }
            }
        }
        done.cancel();
        self.refresh_tray_and_emit().await;
    }

    pub(crate) async fn stop_all(&self, command_id: Option<u64>) -> Value {
        let ids: Vec<String> = {
            let mut inner = self.inner.write().await;
            if let Some(id) = command_id.filter(|id| *id > inner.stopped_all_through) {
                inner.stopped_all_through = id;
                inner.stopped_through.retain(|_, stop| *stop > id);
            }
            inner
                .runtimes
                .iter()
                .filter(|(_, rt)| rt.phase.is_alive() || rt.session_id.is_some())
                .map(|(id, _)| id.clone())
                .collect()
        };
        futures_util::future::join_all(ids.iter().map(|id| self.stop_one(id, command_id))).await;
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
            if let Some(rt) = inner.runtimes.get_mut(host_id) {
                if rt.phase == Phase::Failed {
                    inner.runtimes.remove(host_id);
                } else {
                    rt.host_key_failure = None;
                    rt.error = None;
                }
            }
        }
        self.refresh_tray_and_emit().await;
        self.status_snapshot().await
    }

    pub(crate) async fn handle_tray_toggle(self: &Arc<Self>, host_id: &str) -> bool {
        let is_alive = {
            let inner = self.inner.read().await;
            inner
                .runtimes
                .get(host_id)
                .is_some_and(|rt| rt.phase.is_alive())
        };
        if is_alive {
            let _ = self.stop(host_id, None).await;
            return true;
        }
        self.start(host_id, None, false, None, None).await.is_ok()
    }

    pub(crate) async fn shutdown(&self) {
        let _ = self.stop_all(None).await;
    }

    async fn handle_forward_event(
        &self,
        host_id: &str,
        gen: u64,
        session_id: u32,
        ev: PortForwardEvent,
    ) -> bool {
        let mut disconnect_after = false;
        let mut changed = false;
        let mut keep_going = true;

        {
            let mut inner = self.inner.write().await;
            let Some(rt) = inner.runtimes.get_mut(host_id) else {
                return false;
            };
            if rt.generation != gen || rt.phase == Phase::Stopping {
                return false;
            }
            match ev.kind.as_str() {
                "ready" => {
                    if rt.phase != Phase::Ready || rt.error.is_some() {
                        rt.phase = Phase::Ready;
                        rt.error = None;
                        rt.host_key_failure = None;
                        changed = true;
                    }
                }
                "connectionRecovered" => {
                    if let Some(listen_port) = ev.listen_port {
                        let dir = match ev.direction {
                            Some(ForwardPortDirection::Remote) => "remote",
                            _ => "local",
                        };
                        if rt
                            .port_errors
                            .remove(&(dir.to_owned(), listen_port))
                            .is_some()
                        {
                            changed = true;
                        }
                    }
                }
                "connectionError" => {
                    if let Some(listen_port) = ev.listen_port {
                        let is_remote = matches!(ev.direction, Some(ForwardPortDirection::Remote));
                        let dir = if is_remote { "remote" } else { "local" };
                        let detail = ev
                            .message
                            .as_deref()
                            .map(str::trim)
                            .filter(|s| !s.is_empty());
                        let message = match (is_remote, detail) {
                            (true, Some(d)) => {
                                format!("远程端口 {listen_port} 的本地目标连接失败：{d}")
                            }
                            (true, None) => {
                                format!("远程端口 {listen_port} 的本地目标连接失败，请检查本机目标地址和端口")
                            }
                            (false, Some(d)) => {
                                format!("本地端口 {listen_port} 的目标连接失败：{d}")
                            }
                            (false, None) => {
                                format!("本地端口 {listen_port} 的目标连接失败，请检查目标地址、端口和 SSH 转发权限")
                            }
                        };
                        let key = (dir.to_owned(), listen_port);
                        if rt.port_errors.get(&key) != Some(&message) {
                            rt.port_errors.insert(key, message);
                            changed = true;
                        }
                    }
                }
                "closed" => {
                    rt.phase = Phase::Failed;
                    rt.error = Some("端口转发已断开".into());
                    rt.port_errors.clear();
                    rt.active_ports.clear();
                    rt.session_id = None;
                    disconnect_after = true;
                    changed = true;
                    keep_going = false;
                }
                _ => {}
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
        message: String,
        host_key_failure: Option<HostKeyFailurePayload>,
    ) {
        {
            let mut inner = self.inner.write().await;
            let Some(rt) = inner.runtimes.get_mut(host_id) else {
                return;
            };
            if rt.generation != gen || rt.phase == Phase::Stopping {
                return;
            }
            rt.phase = Phase::Failed;
            rt.error = Some(message);
            rt.port_errors.clear();
            rt.active_ports.clear();
            rt.host_key_failure = host_key_failure;
            rt.session_id = None;
        }
        self.refresh_tray_and_emit().await;
    }

    async fn fail_and_disconnect_if_current(
        &self,
        host_id: &str,
        gen: u64,
        session_id: u32,
        message: String,
    ) {
        let should_disconnect = {
            let mut inner = self.inner.write().await;
            let Some(rt) = inner.runtimes.get_mut(host_id) else {
                return;
            };
            if rt.generation != gen || rt.phase == Phase::Stopping {
                false
            } else {
                rt.phase = Phase::Failed;
                rt.error = Some(message);
                rt.port_errors.clear();
                rt.active_ports.clear();
                rt.session_id = None;
                true
            }
        };
        if should_disconnect {
            self.backend.disconnect(session_id).await;
            self.refresh_tray_and_emit().await;
        }
    }

    pub(crate) async fn refresh_tray_summary(&self) {
        let Some(hub) = self.hub.upgrade() else {
            return;
        };
        self.update_tray_summary(&hub).await;
        hub.refresh_tray().await;
    }

    pub(crate) async fn update_tray_summary(&self, hub: &DaemonHub) {
        let (running, busy, entries, overflow) = {
            let state = hub.state.read().await;
            let inner = self.inner.read().await;
            compute_tray_summary(&state, &inner)
        };
        {
            let mut state = hub.state.write().await;
            state.services.port_forward_configured = true;
            state.services.port_forward_running = running;
            state.services.port_forward_busy = busy;
            state.services.port_forward_entries = entries;
            state.services.port_forward_overflow = overflow;
        }
    }

    async fn refresh_tray_and_emit(&self) {
        self.refresh_tray_summary().await;
        if let Some(hub) = self.hub.upgrade() {
            let snap = self.status_snapshot().await;
            hub.send_event_to_ui("forward.state", snap).await;
        }
    }
}

fn find_running_local_conflict(
    state: &DaemonState,
    inner: &ForwardInner,
    target_host_id: &str,
    target_ports: &[SyncedForwardPort],
) -> Option<(u16, String)> {
    let target_local: HashSet<u16> = target_ports
        .iter()
        .filter(|p| p.enabled && p.is_local())
        .map(|p| p.listen_port)
        .collect();
    if target_local.is_empty() {
        return None;
    }
    for entry in &inner.config.services {
        if entry.host_id == target_host_id {
            continue;
        }
        let Some(rt) = inner.runtimes.get(&entry.host_id) else {
            continue;
        };
        if !rt.phase.is_alive() {
            continue;
        }
        let ports_to_check = if !rt.active_ports.is_empty() {
            &rt.active_ports
        } else {
            &entry.ports
        };
        for p in ports_to_check {
            if p.enabled && p.is_local() && target_local.contains(&p.listen_port) {
                let name = state
                    .hosts
                    .get(&entry.host_id)
                    .map(|h| h.name.clone())
                    .unwrap_or_else(|| entry.host_id.clone());
                return Some((p.listen_port, name));
            }
        }
    }
    None
}

fn compute_tray_summary(
    state: &DaemonState,
    inner: &ForwardInner,
) -> (usize, usize, Vec<ForwardTrayEntry>, usize) {
    let configured: Vec<(&SyncedForwardServiceEntry, String)> = inner
        .config
        .services
        .iter()
        .filter_map(|entry| {
            let host = state.hosts.get(&entry.host_id)?;
            let alive = inner
                .runtimes
                .get(&entry.host_id)
                .is_some_and(|rt| rt.phase.is_alive());
            if host.supports_ssh_channels() || alive {
                Some((entry, host.name.clone()))
            } else {
                None
            }
        })
        .collect();

    let mut running = 0usize;
    let mut busy = 0usize;
    for (entry, _) in &configured {
        if let Some(rt) = inner.runtimes.get(&entry.host_id) {
            if rt.phase == Phase::Ready {
                running += 1;
            } else if rt.phase.is_busy() {
                busy += 1;
            }
        }
    }

    let total = configured.len();
    let overflow = total.saturating_sub(MAX_LISTED_SERVICES);
    let lang = &state.settings.language_code;
    let entries = configured
        .into_iter()
        .take(MAX_LISTED_SERVICES)
        .map(|(entry, host_name)| {
            let rt = inner.runtimes.get(&entry.host_id);
            let ports = summarize_forward_ports(&entry.ports);
            let base = match ports {
                Some(p) => format!("{host_name} ({p})"),
                None => host_name,
            };
            let suffix = rt.and_then(|r| match r.phase {
                Phase::Connecting => Some(tr_lang(lang, "连接中", "連線中", "Connecting")),
                Phase::Stopping => Some(tr_lang(lang, "停止中", "停止中", "Stopping")),
                Phase::Failed => Some(tr_lang(lang, "失败", "失敗", "Failed")),
                Phase::Ready if !r.port_errors.is_empty() => {
                    Some(tr_lang(lang, "异常", "異常", "Error"))
                }
                _ => None,
            });
            let label = match suffix {
                Some(s) => format!("{base} · {s}"),
                None => base,
            };
            ForwardTrayEntry {
                host_id: entry.host_id.clone(),
                label,
                checked: rt.is_some_and(|r| r.phase == Phase::Ready),
                enabled: rt.is_none_or(|r| r.phase != Phase::Stopping),
            }
        })
        .collect();

    (running, busy, entries, overflow)
}

fn summarize_forward_ports(ports: &[SyncedForwardPort]) -> Option<String> {
    let active: Vec<&SyncedForwardPort> = ports.iter().filter(|p| p.enabled).collect();
    if active.is_empty() {
        return None;
    }
    let has_remote = active.iter().any(|p| p.is_remote());
    let shown: Vec<String> = active
        .iter()
        .take(3)
        .map(|p| {
            if has_remote {
                let prefix = if p.is_remote() { "R" } else { "L" };
                format!("{prefix}:{}", p.listen_port)
            } else {
                format!(":{}", p.listen_port)
            }
        })
        .collect();
    let joined = shown.join(", ");
    let extra = active.len().saturating_sub(3);
    Some(if extra > 0 {
        format!("{joined} +{extra}")
    } else {
        joined
    })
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
    use crate::daemon::{
        ssh_connect::HostKeyReviewPrompt,
        state::{SyncedHost, SyncedSettings},
    };
    use tokio::sync::{oneshot, Mutex};

    struct FakeForwardBackend {
        connect_mode: Mutex<String>, // "ok" | "pending" | "untrusted" | "changed"
        sink: Mutex<Option<ForwardEventSink>>,
        disconnected: Arc<Mutex<Vec<u32>>>,
    }

    impl FakeForwardBackend {
        fn new() -> Arc<Self> {
            Arc::new(Self {
                connect_mode: Mutex::new("ok".into()),
                sink: Mutex::new(None),
                disconnected: Arc::new(Mutex::new(Vec::new())),
            })
        }
    }

    impl ForwardBackend for FakeForwardBackend {
        fn connect(
            &self,
            _request: ConnectChainRequest,
            _policy: HostKeyPolicy,
            _cancel: CancellationToken,
        ) -> BoxFuture<'static, std::result::Result<ConnectedChain, ConnectError>> {
            let mode = self
                .connect_mode
                .try_lock()
                .map(|g| g.clone())
                .unwrap_or_default();
            Box::pin(async move {
                match mode.as_str() {
                    "pending" => std::future::pending().await,
                    "untrusted" => Err(ConnectError::HostKeyUntrusted(Box::new(
                        HostKeyReviewPrompt {
                            host_id: "h1".into(),
                            hostname: "10.0.0.1".into(),
                            port: 22,
                            key_type: "ssh-ed25519".into(),
                            fingerprint: "SHA256:new".into(),
                        },
                    ))),
                    "changed" => Err(ConnectError::HostKeyChanged {
                        prompt: Box::new(HostKeyReviewPrompt {
                            host_id: "h1".into(),
                            hostname: "10.0.0.1".into(),
                            port: 22,
                            key_type: "ssh-ed25519".into(),
                            fingerprint: "SHA256:mutated".into(),
                        }),
                        expected_key_type: "ssh-ed25519".into(),
                        expected_fingerprint: "SHA256:old".into(),
                    }),
                    _ => Ok(ConnectedChain {
                        session_id: 700,
                        newly_trusted: Vec::new(),
                    }),
                }
            })
        }

        fn start_forwards(
            &self,
            _session_id: u32,
            _specs: Vec<ForwardPortSpec>,
            on_event: ForwardEventSink,
        ) -> BoxFuture<'static, Result<()>> {
            if let Ok(mut g) = self.sink.try_lock() {
                *g = Some(on_event.clone());
            }
            Box::pin(async move {
                on_event(PortForwardEvent {
                    kind: "ready".into(),
                    direction: None,
                    listen_port: None,
                    message: None,
                });
                Ok(())
            })
        }

        fn disconnect(&self, session_id: u32) -> BoxFuture<'static, ()> {
            let d = self.disconnected.clone();
            Box::pin(async move {
                d.lock().await.push(session_id);
            })
        }
    }

    fn test_port(local_port: u16) -> SyncedForwardPort {
        SyncedForwardPort {
            direction: "local".into(),
            listen_port: local_port,
            bind_host: "127.0.0.1".into(),
            target_host: "127.0.0.1".into(),
            target_port: 80,
            enabled: true,
            note: String::new(),
        }
    }

    #[test]
    fn validates_ports_and_rejects_duplicates() {
        assert!(validate_forward_ports(&[], false).is_err());
        assert!(validate_forward_ports(&[], true).is_ok());
        assert!(validate_forward_ports(&[test_port(8080), test_port(8080)], false).is_err());
        assert!(validate_forward_ports(&[test_port(8080)], false).is_ok());
    }

    #[tokio::test]
    async fn stopping_an_unregistered_forward_does_not_block_status_or_exit() {
        let (tx, _rx) = oneshot::channel();
        let hub = DaemonHub::new(tx);
        tokio::time::timeout(Duration::from_secs(1), async {
            let stopped = hub.forward.stop("not-started", None).await;
            assert_eq!(stopped["runtimes"], json!({}));
            assert_eq!(hub.forward.status_snapshot().await, stopped);
            assert_eq!(hub.forward.stop_all(None).await, stopped);
            hub.forward.shutdown().await;
        })
        .await
        .expect("cancelling an invalid start must release the runtime lock");
    }

    async fn fixture() -> (
        Arc<DaemonHub>,
        Arc<FakeForwardBackend>,
        Arc<PortForwardManager>,
    ) {
        let (tx, _rx) = oneshot::channel();
        let hub = DaemonHub::new(tx);
        {
            let mut state = hub.state.write().await;
            state.settings = SyncedSettings::default();
            state.hosts.insert(
                "h1".into(),
                SyncedHost {
                    id: "h1".into(),
                    name: "Web".into(),
                    hostname: "10.0.0.1".into(),
                    port: 22,
                    username: "ops".into(),
                    service_type: "ssh".into(),
                    gateway_type: "ssh".into(),
                    ..SyncedHost::default()
                },
            );
            state.hosts.insert(
                "h2".into(),
                SyncedHost {
                    id: "h2".into(),
                    name: "DB".into(),
                    hostname: "10.0.0.2".into(),
                    port: 22,
                    username: "ops".into(),
                    service_type: "ssh".into(),
                    gateway_type: "ssh".into(),
                    ..SyncedHost::default()
                },
            );
            state.record_known_host(SyncedKnownHost {
                protocol: "ssh".into(),
                hostname: "10.0.0.1".into(),
                port: 22,
                key_type: "ssh-ed25519".into(),
                fingerprint: "SHA256:old".into(),
            });
            state.secrets.apply_updates(HashMap::from([
                ("sec-host-h1".into(), Some("pw1".into())),
                ("sec-host-h2".into(), Some("pw2".into())),
            ]));
        }

        let backend = FakeForwardBackend::new();
        let mgr = PortForwardManager::with_backend(Arc::downgrade(&hub), backend.clone());
        mgr.sync_config(SyncedGlobalPortForwardConfig {
            schema_version: 2,
            services: vec![
                SyncedForwardServiceEntry {
                    host_id: "h1".into(),
                    ports: vec![test_port(8080)],
                },
                SyncedForwardServiceEntry {
                    host_id: "h2".into(),
                    ports: vec![test_port(8080)],
                },
            ],
        })
        .await;
        (hub, backend, mgr)
    }

    #[tokio::test]
    async fn cancellation_interrupts_a_pending_handshake_and_allows_restart() {
        let (_hub, backend, mgr) = fixture().await;
        *backend.connect_mode.lock().await = "pending".into();
        let mut start = Box::pin(mgr.start("h1", None, true, None, None));
        assert!(futures_util::poll!(&mut start).is_pending());
        assert_eq!(mgr.stop_all(None).await["runtimes"], json!({}));
        assert!(tokio::time::timeout(Duration::from_secs(1), start)
            .await
            .unwrap()
            .unwrap_err()
            .contains("已取消"));
        *backend.connect_mode.lock().await = "ok".into();
        mgr.start("h1", None, false, None, None).await.unwrap();
        mgr.shutdown().await;
        assert_eq!(*backend.disconnected.lock().await, [700]);
    }

    #[tokio::test]
    async fn stop_before_registration_prevents_late_start_but_allows_newer_requests() {
        let (hub, backend, mgr) = fixture().await;
        let state = hub.state.write().await;
        let mut pending = Box::pin(mgr.start("h1", None, false, None, Some(1)));
        assert!(futures_util::poll!(&mut pending).is_pending());
        assert_eq!(mgr.stop("h1", Some(2)).await["runtimes"], json!({}));
        drop(state);
        assert!(pending.await.unwrap_err().contains("已取消"));
        assert!(backend.sink.lock().await.is_none());
        mgr.stop_all(Some(4)).await;
        assert!(mgr.start("h2", None, false, None, Some(3)).await.is_err());
        mgr.start("h1", None, false, None, Some(5)).await.unwrap();
        mgr.stop("h1", Some(2)).await;
        mgr.stop_all(Some(4)).await;
        assert!(backend.disconnected.lock().await.is_empty());
        mgr.stop_all(Some(6)).await;
        assert_eq!(*backend.disconnected.lock().await, [700]);
    }

    #[tokio::test]
    async fn simultaneous_stop_all_and_stop_wait_for_the_same_cleanup() {
        let (_hub, backend, mgr) = fixture().await;
        mgr.start("h1", None, false, None, None).await.unwrap();
        let gate = backend.disconnected.lock().await;
        let mut stop = Box::pin(mgr.stop("h1", None));
        let mut all = Box::pin(mgr.stop_all(None));
        assert!(futures_util::poll!(&mut stop).is_pending());
        assert!(futures_util::poll!(&mut all).is_pending());
        drop(gate);
        let (a, b) =
            tokio::time::timeout(Duration::from_secs(1), async { tokio::join!(stop, all) })
                .await
                .unwrap();
        assert_eq!(a["runtimes"], json!({}));
        assert_eq!(a, b);
        assert_eq!(*backend.disconnected.lock().await, [700]);
    }

    #[tokio::test]
    async fn manages_lifecycle_conflicts_host_key_failure_and_tray_toggle() {
        let (hub, backend, mgr) = fixture().await;
        let snap = mgr.start("h1", None, false, None, None).await.unwrap();
        tokio::time::sleep(Duration::from_millis(20)).await;
        let rt_h1 = &snap["runtimes"]["h1"];
        assert_eq!(rt_h1["hostId"], "h1");
        assert!(hub.state.read().await.services.port_forward_configured);
        assert_eq!(hub.state.read().await.services.port_forward_running, 1);

        // Local port conflict rejected on h2.
        let conflict = mgr.start("h2", None, false, None, None).await.unwrap_err();
        assert!(conflict.contains("8080"));

        // Port error + recovery + tray toggle stop.
        {
            let sink = backend.sink.lock().await.clone().unwrap();
            sink(PortForwardEvent {
                kind: "connectionError".into(),
                direction: Some(ForwardPortDirection::Local),
                listen_port: Some(8080),
                message: Some("refused".into()),
            });
            tokio::time::sleep(Duration::from_millis(20)).await;
            let err_snap = mgr.status_snapshot().await;
            assert_eq!(
                err_snap["runtimes"]["h1"]["portErrors"]
                    .as_array()
                    .unwrap()
                    .len(),
                1
            );

            sink(PortForwardEvent {
                kind: "connectionRecovered".into(),
                direction: Some(ForwardPortDirection::Local),
                listen_port: Some(8080),
                message: None,
            });
            tokio::time::sleep(Duration::from_millis(20)).await;
            let rec_snap = mgr.status_snapshot().await;
            assert!(rec_snap["runtimes"]["h1"]["portErrors"]
                .as_array()
                .unwrap()
                .is_empty());
        }

        assert!(mgr.handle_tray_toggle("h1").await);
        assert_eq!(hub.state.read().await.services.port_forward_running, 0);
        assert!(!backend.disconnected.lock().await.is_empty());

        // An untrusted key requires an interactive host-key review.
        *backend.connect_mode.lock().await = "untrusted".into();
        assert!(!mgr.handle_tray_toggle("h1").await);
        let stopped = tokio::time::timeout(Duration::from_secs(1), mgr.stop("h1", None))
            .await
            .expect("a failed connection has no active listener to wait for");
        assert_eq!(stopped["runtimes"], json!({}));

        // HostKeyChanged records failure and clears matching known_host on clear_host_key_failure.
        *backend.connect_mode.lock().await = "changed".into();
        let err = mgr.start("h1", None, true, None, None).await.unwrap_err();
        assert_eq!(err, "ssh_host_key_changed");
        let fail_snap = mgr.status_snapshot().await;
        assert_eq!(fail_snap["runtimes"]["h1"]["phase"], "failed");
        assert_eq!(
            fail_snap["runtimes"]["h1"]["hostKeyFailure"]["trusted"]["fingerprint"],
            "SHA256:old"
        );
        mgr.clear_host_key_failure(
            "h1",
            Some(HostKeyRecordPayload {
                protocol: "ssh".into(),
                hostname: "10.0.0.1".into(),
                port: 22,
                key_type: "ssh-ed25519".into(),
                fingerprint: "SHA256:old".into(),
            }),
        )
        .await;
        assert!(hub
            .state
            .read()
            .await
            .find_known_host("ssh", "10.0.0.1", 22)
            .is_none());

        mgr.shutdown().await;
    }
}
