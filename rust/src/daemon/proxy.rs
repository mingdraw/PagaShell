//! Daemon-owned global multi-gateway dynamic proxy orchestrator, system proxy & TUN coordinator.
use std::{
    collections::{HashMap, HashSet},
    net::IpAddr,
    sync::{Arc, Mutex as StdMutex, Weak},
    time::{Duration, Instant},
};

use anyhow::Result;
use futures_util::future::BoxFuture;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use tokio::sync::{watch, Mutex};
use tokio_util::sync::CancellationToken;

use crate::{
    api::{
        page::PageGateway,
        proxy::{
            proxy_start_multi, proxy_stop, proxy_update_routes, proxy_wait, proxy_wait_ssh_gateway,
            traffic_detail, ProxyGatewayBinding,
        },
        ssh::ssh_disconnect,
    },
    daemon::proxy_os::UpstreamProxyConfig,
    proxy::TrafficDetail,
};

use super::{
    forward::HostKeyReviewPayload,
    ipc_server::DaemonHub,
    protocol::IpcError,
    proxy_os::{
        DesktopSystemProxyBackend, ProxyPortSpec, SystemProxyBackend, SystemProxyLeaseHandle,
    },
    proxy_tun::{
        local_interface_addresses, normalize_control_hostname, DesktopProxyTunBackend,
        ProxyTunBackend, ProxyTunLeaseHandle, TunGatewayRules, TunInstallation,
        TunInstallationAction, TunRoutingSpec,
    },
    ssh_connect::{
        build_gateway_connect_target, connect_chain, resolve_gateway_control_hostname,
        ConnectChainRequest, ConnectError, ConnectedChain, GatewayConnectTarget, HostKeyConfirmFn,
        HostKeyPolicy, OverrideConnectChain,
    },
    state::{DaemonState, ProxyGatewayTrayEntry, SyncedHost},
};

const MAX_TRAY_GATEWAYS: usize = 10;
const HOST_KEY_REVIEW_TIMEOUT: Duration = Duration::from_secs(120);
const CREDENTIAL_RESOLVE_TIMEOUT: Duration = Duration::from_secs(60);

fn default_true() -> bool {
    true
}

pub(crate) use super::proxy_tun::SyncedProxyRule;

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct SyncedProxyGatewayEntry {
    pub gateway_id: String,
    #[serde(default = "default_true")]
    pub enabled: bool,
    #[serde(default)]
    pub rules: Vec<SyncedProxyRule>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default, rename_all = "camelCase")]
pub(crate) struct SyncedGlobalDynamicProxyConfig {
    pub schema_version: u32,
    pub mode: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub global_gateway_id: Option<String>,
    pub http_enabled: bool,
    pub http_port: u16,
    pub socks5_enabled: bool,
    pub socks5_port: u16,
    pub auto_system_proxy: bool,
    pub chain_system_proxy: bool,
    pub tun_enabled: bool,
    pub gateways: Vec<SyncedProxyGatewayEntry>,
}

impl Default for SyncedGlobalDynamicProxyConfig {
    fn default() -> Self {
        Self {
            schema_version: 3,
            mode: "rule".into(),
            global_gateway_id: None,
            http_enabled: true,
            http_port: 18080,
            socks5_enabled: false,
            socks5_port: 1080,
            auto_system_proxy: false,
            chain_system_proxy: true,
            tun_enabled: false,
            gateways: Vec::new(),
        }
    }
}

impl SyncedGlobalDynamicProxyConfig {
    pub(crate) fn normalized(mut self) -> Self {
        if self.mode != "global" {
            self.mode = "rule".into();
        }
        if let Some(id) = &self.global_gateway_id {
            let trimmed = id.trim();
            self.global_gateway_id = (!trimmed.is_empty()).then(|| trimmed.to_owned());
        }
        let mut seen = HashSet::new();
        self.gateways.retain(|e| {
            let id = e.gateway_id.trim();
            !id.is_empty() && seen.insert(id.to_owned())
        });
        for entry in &mut self.gateways {
            entry.gateway_id = entry.gateway_id.trim().to_owned();
            entry.rules.retain(|r| !r.value.trim().is_empty());
        }
        self
    }

    pub(crate) fn validate(&self, for_start: bool) -> Result<(), String> {
        if self.http_port == 0 || self.socks5_port == 0 {
            return Err("请填写有效的端口（1-65535）".into());
        }
        if for_start && !self.http_enabled && !self.socks5_enabled {
            return Err("请至少启用一种代理协议".into());
        }
        if for_start && self.tun_enabled && !self.http_enabled {
            return Err("虚拟网卡模式需要启用 HTTP(S)".into());
        }
        if for_start
            && self.mode == "global"
            && self
                .global_gateway_id
                .as_deref()
                .map(str::trim)
                .is_none_or(str::is_empty)
        {
            return Err("全局模式请选择出口网关".into());
        }
        Ok(())
    }

    pub(crate) fn has_gateway(&self, gateway_id: &str) -> bool {
        self.gateways.iter().any(|e| e.gateway_id == gateway_id)
    }

    fn gateway_selected(&self, id: &str) -> bool {
        if self.mode == "global" {
            self.global_gateway_id.as_deref() == Some(id)
        } else {
            self.gateways
                .iter()
                .find(|e| e.gateway_id == id)
                .is_some_and(|e| e.enabled)
        }
    }

    pub(crate) fn rules_for(&self, gateway_id: &str) -> &[SyncedProxyRule] {
        self.gateways
            .iter()
            .find(|e| e.gateway_id == gateway_id)
            .map_or(&[], |e| e.rules.as_slice())
    }

    pub(crate) fn to_port_spec(&self) -> ProxyPortSpec {
        ProxyPortSpec {
            http_port: if self.http_enabled { self.http_port } else { 0 },
            https_port: if self.http_enabled { self.http_port } else { 0 },
            socks_port: if self.socks5_enabled {
                self.socks5_port
            } else {
                0
            },
            chain_existing: self.chain_system_proxy,
        }
    }
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub(crate) enum GlobalProxyPhase {
    #[default]
    Stopped,
    Starting,
    Running,
    Stopping,
}

impl GlobalProxyPhase {
    pub(super) fn is_busy(self) -> bool {
        matches!(self, Self::Starting | Self::Stopping)
    }
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub(crate) enum TakeoverPhase {
    #[default]
    Off,
    Enabling,
    Active,
    Disabling,
    RestoreFailed,
}

impl TakeoverPhase {
    pub(super) fn is_busy(self) -> bool {
        matches!(self, Self::Enabling | Self::Disabling)
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub(crate) enum ProxyGatewayPhase {
    Connecting,
    HostKeyPending,
    Authenticating,
    Connected,
    Failed,
}

impl ProxyGatewayPhase {
    fn is_busy(self) -> bool {
        matches!(
            self,
            Self::Connecting | Self::HostKeyPending | Self::Authenticating
        )
    }
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct GatewayRuntimeState {
    #[serde(skip)]
    live: Option<LiveGateway>,
    pub gateway_id: String,
    pub phase: ProxyGatewayPhase,
    pub error: Option<String>,
    pub host_key_review: Option<HostKeyReviewPayload>,
    pub host_key_failure: Option<HostKeyReviewPayload>,
    pub sent_bytes: u64,
    pub received_bytes: u64,
}

impl GatewayRuntimeState {
    fn new(gateway_id: impl Into<String>, phase: ProxyGatewayPhase) -> Self {
        Self {
            live: None,
            gateway_id: gateway_id.into(),
            phase,
            error: None,
            host_key_review: None,
            host_key_failure: None,
            sent_bytes: 0,
            received_bytes: 0,
        }
    }

    fn failed(id: &str, message: impl Into<String>) -> Self {
        Self {
            error: Some(message.into()),
            ..Self::new(id, ProxyGatewayPhase::Failed)
        }
    }

    fn ssh_id(&self) -> Option<u32> {
        match &self.live {
            Some(LiveGateway::Ssh { session_id, .. }) => Some(*session_id),
            _ => None,
        }
    }
}

#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
struct EngineGatewayRouteSpec<'a> {
    id: &'a str,
    rules: &'a [SyncedProxyRule],
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
struct EngineConfigPayload<'a> {
    mode: &'a str,
    #[serde(skip_serializing_if = "Option::is_none")]
    global_gateway_id: Option<&'a str>,
    http_enabled: bool,
    http_port: u16,
    https_enabled: bool,
    https_port: u16,
    socks5_enabled: bool,
    socks5_port: u16,
    gateways: Vec<EngineGatewayRouteSpec<'a>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    upstream: Option<&'a UpstreamProxyConfig>,
    tun_active: bool,
    #[serde(skip_serializing_if = "HashMap::is_empty")]
    tun_control_addresses: &'a HashMap<String, Vec<IpAddr>>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    tun_local_addresses: Vec<IpAddr>,
}

impl From<super::proxy_os::SystemProxyError> for IpcError {
    fn from(error: super::proxy_os::SystemProxyError) -> Self {
        Self::new(error.code, error.message)
    }
}

pub(crate) trait ProxyEngineBackend: Send + Sync {
    fn connect_ssh_gateway(
        &self,
        request: ConnectChainRequest,
        policy: HostKeyPolicy,
        cancel: CancellationToken,
    ) -> BoxFuture<'static, Result<ConnectedChain, ConnectError>>;

    fn disconnect_ssh_gateway(&self, session_id: u32) -> BoxFuture<'static, ()>;

    fn wait_ssh_gateway_closed(&self, session_id: u32) -> BoxFuture<'static, Result<(), String>>;

    fn start_multi(
        &self,
        config_json: String,
        gateways: Vec<ProxyGatewayBinding>,
    ) -> BoxFuture<'static, Result<u32, String>>;

    fn update_routes(
        &self,
        proxy_id: u32,
        config_json: String,
        gateways: Vec<ProxyGatewayBinding>,
    ) -> BoxFuture<'static, Result<(), String>>;

    fn read_traffic(&self, proxy_id: u32) -> BoxFuture<'static, Option<TrafficDetail>>;

    fn wait_proxy_exit(&self, proxy_id: u32) -> BoxFuture<'static, Result<Option<String>, String>>;

    fn stop_proxy(&self, proxy_id: u32) -> BoxFuture<'static, ()>;
}

struct RustProxyEngineBackend;

impl ProxyEngineBackend for RustProxyEngineBackend {
    fn connect_ssh_gateway(
        &self,
        request: ConnectChainRequest,
        policy: HostKeyPolicy,
        cancel: CancellationToken,
    ) -> BoxFuture<'static, Result<ConnectedChain, ConnectError>> {
        Box::pin(async move { connect_chain(request, policy, &cancel).await })
    }

    fn disconnect_ssh_gateway(&self, session_id: u32) -> BoxFuture<'static, ()> {
        Box::pin(async move {
            let _ = ssh_disconnect(session_id).await;
        })
    }

    fn wait_ssh_gateway_closed(&self, session_id: u32) -> BoxFuture<'static, Result<(), String>> {
        Box::pin(async move {
            proxy_wait_ssh_gateway(session_id)
                .await
                .map_err(|e| e.to_string())
        })
    }

    fn start_multi(
        &self,
        config_json: String,
        gateways: Vec<ProxyGatewayBinding>,
    ) -> BoxFuture<'static, Result<u32, String>> {
        Box::pin(async move {
            proxy_start_multi(config_json, gateways)
                .await
                .map_err(|e| first_line_str(&e.to_string()))
        })
    }

    fn update_routes(
        &self,
        proxy_id: u32,
        config_json: String,
        gateways: Vec<ProxyGatewayBinding>,
    ) -> BoxFuture<'static, Result<(), String>> {
        Box::pin(async move {
            proxy_update_routes(proxy_id, config_json, gateways)
                .await
                .map_err(|e| first_line_str(&e.to_string()))
        })
    }

    fn read_traffic(&self, proxy_id: u32) -> BoxFuture<'static, Option<TrafficDetail>> {
        Box::pin(traffic_detail(proxy_id))
    }

    fn wait_proxy_exit(&self, proxy_id: u32) -> BoxFuture<'static, Result<Option<String>, String>> {
        Box::pin(async move {
            proxy_wait(proxy_id)
                .await
                .map_err(|e| first_line_str(&e.to_string()))
        })
    }

    fn stop_proxy(&self, proxy_id: u32) -> BoxFuture<'static, ()> {
        Box::pin(async move {
            let _ = proxy_stop(proxy_id).await;
        })
    }
}

enum LiveGateway {
    Ssh {
        session_id: u32,
        control_hostname: String,
        monitor_task: tokio::task::JoinHandle<()>,
    },
    Page {
        gateway: PageGateway,
        host_snapshot: Box<SyncedHost>,
    },
}

#[derive(Default)]
struct CancelRegistry {
    start_cancel: Option<CancellationToken>,
    route_update_cancel: Option<CancellationToken>,
    stopping: Option<watch::Receiver<()>>,
}

impl CancelRegistry {
    // op_lock serializes starts, live gateway connects and TUN activation.
    fn begin_start(&mut self) -> CancellationToken {
        let token = CancellationToken::new();
        self.start_cancel = Some(token.clone());
        token
    }
}

enum SystemProxyChange {
    Enable { mark_config_changed: bool },
    ReplaceChain,
}

#[derive(Default, PartialEq)]
struct TrafficSample {
    sent: u64,
    received: u64,
    send_bytes_per_second: u64,
    receive_bytes_per_second: u64,
    gateways: Vec<(String, u64, u64)>,
}

#[derive(Default)]
struct ProxyInner {
    config: SyncedGlobalDynamicProxyConfig,
    has_explicit_config: bool,
    phase: GlobalProxyPhase,
    error: Option<String>,
    system_proxy_phase: TakeoverPhase,
    system_proxy_error: Option<String>,
    chained_upstream: Option<UpstreamProxyConfig>,
    tun_phase: TakeoverPhase,
    tun_error: Option<String>,
    tun_installation: TunInstallation,
    tun_installation_action: Option<TunInstallationAction>,
    proxy_id: Option<u32>,
    proxy_watch_task: Option<tokio::task::JoinHandle<()>>,
    traffic_task: Option<tokio::task::JoinHandle<()>>,
    tun_watch_task: Option<tokio::task::JoinHandle<()>>,
    system_proxy_lease: Option<Arc<dyn SystemProxyLeaseHandle>>,
    tun_lease: Option<Arc<dyn ProxyTunLeaseHandle>>,
    tun_control_addresses: HashMap<String, Vec<IpAddr>>,
    runtimes: HashMap<String, GatewayRuntimeState>,
    traffic: TrafficSample,
}

impl ProxyInner {
    fn running(&self) -> bool {
        self.phase == GlobalProxyPhase::Running && self.proxy_id.is_some()
    }

    fn ssh_controls(&self) -> impl Iterator<Item = &str> {
        self.runtimes.values().filter_map(|rt| match &rt.live {
            Some(LiveGateway::Ssh {
                control_hostname, ..
            }) => Some(control_hostname.as_str()),
            _ => None,
        })
    }

    fn gateway_error(&self, id: &str) -> IpcError {
        let reason = self
            .runtimes
            .get(id)
            .and_then(|r| r.error.as_deref())
            .unwrap_or("无法连接所选网关");
        IpcError::new("proxy_gateway_failed", reason)
    }

    fn sample_traffic(
        &mut self,
        (sent, received, gateways): TrafficDetail,
        elapsed_ms: u64,
        first: bool,
    ) -> Option<Value> {
        let rate = |current: u64, previous| {
            current
                .saturating_sub(previous)
                .saturating_mul(1000)
                .checked_div(elapsed_ms)
                .unwrap_or(0)
        };
        let next = TrafficSample {
            sent,
            received,
            send_bytes_per_second: rate(sent, self.traffic.sent),
            receive_bytes_per_second: rate(received, self.traffic.received),
            gateways,
        };
        // A gateway may have reconnected since an identical traffic event.
        for (id, sent, received) in &next.gateways {
            if let Some(rt) = self.runtimes.get_mut(id) {
                rt.sent_bytes = *sent;
                rt.received_bytes = *received;
            }
        }
        if !first && self.traffic == next {
            return None;
        }
        self.traffic = next;
        Some(json!({
            "totalSentBytes": sent,
            "totalReceivedBytes": received,
            "sendBytesPerSecond": self.traffic.send_bytes_per_second,
            "receiveBytesPerSecond": self.traffic.receive_bytes_per_second,
            "gateways": self.traffic.gateways.iter().map(|(id,sent,received)| json!({
                "gatewayId": id, "sentBytes": sent, "receivedBytes": received,
            })).collect::<Vec<_>>(),
        }))
    }

    fn abort_watchers(&mut self) {
        for task in [
            &mut self.traffic_task,
            &mut self.proxy_watch_task,
            &mut self.tun_watch_task,
        ] {
            if let Some(handle) = task.take() {
                handle.abort();
            }
        }
    }

    fn sync_phase_with_proxy(&mut self) {
        self.phase = if self.proxy_id.is_some() {
            GlobalProxyPhase::Running
        } else {
            GlobalProxyPhase::Stopped
        };
    }

    fn clear_tun_lease(&mut self) {
        self.tun_lease = None;
        self.tun_control_addresses.clear();
        self.tun_phase = TakeoverPhase::Off;
    }

    fn clear_system_proxy_lease(&mut self) {
        self.system_proxy_lease = None;
        self.chained_upstream = None;
        self.system_proxy_phase = TakeoverPhase::Off;
    }

    fn tun_active(&self) -> bool {
        self.tun_phase == TakeoverPhase::Active && self.tun_lease.is_some()
    }

    fn needs_restore_cleanup(&self) -> bool {
        self.system_proxy_phase == TakeoverPhase::RestoreFailed
            || self.tun_phase == TakeoverPhase::RestoreFailed
    }

    fn restore_error(&self) -> Option<String> {
        if self.tun_phase == TakeoverPhase::RestoreFailed {
            Some(
                self.tun_error
                    .clone()
                    .unwrap_or_else(|| "恢复虚拟网卡路由或 DNS 失败，请重试停止代理".into()),
            )
        } else if self.system_proxy_phase == TakeoverPhase::RestoreFailed {
            Some(
                self.system_proxy_error
                    .clone()
                    .unwrap_or_else(|| "恢复系统代理失败，请重试停止代理".into()),
            )
        } else {
            None
        }
    }
}

pub(crate) struct DynamicProxyManager {
    hub: Weak<DaemonHub>,
    self_ref: Weak<Self>,
    engine: Arc<dyn ProxyEngineBackend>,
    system_proxy: Arc<dyn SystemProxyBackend>,
    proxy_tun: Arc<dyn ProxyTunBackend>,
    inner: Mutex<ProxyInner>,
    op_lock: Mutex<()>,
    cancels: StdMutex<CancelRegistry>,
}

impl DynamicProxyManager {
    pub(crate) fn new(hub: Weak<DaemonHub>) -> Arc<Self> {
        Self::with_backends(
            hub,
            Arc::new(RustProxyEngineBackend),
            DesktopSystemProxyBackend::shared(),
            DesktopProxyTunBackend::shared(),
        )
    }

    pub(crate) fn with_backends(
        hub: Weak<DaemonHub>,
        engine: Arc<dyn ProxyEngineBackend>,
        system_proxy: Arc<dyn SystemProxyBackend>,
        proxy_tun: Arc<dyn ProxyTunBackend>,
    ) -> Arc<Self> {
        Arc::new_cyclic(|weak| Self {
            hub,
            self_ref: weak.clone(),
            engine,
            system_proxy,
            proxy_tun,
            inner: Mutex::new(ProxyInner::default()),
            op_lock: Mutex::new(()),
            cancels: StdMutex::new(CancelRegistry::default()),
        })
    }

    pub(crate) async fn status_snapshot(&self) -> Value {
        let guard = self.inner.lock().await;
        self.build_snapshot_from(&guard, false)
    }

    fn build_snapshot_from(&self, inner: &ProxyInner, config_changed: bool) -> Value {
        json!({
            "phase": inner.phase,
            "error": inner.error,
            "systemProxyPhase": inner.system_proxy_phase,
            "systemProxyError": inner.system_proxy_error,
            "chainedUpstream": inner.chained_upstream,
            "tunPhase": inner.tun_phase,
            "tunError": inner.tun_error,
            "tunInstallation": inner.tun_installation,
            "tunInstallationAction": inner.tun_installation_action,
            "systemProxySupported": self.system_proxy.is_supported(),
            "tunSupported": self.proxy_tun.is_supported(),
            "sharedNetworkHelper": self.system_proxy.shares_network_helper(),
            "totalSentBytes": inner.traffic.sent,
            "totalReceivedBytes": inner.traffic.received,
            "sendBytesPerSecond": inner.traffic.send_bytes_per_second,
            "receiveBytesPerSecond": inner.traffic.receive_bytes_per_second,
            "runtimes": inner.runtimes,
            "config": inner.config,
            "configChanged": config_changed,
        })
    }

    async fn publish_status(&self, config_changed: bool) -> Result<Value, IpcError> {
        self.emit_state(config_changed).await;
        // The reply reflects changes during notification, and never carries
        // the event-only configChanged flag.
        Ok(self.status_snapshot().await)
    }

    async fn emit_state(&self, config_changed: bool) {
        if let Some(hub) = self.hub.upgrade() {
            self.publish(&hub, config_changed, true).await;
        }
    }

    async fn publish(&self, hub: &DaemonHub, config_changed: bool, refresh_tray: bool) {
        // Always acquire hub state before proxy state. Drop both before I/O.
        let snap = {
            let mut state = hub.state.write().await;
            let inner = self.inner.lock().await;
            self.write_tray_summary(&mut state, &inner);
            drop(state);
            self.build_snapshot_from(&inner, config_changed)
        };
        if refresh_tray {
            hub.refresh_tray().await;
        }
        hub.send_event_to_ui("proxy.state", snap).await;
    }

    pub(crate) async fn update_tray_summary(&self, hub: &DaemonHub) {
        let mut state = hub.state.write().await;
        let inner = self.inner.lock().await;
        self.write_tray_summary(&mut state, &inner);
    }

    fn write_tray_summary(&self, state: &mut DaemonState, inner: &ProxyInner) {
        let cfg = &inner.config;
        let lang = super::tray_menu::Lang::from_code(&state.settings.language_code);
        let mut connected = 0;
        let mut failed = 0;
        for gw in targets_for_config(cfg, &state.gateways) {
            match inner.runtimes.get(&gw.id).map(|r| r.phase) {
                Some(ProxyGatewayPhase::Connected) => connected += 1,
                Some(ProxyGatewayPhase::Failed) => failed += 1,
                _ => {}
            }
        }

        let mut ordered = cfg
            .gateways
            .iter()
            .filter_map(|e| state.gateways.get(&e.gateway_id));
        let running = inner.phase == GlobalProxyPhase::Running;
        let busy = inner.phase.is_busy();
        let tray_entries = ordered
            .by_ref()
            .take(MAX_TRAY_GATEWAYS)
            .map(|gw| {
                let checked = cfg.gateway_selected(&gw.id);
                let gw_phase = inner.runtimes.get(&gw.id).map(|r| r.phase);
                let gw_busy = gw_phase.is_some_and(ProxyGatewayPhase::is_busy);
                let status = if !running || !checked {
                    None
                } else {
                    gw_phase.map(|p| match p {
                        ProxyGatewayPhase::Connected => lang.tr("已连接", "已連線", "Connected"),
                        ProxyGatewayPhase::Failed => lang.tr("已断开", "已中斷", "Disconnected"),
                        ProxyGatewayPhase::Connecting
                        | ProxyGatewayPhase::HostKeyPending
                        | ProxyGatewayPhase::Authenticating => {
                            lang.tr("连接中", "連線中", "Connecting")
                        }
                    })
                };
                let label = match status {
                    Some(s) => format!("{} · {s}", gw.name),
                    None => gw.name.clone(),
                };
                ProxyGatewayTrayEntry {
                    gateway_id: gw.id.clone(),
                    label,
                    checked,
                    enabled: !busy && !gw_busy,
                }
            })
            .collect();
        let overflow = ordered.count();

        let svc = &mut state.services;
        svc.proxy_configured = !cfg.gateways.is_empty()
            || inner.phase != GlobalProxyPhase::Stopped
            || inner.needs_restore_cleanup();
        svc.proxy_phase = Some(inner.phase);
        svc.proxy_system_supported = self.system_proxy.is_supported();
        svc.proxy_system_phase = Some(inner.system_proxy_phase);
        svc.proxy_system_enabled = cfg.auto_system_proxy;
        svc.proxy_tun_supported = self.proxy_tun.is_supported();
        svc.proxy_tun_installed = inner.tun_installation == TunInstallation::Installed;
        svc.proxy_tun_phase = Some(inner.tun_phase);
        svc.proxy_tun_enabled = cfg.tun_enabled;
        svc.proxy_mode = cfg.mode.clone();
        svc.proxy_http_port = cfg.http_enabled.then_some(cfg.http_port);
        svc.proxy_socks_port = cfg.socks5_enabled.then_some(cfg.socks5_port);
        svc.proxy_gateways_connected = connected;
        svc.proxy_gateways_failed = failed;
        svc.proxy_gateways = tray_entries;
        svc.proxy_gateways_overflow = overflow;
    }

    pub(crate) async fn inspect_tun_installation(&self) -> Result<Value, IpcError> {
        let state = self.proxy_tun.inspect_installation().await;
        self.inner.lock().await.tun_installation = state;
        self.publish_status(false).await
    }

    pub(crate) async fn change_tun_installation(&self, install: bool) -> Result<Value, IpcError> {
        let _op = self.op_lock.lock().await;
        {
            let mut guard = self.inner.lock().await;
            if guard.tun_installation_action.is_some() {
                return Ok(self.build_snapshot_from(&guard, false));
            }
            if guard.tun_phase != TakeoverPhase::Off || guard.tun_lease.is_some() {
                return Err(IpcError::new(
                    "tun_in_use",
                    "请先关闭虚拟网卡模式后再修改组件",
                ));
            }
            if self.system_proxy.shares_network_helper()
                && guard.system_proxy_phase != TakeoverPhase::Off
            {
                return Err(IpcError::new(
                    "network_helper_in_use",
                    "请先关闭系统代理和虚拟网卡后再修改网络助手",
                ));
            }
            guard.tun_installation_action = Some(if !install {
                TunInstallationAction::Uninstall
            } else if guard.tun_installation == TunInstallation::UpdateRequired {
                TunInstallationAction::Update
            } else {
                TunInstallationAction::Install
            });
        }
        self.emit_state(false).await;

        let lang = self.language_code().await;
        let res = if install {
            self.proxy_tun.install(lang).await
        } else {
            self.proxy_tun.uninstall(lang).await
        };

        let next_install = self.proxy_tun.inspect_installation().await;
        let mut config_changed = false;
        {
            let mut guard = self.inner.lock().await;
            guard.tun_installation = next_install;
            guard.tun_installation_action = None;
            if res.is_ok() && !install && guard.config.tun_enabled {
                guard.config.tun_enabled = false;
                config_changed = true;
            }
        }
        self.emit_state(config_changed).await;

        res?;
        Ok(self.status_snapshot().await)
    }

    pub(crate) async fn on_snapshot_updated(&self, hub: &DaemonHub, refresh_tray: bool) {
        let mut reconfigured_needed = false;
        {
            let state = hub.state.read().await;
            let mut inner = self.inner.lock().await;
            if !inner.has_explicit_config && inner.phase == GlobalProxyPhase::Stopped {
                if let Some(parsed) = state
                    .settings
                    .dynamic_proxy_config
                    .as_ref()
                    .and_then(|raw| SyncedGlobalDynamicProxyConfig::deserialize(raw).ok())
                {
                    inner.config = parsed.normalized();
                }
            }
            if inner.running() {
                for (id, rt) in &mut inner.runtimes {
                    let Some(LiveGateway::Page {
                        gateway,
                        host_snapshot,
                    }) = &mut rt.live
                    else {
                        continue;
                    };
                    match state.gateways.get(id) {
                        Some(gw) if gw == host_snapshot.as_ref() => continue,
                        Some(gw) => {
                            *gateway = gw.page_gateway(std::mem::take(&mut gateway.token));
                            (**host_snapshot).clone_from(gw);
                        }
                        None => rt.live = None,
                    }
                    reconfigured_needed = true;
                }
            }
        }

        if reconfigured_needed {
            let _op = self.op_lock.lock().await;
            if let Err(err) = self.reconfigure_running_locked().await {
                self.inner.lock().await.error = Some(err.message);
            }
            self.publish(hub, false, refresh_tray).await;
        } else {
            self.update_tray_summary(hub).await;
            if refresh_tray {
                hub.refresh_tray().await;
            }
        }
    }

    pub(crate) async fn sync_config(
        &self,
        raw_config: SyncedGlobalDynamicProxyConfig,
    ) -> Result<Value, IpcError> {
        let next = raw_config.normalized();
        if let Err(msg) = next.validate(false) {
            return Err(IpcError::new("proxy_invalid_config", msg));
        }
        for entry in &next.gateways {
            for rule in &entry.rules {
                if let Err(msg) = rule.validate() {
                    return Err(IpcError::new("proxy_invalid_config", msg));
                }
            }
        }

        let _op = self.op_lock.lock().await;
        let prev = {
            let mut inner = self.inner.lock().await;
            if !inner.running() {
                inner.config = next;
                inner.has_explicit_config = true;
                inner.error = None;
                drop(inner);
                return self.publish_status(false).await;
            }
            inner.config.clone()
        };

        if next.mode == "rule" {
            for entry in next.gateways.iter().filter(|e| e.enabled) {
                if entry.rules.len() < prev.rules_for(&entry.gateway_id).len() {
                    return Err(IpcError::new(
                        "proxy_rule_in_use",
                        "请先停用网关或停止代理再移除规则",
                    ));
                }
            }
        }

        let tun_active = self.inner.lock().await.tun_active();
        let reuse = tun_active && self.controls_are_pinned(&next).await;
        let mut published_tun = false;
        let mut published_listener = false;
        let result: Result<(), IpcError> = async {
            // A changed first hop requires new pins before binding the
            // listener. Pure edits can bind first and skip DNS resolution.
            if tun_active && !reuse {
                self.reconfigure_tun_locked(Some(&next), &[], false).await?;
                published_tun = true;
            }
            self.sync_rust_routes_locked(Some(&next), None, None)
                .await?;
            published_listener = true;
            if reuse {
                self.reconfigure_tun_locked(Some(&next), &[], true).await?;
            }
            Ok(())
        }
        .await;
        if let Err(err) = result {
            if published_tun {
                self.restore_tun_routes_locked(&prev, true).await;
            }
            if published_listener || published_tun {
                if let Err(rollback) = self.sync_rust_routes_locked(None, None, None).await {
                    self.inner.lock().await.error = Some(rollback.message);
                }
            }
            self.emit_state(false).await;
            return Err(err);
        }
        {
            let mut inner = self.inner.lock().await;
            inner.config = next;
            inner.has_explicit_config = true;
        }
        self.publish_status(false).await
    }

    pub(crate) async fn start(
        &self,
        config_override: Option<SyncedGlobalDynamicProxyConfig>,
        allow_prompt: bool,
        mut override_chains: HashMap<String, OverrideConnectChain>,
        failed_gateways: HashSet<String>,
    ) -> Result<Value, IpcError> {
        let _op = self.op_lock.lock().await;
        {
            let mut inner = self.inner.lock().await;
            if inner.phase != GlobalProxyPhase::Stopped {
                return Ok(self.build_snapshot_from(&inner, false));
            }
            if let Some(message) = inner.restore_error() {
                return Err(IpcError::new("proxy_restore_required", message));
            }
            if let Some(cfg) = config_override {
                inner.config = cfg.normalized();
                inner.has_explicit_config = true;
            }
            if let Err(msg) = inner.config.validate(true) {
                inner.error = Some(msg.clone());
                drop(inner);
                self.emit_state(false).await;
                return Err(IpcError::new("proxy_invalid_config", msg));
            }
        }

        let Some(hub) = self.hub.upgrade() else {
            return Err(IpcError::new("daemon_stopped", "本地服务已停止"));
        };
        if hub.is_shutting_down() {
            return Err(IpcError::new("daemon_stopped", "本地服务正在退出"));
        }
        let all_gateways = hub.state.read().await.gateways.clone();
        let (cfg, targets) = {
            let inner = self.inner.lock().await;
            let targets = targets_for_config(&inner.config, &all_gateways);
            if inner.config.mode == "global" && targets.is_empty() {
                drop(inner);
                self.inner.lock().await.error = Some("全局模式所选网关不存在".into());
                self.emit_state(false).await;
                return Err(IpcError::new(
                    "proxy_invalid_config",
                    "全局模式所选网关不存在",
                ));
            }
            (inner.config.clone(), targets)
        };

        let start_cancel = self.cancels.lock().unwrap().begin_start();
        {
            let mut inner = self.inner.lock().await;
            inner.phase = GlobalProxyPhase::Starting;
            inner.error = None;
            inner.system_proxy_error = None;
            inner.tun_error = None;
            inner.traffic = TrafficSample::default();
            inner.runtimes.clear();
        }
        self.emit_state(false).await;

        let res = self
            .start_inner(
                cfg,
                &targets,
                &all_gateways,
                allow_prompt,
                &mut override_chains,
                &failed_gateways,
                start_cancel,
            )
            .await;

        self.cancels.lock().unwrap().start_cancel = None;

        match res {
            Ok(()) => self.publish_status(false).await,
            Err(err) => {
                let _ = self.release_listener(true).await;
                self.inner.lock().await.error = Some(err.message.clone());
                self.emit_state(false).await;
                Err(err)
            }
        }
    }

    #[allow(clippy::too_many_arguments)]
    async fn start_inner(
        &self,
        cfg: SyncedGlobalDynamicProxyConfig,
        targets: &[&SyncedHost],
        all_gateways: &HashMap<String, SyncedHost>,
        allow_prompt: bool,
        override_chains: &mut HashMap<String, OverrideConnectChain>,
        failed_gateways: &HashSet<String>,
        cancel: CancellationToken,
    ) -> Result<(), IpcError> {
        let mut prepared_sp: Option<Arc<dyn SystemProxyLeaseHandle>> = None;
        let mut preview_upstream: Option<UpstreamProxyConfig> = None;
        if cfg.auto_system_proxy {
            if !self.system_proxy.is_supported() {
                return Err(IpcError::new(
                    "proxy_unsupported",
                    "当前平台不支持自动设置系统代理",
                ));
            }
            self.inner.lock().await.system_proxy_phase = TakeoverPhase::Enabling;
            self.emit_state(false).await;
            let lease = self
                .system_proxy
                .prepare(cfg.to_port_spec(), cfg.tun_enabled)
                .await?;
            preview_upstream = lease.chained_upstream();
            prepared_sp = Some(lease.clone());
            let mut inner = self.inner.lock().await;
            inner.system_proxy_lease = Some(lease);
            inner.chained_upstream = preview_upstream.clone();
        }
        check_cancelled(&cancel)?;

        let prepare_hosts =
            async |lease: &dyn ProxyTunLeaseHandle, upstream: Option<&UpstreamProxyConfig>| {
                let hosts = collect_control_hosts(
                    targets,
                    all_gateways,
                    upstream,
                    &[],
                    self.inner.lock().await.ssh_controls(),
                );
                lease.prepare_control_hosts(&hosts).await
            };

        let mut prepared_tun: Option<Arc<dyn ProxyTunLeaseHandle>> = None;
        if cfg.tun_enabled {
            if !self.proxy_tun.is_supported() {
                return Err(IpcError::new(
                    "tun_unsupported",
                    "当前平台暂不支持虚拟网卡模式",
                ));
            }
            if self.inner.lock().await.tun_installation_action.is_some() {
                return Err(IpcError::new(
                    "tun_busy",
                    "正在变更虚拟网卡组件，请稍后再试",
                ));
            }
            self.inner.lock().await.tun_phase = TakeoverPhase::Enabling;
            self.emit_state(false).await;
            let spec = build_tun_spec(&cfg, targets, false);
            let lang = self.language_code().await;
            let lease = self.proxy_tun.prepare_global(&spec, lang).await?;
            let pinned = prepare_hosts(lease.as_ref(), preview_upstream.as_ref()).await?;
            prepared_tun = Some(lease.clone());
            let mut inner = self.inner.lock().await;
            inner.tun_lease = Some(lease);
            inner.tun_control_addresses = pinned;
        }
        check_cancelled(&cancel)?;

        for &host in targets {
            check_cancelled(&cancel)?;
            if failed_gateways.contains(&host.id) {
                self.inner.lock().await.runtimes.insert(
                    host.id.clone(),
                    GatewayRuntimeState::failed(&host.id, "未完成网关认证或凭据缺失"),
                );
                if cfg.mode == "global" {
                    return Err(IpcError::new(
                        "ssh_credentials_unavailable",
                        "未完成网关认证或凭据缺失",
                    ));
                }
                continue;
            }
            let override_chain = override_chains.remove(&host.id);
            let ok = self
                .connect_gateway_locked(host, allow_prompt, override_chain, Some(&cancel), None)
                .await?;
            if !ok && cfg.mode == "global" {
                return Err(self.inner.lock().await.gateway_error(&host.id));
            }
        }
        check_cancelled(&cancel)?;

        // Refresh control hosts if actual SSH first-hop differs.
        if let Some(tun_lease) = &prepared_tun {
            let needs_repin = {
                let inner = self.inner.lock().await;
                let mut controls = inner.ssh_controls();
                controls.any(|host| {
                    !inner
                        .tun_control_addresses
                        .contains_key(&normalize_control_hostname(host))
                })
            };
            if needs_repin {
                let pinned = prepare_hosts(tun_lease.as_ref(), preview_upstream.as_ref()).await?;
                self.inner.lock().await.tun_control_addresses = pinned;
                check_cancelled(&cancel)?;
            }
        }

        let engine_payload = async |upstream: Option<&UpstreamProxyConfig>| {
            let inner = self.inner.lock().await;
            build_engine_payload(&cfg, targets, &inner, upstream, prepared_tun.is_some())
        };
        let (engine_json, bindings) = engine_payload(preview_upstream.as_ref()).await;
        let proxy_id = self
            .engine
            .start_multi(engine_json, bindings)
            .await
            .map_err(|msg| IpcError::new("proxy_start_failed", msg))?;
        self.inner.lock().await.proxy_id = Some(proxy_id);
        check_cancelled(&cancel)?;

        if let Some(tun_lease) = &prepared_tun {
            tun_lease.enable(cancel.clone()).await?;
            check_cancelled(&cancel)?;
            {
                let mut inner = self.inner.lock().await;
                inner.tun_phase = TakeoverPhase::Active;
            }
            self.spawn_tun_watcher(tun_lease.clone()).await;
        }

        if let Some(sp_lease) = &prepared_sp {
            let applied_upstream = sp_lease.apply().await?;
            if applied_upstream != preview_upstream {
                if let Some(tun_lease) = &prepared_tun {
                    let pinned =
                        prepare_hosts(tun_lease.as_ref(), applied_upstream.as_ref()).await?;
                    self.inner.lock().await.tun_control_addresses = pinned;
                }
                let (next_json, next_bindings) = engine_payload(applied_upstream.as_ref()).await;
                self.engine
                    .update_routes(proxy_id, next_json, next_bindings)
                    .await
                    .map_err(|msg| IpcError::new("proxy_update_failed", msg))?;
            }
            let mut inner = self.inner.lock().await;
            inner.chained_upstream = applied_upstream;
            inner.system_proxy_phase = TakeoverPhase::Active;
        }
        check_cancelled(&cancel)?;

        self.inner.lock().await.phase = GlobalProxyPhase::Running;
        self.spawn_proxy_watcher(proxy_id).await;
        self.spawn_traffic_poller(proxy_id).await;
        Ok(())
    }

    pub(crate) fn cancel_start(&self) {
        if let Some(token) = &self.cancels.lock().unwrap().start_cancel {
            token.cancel();
        }
    }

    pub(crate) async fn stop(&self) -> Result<Value, IpcError> {
        self.cancel_start();
        let stopping = {
            let reg = self.cancels.lock().unwrap();
            if let Some(token) = &reg.route_update_cancel {
                token.cancel();
            }
            reg.stopping
                .as_ref()
                .filter(|rx| rx.has_changed().is_ok())
                .cloned()
        };
        // An active stop owns the only sender. Its drop wakes all followers.
        if let Some(mut done) = stopping {
            let _ = done.changed().await;
            return Ok(self.status_snapshot().await);
        }
        let _op = self.op_lock.lock().await;
        let (tx, rx) = watch::channel(());
        self.cancels.lock().unwrap().stopping = Some(rx);
        let res = self.stop_locked().await;
        self.cancels.lock().unwrap().stopping = None;
        drop(tx);

        res?;
        Ok(self.status_snapshot().await)
    }

    async fn stop_locked(&self) -> Result<(), IpcError> {
        {
            let mut inner = self.inner.lock().await;
            if inner.phase == GlobalProxyPhase::Stopped && !inner.needs_restore_cleanup() {
                return Ok(());
            }
            inner.phase = GlobalProxyPhase::Stopping;
            inner.abort_watchers();
        }
        self.emit_state(false).await;
        self.release_listener(false).await?;
        {
            let mut inner = self.inner.lock().await;
            inner.runtimes.clear();
            inner.phase = GlobalProxyPhase::Stopped;
            inner.traffic.send_bytes_per_second = 0;
            inner.traffic.receive_bytes_per_second = 0;
            inner.traffic.gateways = Vec::new();
            inner.error = None;
        }
        self.emit_state(false).await;
        Ok(())
    }

    // A normal stop publishes each step and stops at the first failure.
    // Startup rollback attempts both restorations and preserves the cause.
    async fn release_listener(&self, rollback: bool) -> Result<(), IpcError> {
        let (tun, system) = {
            let inner = self.inner.lock().await;
            (inner.tun_lease.clone(), inner.system_proxy_lease.clone())
        };
        if let Some(lease) = tun {
            if !rollback {
                self.inner.lock().await.tun_phase = TakeoverPhase::Disabling;
                self.emit_state(false).await;
            }
            match self.restore_tun(lease).await {
                Ok(()) => {
                    let mut inner = self.inner.lock().await;
                    inner.clear_tun_lease();
                    if !rollback {
                        inner.tun_error = None;
                    }
                }
                Err(err) if !rollback => return Err(err),
                Err(_) => {}
            }
        } else if rollback {
            self.inner.lock().await.clear_tun_lease();
        }
        if let Some(lease) = system {
            if !rollback {
                self.inner.lock().await.system_proxy_phase = TakeoverPhase::Disabling;
                self.emit_state(false).await;
            }
            match self.restore_system_proxy(lease).await {
                Ok(()) => {
                    let mut inner = self.inner.lock().await;
                    inner.clear_system_proxy_lease();
                    if !rollback {
                        inner.system_proxy_error = None;
                    }
                }
                Err(err) if !rollback => return Err(err),
                Err(_) => {}
            }
        } else if rollback {
            self.inner.lock().await.clear_system_proxy_lease();
        }

        let proxy_id = {
            let mut inner = self.inner.lock().await;
            if rollback {
                if inner.needs_restore_cleanup() {
                    inner.sync_phase_with_proxy();
                    return Ok(());
                }
                inner.abort_watchers();
            }
            inner.proxy_id.take()
        };
        if let Some(id) = proxy_id {
            self.engine.stop_proxy(id).await;
        }
        let connections: Vec<_> = self
            .inner
            .lock()
            .await
            .runtimes
            .values_mut()
            .filter_map(|rt| rt.live.take())
            .collect();
        for conn in connections {
            self.disconnect(conn).await;
        }
        if rollback {
            self.inner.lock().await.phase = GlobalProxyPhase::Stopped;
        }
        Ok(())
    }

    async fn restore_tun(&self, lease: Arc<dyn ProxyTunLeaseHandle>) -> Result<(), IpcError> {
        if let Err(err) = lease.restore().await {
            let mut inner = self.inner.lock().await;
            inner.tun_lease = Some(lease);
            inner.tun_phase = TakeoverPhase::RestoreFailed;
            inner.tun_error = Some(err.message.clone());
            return self.restore_failed(inner, err.message).await;
        }
        Ok(())
    }

    async fn restore_system_proxy(
        &self,
        lease: Arc<dyn SystemProxyLeaseHandle>,
    ) -> Result<(), IpcError> {
        if let Err(err) = lease.restore().await {
            let mut inner = self.inner.lock().await;
            inner.system_proxy_lease = Some(lease);
            inner.system_proxy_phase = TakeoverPhase::RestoreFailed;
            inner.system_proxy_error = Some(err.message.clone());
            return self.restore_failed(inner, err.message).await;
        }
        Ok(())
    }

    async fn restore_failed(
        &self,
        mut inner: tokio::sync::MutexGuard<'_, ProxyInner>,
        message: String,
    ) -> Result<(), IpcError> {
        if inner.phase == GlobalProxyPhase::Stopping {
            inner.sync_phase_with_proxy();
        }
        let rolling_back = inner.phase == GlobalProxyPhase::Starting;
        drop(inner);
        if !rolling_back {
            self.emit_state(false).await;
        }
        Err(IpcError::new("proxy_restore_failed", message))
    }

    pub(crate) async fn set_routing_mode(
        &self,
        mode: &str,
        global_gateway_id: Option<String>,
        allow_prompt: bool,
        mut override_chains: HashMap<String, OverrideConnectChain>,
    ) -> Result<Value, IpcError> {
        let _op = self.op_lock.lock().await;
        let normalized_mode = if mode == "global" { "global" } else { "rule" };
        let (prev, next, tun_active) = {
            let mut inner = self.inner.lock().await;
            let prev = &inner.config;
            let chosen = global_gateway_id
                .and_then(|s| (!s.trim().is_empty()).then(|| s.trim().to_owned()))
                .or_else(|| prev.global_gateway_id.clone())
                .or_else(|| prev.gateways.first().map(|g| g.gateway_id.clone()));
            if normalized_mode == "global" && chosen.as_deref().is_none_or(str::is_empty) {
                return Err(IpcError::new(
                    "proxy_invalid_config",
                    "请先添加至少一个网关",
                ));
            }
            let mut next = prev.clone();
            next.mode = normalized_mode.to_owned();
            next.global_gateway_id = chosen;
            inner.has_explicit_config = true;
            inner.error = None;
            if !inner.running() {
                inner.config = next;
                drop(inner);
                return self.publish_status(false).await;
            }
            (inner.config.clone(), next, inner.tun_active())
        };

        let Some(hub) = self.hub.upgrade() else {
            return Err(IpcError::new("daemon_stopped", "本地服务已停止"));
        };
        let target_hosts: Vec<_> = targets_for_config(&next, &hub.state.read().await.gateways)
            .into_iter()
            .cloned()
            .collect();
        let mut attempted = Vec::new();
        let mut published_tun = false;
        let result: Result<(), IpcError> = async {
            if tun_active && next.mode == "global" && target_hosts.is_empty() {
                return Err(IpcError::new("ssh_gateway_unavailable", "所选网关已不存在"));
            }
            for host in &target_hosts {
                let connected = self
                    .inner
                    .lock()
                    .await
                    .runtimes
                    .get(&host.id)
                    .is_some_and(|r| r.phase == ProxyGatewayPhase::Connected);
                if connected {
                    continue;
                }
                // Keep the previous capture scope while waiting for credentials
                // or host key review. Only protect the new control connection.
                attempted.push(host.id.as_str());
                let ready = self
                    .connect_gateway_locked(
                        host,
                        allow_prompt,
                        override_chains.remove(&host.id),
                        None,
                        tun_active.then_some(&prev),
                    )
                    .await?;
                if !ready && tun_active && next.mode == "global" {
                    return Err(self.inner.lock().await.gateway_error(&host.id));
                }
            }
            if tun_active {
                let reuse = self.controls_are_pinned(&next).await;
                self.reconfigure_tun_locked(Some(&next), &[], reuse).await?;
                published_tun = true;
            }
            self.sync_rust_routes_locked(Some(&next), None, None)
                .await?;
            let mut inner = self.inner.lock().await;
            inner.config = next;
            if tun_active {
                for id in &attempted {
                    if let Some(rt) = inner.runtimes.get_mut(*id) {
                        if rt.phase == ProxyGatewayPhase::Connecting {
                            rt.phase = ProxyGatewayPhase::Connected;
                        }
                    }
                }
            }
            Ok(())
        }
        .await;
        if let Err(err) = result {
            self.rollback_gateway_change_locked(&attempted, prev, &err.message, published_tun)
                .await;
            self.emit_state(false).await;
            return Err(err);
        }
        self.publish_status(false).await
    }

    pub(crate) async fn add_gateway(
        &self,
        gateway_id: &str,
        insert_at: Option<usize>,
        enabled: bool,
        rules: Vec<SyncedProxyRule>,
        allow_prompt: bool,
        override_chain: Option<OverrideConnectChain>,
    ) -> Result<Value, IpcError> {
        for rule in &rules {
            if let Err(msg) = rule.validate() {
                return Err(IpcError::new("proxy_invalid_config", msg));
            }
        }
        let Some(hub) = self.hub.upgrade() else {
            return Err(IpcError::new("daemon_stopped", "本地服务已停止"));
        };
        let host = {
            let state = hub.state.read().await;
            state
                .gateways
                .get(gateway_id)
                .cloned()
                .ok_or_else(|| IpcError::new("ssh_gateway_unavailable", "所选网关已不存在"))?
        };

        let _op = self.op_lock.lock().await;
        let (prev, added_new, running, activate) = {
            let mut inner = self.inner.lock().await;
            let prev = inner.config.clone();
            let next = &mut inner.config;
            let entries = &mut next.gateways;
            let existing_idx = entries.iter().position(|e| e.gateway_id == gateway_id);
            if let Some(idx) = existing_idx {
                if let Some(pos) = insert_at {
                    let moved = entries.remove(idx);
                    let target = pos.min(entries.len());
                    if target != idx {
                        entries.insert(target, moved);
                    }
                }
            } else {
                let target = insert_at.map_or(entries.len(), |p| p.min(entries.len()));
                entries.insert(
                    target,
                    SyncedProxyGatewayEntry {
                        gateway_id: gateway_id.to_owned(),
                        enabled,
                        rules,
                    },
                );
                if next.global_gateway_id.is_none() {
                    next.global_gateway_id = Some(gateway_id.to_owned());
                }
            }
            inner.has_explicit_config = true;
            (
                prev,
                existing_idx.is_none(),
                inner.running(),
                enabled && inner.config.mode == "rule",
            )
        };

        if running {
            if !added_new {
                self.sync_rust_routes_locked(None, None, None).await?;
            } else if activate {
                self.activate_gateway_locked(&host, prev, allow_prompt, override_chain)
                    .await?;
            }
        }
        self.publish_status(false).await
    }

    pub(crate) async fn remove_gateway(&self, gateway_id: &str) -> Result<Value, IpcError> {
        let _op = self.op_lock.lock().await;
        let (running, had_connection) = {
            let inner = self.inner.lock().await;
            let active = inner.phase != GlobalProxyPhase::Stopped || inner.needs_restore_cleanup();
            if active && inner.config.gateway_selected(gateway_id) {
                return Err(IpcError::new(
                    "proxy_gateway_in_use",
                    "网关正在用于动态代理，请先停用该网关或停止代理",
                ));
            }
            (
                inner.phase == GlobalProxyPhase::Running,
                inner
                    .runtimes
                    .get(gateway_id)
                    .is_some_and(|rt| rt.live.is_some()),
            )
        };
        if running {
            self.disconnect_gateway_locked(gateway_id).await;
        }
        let refresh = {
            let mut inner = self.inner.lock().await;
            if running {
                inner.runtimes.remove(gateway_id);
            }
            let cfg = &mut inner.config;
            cfg.gateways.retain(|entry| entry.gateway_id != gateway_id);
            if cfg.global_gateway_id.as_deref() == Some(gateway_id) {
                cfg.global_gateway_id = cfg.gateways.first().map(|e| e.gateway_id.clone());
            }
            inner.has_explicit_config = true;
            running && had_connection && inner.tun_active()
        };
        if refresh {
            self.reconfigure_running_locked().await?;
        }
        self.publish_status(false).await
    }

    pub(crate) async fn set_gateway_enabled(
        &self,
        gateway_id: &str,
        enabled: bool,
        allow_prompt: bool,
        override_chain: Option<OverrideConnectChain>,
    ) -> Result<Value, IpcError> {
        let _op = self.op_lock.lock().await;
        let (prev, affects_listener) = {
            let mut inner = self.inner.lock().await;
            let Some(idx) = inner
                .config
                .gateways
                .iter()
                .position(|e| e.gateway_id == gateway_id)
                .filter(|&idx| inner.config.gateways[idx].enabled != enabled)
            else {
                return Ok(self.build_snapshot_from(&inner, false));
            };
            let prev = inner.config.clone();
            inner.config.gateways[idx].enabled = enabled;
            inner.has_explicit_config = true;
            let affects_listener = inner.running()
                && (prev.mode != "global" || prev.global_gateway_id.as_deref() == Some(gateway_id));
            (prev, affects_listener)
        };
        if !affects_listener {
            return self.publish_status(false).await;
        }

        if enabled {
            let host = {
                let Some(hub) = self.hub.upgrade() else {
                    return Err(IpcError::new("daemon_stopped", "本地服务已停止"));
                };
                let state = hub.state.read().await;
                state.gateways.get(gateway_id).cloned()
            };
            let Some(host) = host else {
                return self.publish_status(false).await;
            };
            self.activate_gateway_locked(&host, prev, allow_prompt, override_chain)
                .await?;
        } else {
            self.disconnect_gateway_locked(gateway_id).await;
            let tun_active = {
                let mut inner = self.inner.lock().await;
                inner.runtimes.remove(gateway_id);
                inner.tun_active()
            };
            let step_res: Result<(), IpcError> = async {
                if tun_active {
                    // Fail closed before DNS/routes withdraw.
                    self.sync_rust_routes_locked(Some(&prev), None, None)
                        .await?;
                }
                self.reconfigure_running_locked().await
            }
            .await;
            if let Err(err) = step_res {
                self.rollback_gateway_change_locked(&[gateway_id], prev, &err.message, false)
                    .await;
                self.emit_state(false).await;
                return Err(err);
            }
        }
        self.publish_status(false).await
    }

    pub(crate) async fn reconnect_gateway(
        &self,
        gateway_id: &str,
        allow_prompt: bool,
        override_chain: Option<OverrideConnectChain>,
    ) -> Result<Value, IpcError> {
        let _op = self.op_lock.lock().await;
        let Some(hub) = self.hub.upgrade() else {
            return Err(IpcError::new("daemon_stopped", "本地服务已停止"));
        };
        let (prev, host) = {
            let state = hub.state.read().await;
            let inner = self.inner.lock().await;
            if !inner.running() {
                return Ok(self.build_snapshot_from(&inner, false));
            }
            let host = targets_for_config(&inner.config, &state.gateways)
                .into_iter()
                .find(|h| h.id == gateway_id)
                .cloned();
            (inner.config.clone(), host)
        };
        let Some(host) = host else {
            return Ok(self.status_snapshot().await);
        };
        self.activate_gateway_locked(&host, prev, allow_prompt, override_chain)
            .await?;
        self.publish_status(false).await
    }

    pub(crate) async fn set_system_proxy(&self, enabled: bool) -> Result<Value, IpcError> {
        let _op = self.op_lock.lock().await;
        self.set_system_proxy_locked(enabled, false).await
    }

    async fn set_system_proxy_locked(
        &self,
        enabled: bool,
        mark_config_changed: bool,
    ) -> Result<Value, IpcError> {
        let mut inner = self.inner.lock().await;
        if !inner.running() {
            inner.config.auto_system_proxy = enabled;
            inner.has_explicit_config = true;
            inner.system_proxy_error = None;
            drop(inner);
            return self.publish_status(mark_config_changed).await;
        }
        let current = inner.config.clone();
        let sp_active = inner.system_proxy_phase == TakeoverPhase::Active;
        drop(inner);
        if enabled {
            if sp_active {
                return Ok(self.status_snapshot().await);
            }
            if !self.system_proxy.is_supported() {
                let mut inner = self.inner.lock().await;
                inner.system_proxy_error = Some("当前平台不支持自动设置系统代理".into());
                drop(inner);
                self.emit_state(false).await;
                return Err(IpcError::new(
                    "proxy_unsupported",
                    "当前平台不支持自动设置系统代理",
                ));
            }
            {
                let mut inner = self.inner.lock().await;
                inner.system_proxy_phase = TakeoverPhase::Enabling;
                inner.system_proxy_error = None;
            }
            self.emit_state(false).await;

            self.apply_system_proxy_locked(
                current,
                SystemProxyChange::Enable {
                    mark_config_changed,
                },
            )
            .await
        } else {
            let mut next = current;
            next.auto_system_proxy = false;
            {
                let mut inner = self.inner.lock().await;
                inner.system_proxy_phase = TakeoverPhase::Disabling;
                inner.system_proxy_error = None;
            }
            self.emit_state(false).await;
            let existing = self.inner.lock().await.system_proxy_lease.clone();
            self.resume_without_system_proxy(existing, next, None, mark_config_changed)
                .await?;
            Ok(self.status_snapshot().await)
        }
    }

    async fn apply_system_proxy_locked(
        &self,
        mut current: SyncedGlobalDynamicProxyConfig,
        change: SystemProxyChange,
    ) -> Result<Value, IpcError> {
        let (replacing, notify) = match change {
            SystemProxyChange::Enable {
                mark_config_changed,
            } => (false, mark_config_changed),
            SystemProxyChange::ReplaceChain => (true, false),
        };
        let mut next = current.clone();
        if !replacing {
            next.auto_system_proxy = true;
        }
        let mut created_lease = None;
        let result: Result<(), IpcError> = async {
            let tun_active = self.inner.lock().await.tun_active();
            // A replacement already has an active capture scope. Only the first
            // activation needs to prepare rule-mode TUN before acquiring a lease.
            if !replacing && tun_active && next.mode == "rule" {
                self.reconfigure_tun_locked(Some(&next), &[], true).await?;
            }
            let lease = self
                .system_proxy
                .prepare(next.to_port_spec(), tun_active)
                .await?;
            let preview = lease.chained_upstream();
            created_lease = Some(lease.clone());
            if replacing || preview.is_some() {
                self.sync_rust_routes_locked(Some(&next), Some(preview.as_ref()), None)
                    .await?;
            }
            let applied = lease.apply().await?;
            {
                let mut inner = self.inner.lock().await;
                inner.system_proxy_lease = Some(lease);
                inner.chained_upstream = applied;
                if !replacing {
                    inner.config = next;
                    inner.has_explicit_config = true;
                }
            }
            self.reconfigure_running_locked().await?;
            let mut inner = self.inner.lock().await;
            inner.system_proxy_phase = TakeoverPhase::Active;
            if replacing {
                inner.system_proxy_error = None;
            }
            Ok(())
        }
        .await;
        if let Err(err) = result {
            if replacing {
                current.auto_system_proxy = false;
            }
            self.resume_without_system_proxy(
                created_lease,
                current,
                Some(err.message.clone()),
                replacing || notify,
            )
            .await?;
            return Err(err);
        }
        self.publish_status(notify).await
    }

    async fn resume_without_system_proxy(
        &self,
        lease: Option<Arc<dyn SystemProxyLeaseHandle>>,
        next: SyncedGlobalDynamicProxyConfig,
        error: Option<String>,
        mark_config_changed: bool,
    ) -> Result<(), IpcError> {
        if let Some(lease) = lease {
            self.restore_system_proxy(lease).await?;
        }
        {
            let mut inner = self.inner.lock().await;
            inner.clear_system_proxy_lease();
            inner.system_proxy_error = error;
            inner.config = next;
            inner.has_explicit_config = true;
        }
        // Refresh the listener even if restoring the TUN route failed.
        let tun_res = self.reconfigure_tun_locked(None, &[], false).await;
        let route_res = self.sync_rust_routes_locked(None, None, None).await;
        if let Err(err) = &tun_res {
            self.inner.lock().await.tun_error = Some(err.message.clone());
        }
        self.emit_state(mark_config_changed).await;
        tun_res.and(route_res)
    }

    pub(crate) async fn set_chain_system_proxy(&self, chain: bool) -> Result<Value, IpcError> {
        let _op = self.op_lock.lock().await;
        let mut inner = self.inner.lock().await;
        inner.config.chain_system_proxy = chain;
        inner.has_explicit_config = true;
        let Some(lease) = inner.system_proxy_lease.clone().filter(|_| {
            inner.phase == GlobalProxyPhase::Running
                && inner.system_proxy_phase == TakeoverPhase::Active
                && self.system_proxy.is_supported()
        }) else {
            drop(inner);
            return self.publish_status(false).await;
        };
        let next = inner.config.clone();
        inner.system_proxy_phase = TakeoverPhase::Disabling;
        drop(inner);
        self.emit_state(false).await;
        self.restore_system_proxy(lease).await?;
        {
            let mut inner = self.inner.lock().await;
            inner.system_proxy_lease = None;
            inner.chained_upstream = None;
            inner.system_proxy_phase = TakeoverPhase::Enabling;
        }
        self.emit_state(false).await;

        self.apply_system_proxy_locked(next, SystemProxyChange::ReplaceChain)
            .await
    }

    pub(crate) async fn set_tun_enabled(&self, enabled: bool) -> Result<Value, IpcError> {
        let _op = self.op_lock.lock().await;
        self.set_tun_enabled_locked(enabled, false).await
    }

    async fn set_tun_enabled_locked(
        &self,
        enabled: bool,
        mark_config_changed: bool,
    ) -> Result<Value, IpcError> {
        let mut inner = self.inner.lock().await;
        if enabled && !inner.config.http_enabled {
            inner.tun_error = Some("虚拟网卡模式需要启用 HTTP(S)".into());
            drop(inner);
            self.emit_state(false).await;
            return Err(IpcError::new(
                "tun_invalid_config",
                "虚拟网卡模式需要启用 HTTP(S)",
            ));
        }
        if !inner.running() {
            inner.config.tun_enabled = enabled;
            inner.has_explicit_config = true;
            inner.tun_error = None;
            drop(inner);
            return self.publish_status(mark_config_changed).await;
        }
        let mut next = inner.config.clone();
        next.tun_enabled = enabled;
        let tun_active = inner.tun_phase == TakeoverPhase::Active;
        let tun_lease = inner.tun_lease.clone();
        drop(inner);
        if enabled {
            if tun_active {
                return Ok(self.status_snapshot().await);
            }
            if !self.proxy_tun.is_supported() {
                self.inner.lock().await.tun_error = Some("当前平台暂不支持虚拟网卡模式".into());
                self.emit_state(false).await;
                return Err(IpcError::new(
                    "tun_unsupported",
                    "当前平台暂不支持虚拟网卡模式",
                ));
            }
            if self.inner.lock().await.tun_installation_action.is_some() {
                self.inner.lock().await.tun_error = Some("正在变更虚拟网卡组件，请稍后再试".into());
                self.emit_state(false).await;
                return Err(IpcError::new(
                    "tun_busy",
                    "正在变更虚拟网卡组件，请稍后再试",
                ));
            }
            let Some(hub) = self.hub.upgrade() else {
                return Err(IpcError::new("daemon_stopped", "本地服务已停止"));
            };
            let (spec, hosts) = {
                let state = hub.state.read().await;
                let targets = targets_for_config(&next, &state.gateways);
                let mut inner = self.inner.lock().await;
                let hosts = collect_control_hosts(
                    &targets,
                    &state.gateways,
                    inner.chained_upstream.as_ref(),
                    &[],
                    inner.ssh_controls(),
                );
                inner.tun_phase = TakeoverPhase::Enabling;
                inner.tun_error = None;
                (build_tun_spec(&next, &targets, false), hosts)
            };
            self.emit_state(false).await;

            let cancel = self.cancels.lock().unwrap().begin_start();

            let mut prepared: Option<Arc<dyn ProxyTunLeaseHandle>> = None;
            let res: Result<(), IpcError> = async {
                let lang = self.language_code().await;
                let lease = self.proxy_tun.prepare_global(&spec, lang).await?;
                prepared = Some(lease.clone());
                let pinned = lease.prepare_control_hosts(&hosts).await?;
                self.inner.lock().await.tun_control_addresses = pinned;
                self.sync_rust_routes_locked(Some(&next), None, Some(true))
                    .await?;
                check_cancelled(&cancel)?;
                lease.enable(cancel.clone()).await?;
                check_cancelled(&cancel)?;
                {
                    let mut inner = self.inner.lock().await;
                    inner.tun_lease = Some(lease.clone());
                    inner.tun_phase = TakeoverPhase::Active;
                    inner.config = next;
                    inner.has_explicit_config = true;
                }
                self.spawn_tun_watcher(lease).await;
                Ok(())
            }
            .await;
            self.cancels.lock().unwrap().start_cancel = None;

            match res {
                Ok(()) => self.publish_status(mark_config_changed).await,
                Err(err) => {
                    if let Some(lease) = prepared {
                        if self.restore_tun(lease).await.is_err() {
                            return Err(err);
                        }
                    }
                    {
                        let mut inner = self.inner.lock().await;
                        inner.tun_control_addresses.clear();
                        inner.tun_phase = TakeoverPhase::Off;
                        inner.tun_error = Some(err.message.clone());
                    }
                    let _ = self.sync_rust_routes_locked(None, None, Some(false)).await;
                    self.emit_state(false).await;
                    Err(err)
                }
            }
        } else {
            if let Some(lease) = &tun_lease {
                {
                    let mut inner = self.inner.lock().await;
                    inner.tun_phase = TakeoverPhase::Disabling;
                    inner.tun_error = None;
                }
                self.emit_state(false).await;
                self.restore_tun(lease.clone()).await?;
            }
            {
                let mut inner = self.inner.lock().await;
                if let Some(h) = inner.tun_watch_task.take() {
                    h.abort();
                }
                inner.clear_tun_lease();
                inner.tun_error = None;
                inner.config = next;
                inner.has_explicit_config = true;
            }
            if tun_lease.is_some() {
                self.sync_rust_routes_locked(None, None, Some(false))
                    .await?;
            }
            self.publish_status(mark_config_changed).await
        }
    }

    pub(crate) async fn handle_tray_toggle(&self) -> bool {
        let (phase, needs_restore) = {
            let inner = self.inner.lock().await;
            (inner.phase, inner.needs_restore_cleanup())
        };
        let result = if needs_restore || phase == GlobalProxyPhase::Running {
            self.stop().await
        } else if phase == GlobalProxyPhase::Starting {
            self.cancel_start();
            return true;
        } else if phase == GlobalProxyPhase::Stopping {
            return true;
        } else {
            self.start(None, false, HashMap::new(), HashSet::new())
                .await
        };
        self.tray_result(result).await
    }

    pub(crate) async fn handle_tray_toggle_system_proxy(&self) -> bool {
        let enabled = !self.inner.lock().await.config.auto_system_proxy;
        let result = {
            let _op = self.op_lock.lock().await;
            self.set_system_proxy_locked(enabled, true).await
        };
        self.tray_result(result).await
    }

    pub(crate) async fn handle_tray_toggle_tun(&self) -> bool {
        let (enabled, installed, http_enabled) = {
            let inner = self.inner.lock().await;
            (
                !inner.config.tun_enabled,
                inner.tun_installation == TunInstallation::Installed,
                inner.config.http_enabled,
            )
        };
        if enabled && (!installed || !http_enabled) {
            return false;
        }
        let _op = self.op_lock.lock().await;
        self.tray_result(self.set_tun_enabled_locked(enabled, true).await)
            .await
    }

    pub(crate) async fn handle_tray_toggle_gateway(&self, gateway_id: &str) -> bool {
        let (global, currently_enabled) = {
            let inner = self.inner.lock().await;
            (
                inner.config.mode == "global",
                inner.config.gateway_selected(gateway_id),
            )
        };
        let res = if global {
            self.set_routing_mode("global", Some(gateway_id.to_owned()), false, HashMap::new())
                .await
        } else {
            self.set_gateway_enabled(gateway_id, !currently_enabled, false, None)
                .await
        };
        if res.is_ok() {
            self.emit_state(true).await;
        }
        self.tray_result(res).await
    }

    pub(crate) async fn shutdown(&self) {
        let _ = self.stop().await;
    }

    async fn tray_result(&self, result: Result<Value, IpcError>) -> bool {
        let Err(err) = result else {
            return true;
        };
        if let Some(hub) = self.hub.upgrade() {
            hub.send_event_to_ui(
                "tray.notice",
                json!({ "kind": "proxy_error", "ok": false, "message": err.message }),
            )
            .await;
        }
        false
    }

    async fn activate_gateway_locked(
        &self,
        host: &SyncedHost,
        previous: SyncedGlobalDynamicProxyConfig,
        allow_prompt: bool,
        override_chain: Option<OverrideConnectChain>,
    ) -> Result<(), IpcError> {
        let step_res: Result<(), IpcError> = async {
            let ready = self
                .connect_gateway_locked(host, allow_prompt, override_chain, None, Some(&previous))
                .await?;
            // Fail closed even if auth failed.
            self.sync_rust_routes_locked(None, None, None).await?;
            let needs_update = {
                let inner = self.inner.lock().await;
                inner.tun_active() && inner.config != previous
            };
            if needs_update {
                self.reconfigure_tun_locked(None, &[], true).await?;
            }
            let mut inner = self.inner.lock().await;
            if ready {
                if let Some(rt) = inner.runtimes.get_mut(&host.id) {
                    rt.phase = ProxyGatewayPhase::Connected;
                }
            }
            Ok(())
        }
        .await;

        if let Err(err) = step_res {
            self.rollback_gateway_change_locked(&[&host.id], previous, &err.message, false)
                .await;
            return Err(err);
        }
        Ok(())
    }

    async fn rollback_gateway_change_locked(
        &self,
        attempted: &[&str],
        previous: SyncedGlobalDynamicProxyConfig,
        cause: &str,
        published_tun: bool,
    ) {
        for id in attempted {
            self.disconnect_gateway_locked(id).await;
        }
        let Some(hub) = self.hub.upgrade() else {
            return;
        };
        {
            let state = hub.state.read().await;
            let previous_targets = targets_for_config(&previous, &state.gateways);
            let mut inner = self.inner.lock().await;
            for &id in attempted {
                if previous_targets.iter().any(|h| h.id == id) {
                    inner
                        .runtimes
                        .insert(id.to_owned(), GatewayRuntimeState::failed(id, cause));
                } else {
                    inner.runtimes.remove(id);
                }
            }
            inner.config = previous.clone();
        }
        self.restore_tun_routes_locked(&previous, published_tun)
            .await;
        if let Err(err) = self.sync_rust_routes_locked(None, None, None).await {
            self.inner.lock().await.error = Some(err.message);
        }
    }

    async fn restore_tun_routes_locked(
        &self,
        previous: &SyncedGlobalDynamicProxyConfig,
        published_tun: bool,
    ) {
        let reuse = self.controls_are_pinned(previous).await;
        if let Err(err) = self
            .reconfigure_tun_locked(Some(previous), &[], reuse)
            .await
        {
            // Once the OS accepted a new scope, failing to restore it could
            // leave global capture active under a rule-mode listener.
            if published_tun && self.set_tun_enabled_locked(false, true).await.is_err() {
                return; // The lease is retained for a restore retry.
            }
            self.inner.lock().await.tun_error = Some(err.message);
        }
    }

    async fn connect_gateway_locked(
        &self,
        host: &SyncedHost,
        allow_prompt: bool,
        override_chain: Option<OverrideConnectChain>,
        outer_cancel: Option<&CancellationToken>,
        before_activation: Option<&SyncedGlobalDynamicProxyConfig>,
    ) -> Result<bool, IpcError> {
        self.disconnect_gateway_locked(&host.id).await;
        {
            let mut inner = self.inner.lock().await;
            inner.runtimes.insert(
                host.id.clone(),
                GatewayRuntimeState::new(&host.id, ProxyGatewayPhase::Connecting),
            );
        }
        self.emit_state(false).await;

        let Some(hub) = self.hub.upgrade() else {
            return Ok(false);
        };
        if let Some(prev_cfg) = before_activation {
            let tun_active = self.inner.lock().await.tun_phase == TakeoverPhase::Active;
            if tun_active {
                let extra = {
                    let state = hub.state.read().await;
                    resolve_gateway_control_hostname(&state.gateways, &host.id)
                        .unwrap_or_else(|| host.hostname.clone())
                };
                self.reconfigure_tun_locked(Some(prev_cfg), &[extra], false)
                    .await?;
            }
        }

        // During startup all gateways use the active start's token. A
        // standalone reconnect owns that same slot for just this call.
        let gw_cancel = outer_cancel
            .cloned()
            .unwrap_or_else(|| self.cancels.lock().unwrap().begin_start());
        let result = self
            .connect_gateway_inner(
                host,
                allow_prompt,
                override_chain,
                gw_cancel,
                before_activation,
            )
            .await;

        if outer_cancel.is_none() {
            self.cancels.lock().unwrap().start_cancel = None;
        }
        result
    }

    async fn connect_gateway_inner(
        &self,
        host: &SyncedHost,
        allow_prompt: bool,
        override_chain: Option<OverrideConnectChain>,
        gw_cancel: CancellationToken,
        before_activation: Option<&SyncedGlobalDynamicProxyConfig>,
    ) -> Result<bool, IpcError> {
        let Some(hub) = self.hub.upgrade() else {
            return Ok(false);
        };
        let resolve = async |chain| {
            let state = hub.state.read().await;
            build_gateway_connect_target(&state, &host.id, chain)
        };
        let target = match resolve(override_chain).await {
            Err(ConnectError::Other { code, .. })
                if allow_prompt
                    && matches!(
                        code,
                        "ssh_credentials_unavailable" | "ssh_gateway_unavailable"
                    ) =>
            {
                let retry = match self.request_ui_gateway_credentials(&host.id).await {
                    Ok(chain) => resolve(chain).await,
                    Err(msg) => Err(ConnectError::other(code, msg)),
                };
                if gw_cancel.is_cancelled() {
                    return Ok(false);
                }
                retry
            }
            target => target,
        };
        let target = match target {
            Ok(target) if !gw_cancel.is_cancelled() => target,
            Ok(_) => return Ok(false),
            Err(err) => {
                let message = err.message();
                let message = if message.is_empty() {
                    "未完成网关认证或凭据缺失".into()
                } else {
                    message
                };
                self.inner.lock().await.runtimes.insert(
                    host.id.clone(),
                    GatewayRuntimeState::failed(&host.id, message),
                );
                return Ok(false);
            }
        };
        let live = match target {
            GatewayConnectTarget::Page(gateway) => {
                if gateway.server_host.is_empty() {
                    // A real token must never double as an authentication error.
                    self.inner.lock().await.runtimes.insert(
                        host.id.clone(),
                        GatewayRuntimeState::failed(&host.id, "未完成网关认证或凭据缺失"),
                    );
                    return Ok(false);
                }
                LiveGateway::Page {
                    gateway,
                    host_snapshot: Box::new(host.clone()),
                }
            }
            GatewayConnectTarget::Ssh(mut request) => {
                let control_hostname = request
                    .gateway_chain
                    .first()
                    .unwrap_or(&request.target)
                    .hostname
                    .clone();
                let normalized = normalize_control_hostname(&control_hostname);
                let tun_active = {
                    let inner = self.inner.lock().await;
                    inner.tun_phase == TakeoverPhase::Active
                        && !inner.tun_control_addresses.contains_key(&normalized)
                };
                if tun_active {
                    self.reconfigure_tun_locked(
                        before_activation,
                        std::slice::from_ref(&control_hostname),
                        false,
                    )
                    .await?;
                }
                {
                    let inner = self.inner.lock().await;
                    if let Some(ips) = inner.tun_control_addresses.get(&normalized) {
                        request.direct_addresses = ips.iter().map(ToString::to_string).collect();
                    }
                }

                let policy = if allow_prompt {
                    HostKeyPolicy::Interactive(self.make_host_key_confirm(&host.id))
                } else {
                    HostKeyPolicy::StrictTrustedOnly
                };

                match self
                    .engine
                    .connect_ssh_gateway(*request, policy, gw_cancel.clone())
                    .await
                {
                    Ok(connected) => {
                        if gw_cancel.is_cancelled() {
                            self.engine
                                .disconnect_ssh_gateway(connected.session_id)
                                .await;
                            return Ok(false);
                        }
                        hub.record_known_hosts(connected.newly_trusted).await;
                        LiveGateway::Ssh {
                            session_id: connected.session_id,
                            control_hostname,
                            monitor_task: self
                                .spawn_ssh_gateway_watcher(host.id.clone(), connected.session_id),
                        }
                    }
                    Err(err) => {
                        let mut rt = GatewayRuntimeState::failed(&host.id, err.message());
                        rt.host_key_failure = HostKeyReviewPayload::from_error(&err);
                        self.inner.lock().await.runtimes.insert(host.id.clone(), rt);
                        self.emit_state(false).await;
                        return Ok(false);
                    }
                }
            }
        };
        let phase = if before_activation.is_none() {
            ProxyGatewayPhase::Connected
        } else {
            ProxyGatewayPhase::Connecting
        };
        self.inner.lock().await.runtimes.insert(
            host.id.clone(),
            GatewayRuntimeState {
                live: Some(live),
                ..GatewayRuntimeState::new(&host.id, phase)
            },
        );
        Ok(true)
    }

    async fn request_ui_gateway_credentials(
        &self,
        gateway_id: &str,
    ) -> Result<Option<OverrideConnectChain>, String> {
        let Some(hub) = self.hub.upgrade() else {
            return Err("本地服务已停止".into());
        };
        let reply = hub
            .call_ui_callback(
                "ui.resolve_gateway_credentials",
                json!({ "gatewayId": gateway_id }),
                false,
                CREDENTIAL_RESOLVE_TIMEOUT,
            )
            .await
            .map_err(|e| e.message)?;
        if reply.get("cancelled").and_then(Value::as_bool) == Some(true) {
            return Err("未完成网关认证或凭据缺失".into());
        }
        reply
            .get("overrideChain")
            .filter(|v| !v.is_null())
            .map(OverrideConnectChain::deserialize)
            .transpose()
            .map_err(|_| "未完成网关认证或凭据缺失".to_owned())
    }

    fn make_host_key_confirm(&self, gateway_id: &str) -> HostKeyConfirmFn {
        let mgr_weak = self.self_ref.clone();
        let hub_weak = self.hub.clone();
        let gw_id = gateway_id.to_owned();
        Arc::new(move |prompt| {
            let mgr_weak = mgr_weak.clone();
            let hub_weak = hub_weak.clone();
            let gw_id = gw_id.clone();
            Box::pin(async move {
                let Some(hub) = hub_weak.upgrade() else {
                    return Ok(false);
                };
                if let Some(mgr) = mgr_weak.upgrade() {
                    {
                        let mut inner = mgr.inner.lock().await;
                        if let Some(rt) = inner.runtimes.get_mut(&gw_id) {
                            rt.phase = ProxyGatewayPhase::HostKeyPending;
                            rt.host_key_review = Some(HostKeyReviewPayload {
                                presented: (&prompt).into(),
                                trusted: None,
                            });
                        }
                    }
                    mgr.emit_state(false).await;
                }

                let res = hub
                    .call_ui_callback(
                        "ui.proxy_host_key_review",
                        json!({
                            "gatewayId": gw_id,
                            "hopHostId": prompt.host_id,
                            "hostname": prompt.hostname,
                            "port": prompt.port,
                            "keyType": prompt.key_type,
                            "fingerprint": prompt.fingerprint,
                        }),
                        false,
                        HOST_KEY_REVIEW_TIMEOUT,
                    )
                    .await;
                let approved =
                    res.is_ok_and(|reply| reply.get("approved") == Some(&Value::Bool(true)));

                if let Some(mgr) = mgr_weak.upgrade() {
                    {
                        let mut inner = mgr.inner.lock().await;
                        if let Some(rt) = inner.runtimes.get_mut(&gw_id) {
                            rt.host_key_review = None;
                            if approved {
                                rt.phase = ProxyGatewayPhase::Authenticating;
                            }
                        }
                    }
                    mgr.emit_state(false).await;
                }
                Ok(approved)
            })
        })
    }

    async fn disconnect_gateway_locked(&self, gateway_id: &str) {
        let live = self
            .inner
            .lock()
            .await
            .runtimes
            .get_mut(gateway_id)
            .and_then(|rt| rt.live.take());
        if let Some(live) = live {
            self.disconnect(live).await;
        }
    }

    async fn disconnect(&self, live: LiveGateway) {
        if let LiveGateway::Ssh {
            session_id,
            monitor_task,
            ..
        } = live
        {
            monitor_task.abort();
            self.engine.disconnect_ssh_gateway(session_id).await;
        }
    }

    async fn reconfigure_running_locked(&self) -> Result<(), IpcError> {
        self.reconfigure_tun_locked(None, &[], false).await?;
        self.sync_rust_routes_locked(None, None, None).await
    }

    async fn controls_are_pinned(&self, cfg: &SyncedGlobalDynamicProxyConfig) -> bool {
        let Some(hub) = self.hub.upgrade() else {
            return false;
        };
        let state = hub.state.read().await;
        let gateways = &state.gateways;
        let inner = self.inner.lock().await;
        let hosts: HashSet<_> = collect_control_hosts(
            &targets_for_config(cfg, gateways),
            gateways,
            inner.chained_upstream.as_ref(),
            &[],
            inner.ssh_controls(),
        )
        .iter()
        .map(|h| normalize_control_hostname(h))
        .filter(|h| !h.is_empty())
        .collect();
        hosts.len() == inner.tun_control_addresses.len()
            && hosts
                .iter()
                .all(|h| inner.tun_control_addresses.contains_key(h))
    }

    // Route refresh shares one cancellation slot under op_lock. Register the
    // token before starting the backend operation so stop() can interrupt it.
    async fn route_update<F: std::future::Future>(
        &self,
        start: impl FnOnce() -> F,
    ) -> Option<F::Output> {
        let cancel = CancellationToken::new();
        self.cancels.lock().unwrap().route_update_cancel = Some(cancel.clone());
        let result = tokio::select! {
            _ = cancel.cancelled() => None,
            out = start() => Some(out),
        };
        self.cancels.lock().unwrap().route_update_cancel = None;
        result
    }

    async fn reconfigure_tun_locked(
        &self,
        config_override: Option<&SyncedGlobalDynamicProxyConfig>,
        extra_control_hosts: &[String],
        keep_control_addresses: bool,
    ) -> Result<(), IpcError> {
        let Some(hub) = self.hub.upgrade() else {
            return Ok(());
        };
        let (lease, hosts, spec) = {
            let state = hub.state.read().await;
            let inner = self.inner.lock().await;
            let Some(lease) = inner.tun_lease.clone() else {
                return Ok(());
            };
            if inner.tun_phase != TakeoverPhase::Active || inner.phase == GlobalProxyPhase::Stopping
            {
                return Ok(());
            }
            let cfg = config_override.unwrap_or(&inner.config);
            let targets = targets_for_config(cfg, &state.gateways);
            let spec = build_tun_spec(cfg, &targets, keep_control_addresses);
            let hosts = collect_control_hosts(
                &targets,
                &state.gateways,
                inner.chained_upstream.as_ref(),
                extra_control_hosts,
                inner.ssh_controls(),
            );
            (lease, hosts, spec)
        };

        if let Some(addresses) = self
            .route_update(|| lease.reconfigure(&spec, &hosts))
            .await
            .transpose()?
        {
            self.inner.lock().await.tun_control_addresses = addresses;
        }
        Ok(())
    }

    // A chain replacement must distinguish the lease preview Some(None)
    // from the current upstream (None) before applying it.
    async fn sync_rust_routes_locked(
        &self,
        config_override: Option<&SyncedGlobalDynamicProxyConfig>,
        upstream_override: Option<Option<&UpstreamProxyConfig>>,
        tun_active_override: Option<bool>,
    ) -> Result<(), IpcError> {
        let Some(hub) = self.hub.upgrade() else {
            return Ok(());
        };
        let (proxy_id, engine_json, bindings) = {
            let state = hub.state.read().await;
            let inner = self.inner.lock().await;
            let Some(proxy_id) = inner.proxy_id else {
                return Ok(());
            };
            if inner.phase == GlobalProxyPhase::Stopping {
                return Ok(());
            }
            let cfg = config_override.unwrap_or(&inner.config);
            let targets = targets_for_config(cfg, &state.gateways);
            let upstream = upstream_override.unwrap_or(inner.chained_upstream.as_ref());
            let is_tun_on = tun_active_override
                .unwrap_or(inner.tun_phase == TakeoverPhase::Active || inner.tun_lease.is_some());
            let (json, bindings) = build_engine_payload(cfg, &targets, &inner, upstream, is_tun_on);
            (proxy_id, json, bindings)
        };

        self.route_update(|| self.engine.update_routes(proxy_id, engine_json, bindings))
            .await
            .unwrap_or(Ok(()))
            .map_err(|msg| IpcError::new("proxy_update_failed", msg))
    }

    fn spawn_ssh_gateway_watcher(
        &self,
        gateway_id: String,
        session_id: u32,
    ) -> tokio::task::JoinHandle<()> {
        let mgr_weak = self.self_ref.clone();
        let engine = self.engine.clone();
        tokio::spawn(async move {
            let res = engine.wait_ssh_gateway_closed(session_id).await;
            let Some(mgr) = mgr_weak.upgrade() else {
                return;
            };
            let reason = match res {
                Ok(()) => "SSH 网关连接已断开".to_owned(),
                Err(msg) => msg,
            };
            let _op = mgr.op_lock.lock().await;
            {
                let mut inner = mgr.inner.lock().await;
                let running = inner.running();
                let Some(rt) = inner.runtimes.get_mut(&gateway_id) else {
                    return;
                };
                if rt.ssh_id() != Some(session_id) {
                    return;
                }
                rt.live = None;
                if !running {
                    return;
                }
                *rt = GatewayRuntimeState::failed(&gateway_id, reason);
            }
            if let Err(err) = mgr.sync_rust_routes_locked(None, None, None).await {
                mgr.inner.lock().await.error = Some(err.message);
            }
            let tun_active = mgr.inner.lock().await.tun_phase == TakeoverPhase::Active;
            if tun_active {
                let _ = mgr.reconfigure_tun_locked(None, &[], false).await;
                let _ = mgr.sync_rust_routes_locked(None, None, None).await;
            }
            mgr.emit_state(false).await;
        })
    }

    async fn spawn_proxy_watcher(&self, proxy_id: u32) {
        let mgr_weak = self.self_ref.clone();
        let engine = self.engine.clone();
        let handle = tokio::spawn(async move {
            let exit = engine.wait_proxy_exit(proxy_id).await;
            let Some(mgr) = mgr_weak.upgrade() else {
                return;
            };
            let _op = mgr.op_lock.lock().await;
            {
                let mut inner = mgr.inner.lock().await;
                if inner.proxy_id != Some(proxy_id) {
                    return;
                }
                inner.proxy_id = None;
                // The watcher itself must finish restoring both leases.
                inner.proxy_watch_task.take();
            }
            let reason = match exit {
                Ok(Some(msg)) if !msg.is_empty() => msg,
                Ok(_) => "动态代理监听已断开".into(),
                Err(msg) => msg,
            };
            let _ = mgr.stop_locked().await;
            mgr.inner.lock().await.error = Some(reason);
            mgr.emit_state(false).await;
        });
        let mut inner = self.inner.lock().await;
        if let Some(old) = inner.proxy_watch_task.replace(handle) {
            old.abort();
        }
    }

    async fn spawn_tun_watcher(&self, lease: Arc<dyn ProxyTunLeaseHandle>) {
        let mgr_weak = self.self_ref.clone();
        let mut done_rx = lease.subscribe_done();
        let handle = tokio::spawn(async move {
            if done_rx.wait_for(|done| *done).await.is_err() {
                return;
            }
            let Some(mgr) = mgr_weak.upgrade() else {
                return;
            };
            let _op = mgr.op_lock.lock().await;
            {
                let inner = mgr.inner.lock().await;
                let same_lease = inner
                    .tun_lease
                    .as_ref()
                    .is_some_and(|l| Arc::ptr_eq(l, &lease));
                if !same_lease {
                    return;
                }
            }
            if mgr.restore_tun(lease).await.is_err() {
                return;
            }
            let running = {
                let mut inner = mgr.inner.lock().await;
                inner.clear_tun_lease();
                inner.tun_error = Some("虚拟网卡已意外断开，已恢复网络设置".into());
                inner.config.tun_enabled = false;
                inner.running()
            };
            if running {
                let _ = mgr.sync_rust_routes_locked(None, None, Some(false)).await;
            }
            mgr.emit_state(true).await;
        });
        let mut inner = self.inner.lock().await;
        if let Some(old) = inner.tun_watch_task.replace(handle) {
            old.abort();
        }
    }

    async fn spawn_traffic_poller(&self, proxy_id: u32) {
        let mgr_weak = self.self_ref.clone();
        let hub_weak = self.hub.clone();
        let engine = self.engine.clone();
        let handle = tokio::spawn(async move {
            let mut tick = tokio::time::interval(Duration::from_secs(1));
            tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
            let mut last_at: Option<Instant> = None;
            let mut first = true;

            loop {
                tick.tick().await;
                let Some(mgr) = mgr_weak.upgrade() else {
                    break;
                };
                let Some(hub) = hub_weak.upgrade() else {
                    break;
                };
                if !hub.state.read().await.ui_visible() {
                    last_at = None;
                    continue;
                }
                let active = {
                    let inner = mgr.inner.lock().await;
                    inner.phase == GlobalProxyPhase::Running && inner.proxy_id == Some(proxy_id)
                };
                if !active {
                    continue;
                }
                let Some(snapshot) = engine.read_traffic(proxy_id).await else {
                    continue;
                };
                let now = Instant::now();
                let elapsed = last_at.replace(now).map_or(0, |prev| {
                    now.saturating_duration_since(prev).as_millis() as u64
                });
                let payload = {
                    let mut inner = mgr.inner.lock().await;
                    if inner.proxy_id != Some(proxy_id) || inner.phase != GlobalProxyPhase::Running
                    {
                        continue;
                    }
                    inner.sample_traffic(snapshot, elapsed, first)
                };
                if let Some(payload) = payload {
                    first = false;
                    hub.send_event_to_ui("proxy.traffic", payload).await;
                }
            }
        });
        let mut inner = self.inner.lock().await;
        if let Some(old) = inner.traffic_task.replace(handle) {
            old.abort();
        }
    }

    async fn language_code(&self) -> String {
        match self.hub.upgrade() {
            Some(hub) => hub.state.read().await.settings.language_code.clone(),
            None => "zh_CN".into(),
        }
    }
}

fn check_cancelled(cancel: &CancellationToken) -> Result<(), IpcError> {
    if cancel.is_cancelled() {
        Err(IpcError::new("cancelled", "连接已取消"))
    } else {
        Ok(())
    }
}

fn targets_for_config<'a>(
    cfg: &SyncedGlobalDynamicProxyConfig,
    gateways: &'a HashMap<String, SyncedHost>,
) -> Vec<&'a SyncedHost> {
    if cfg.mode == "global" {
        let Some(id) = cfg.global_gateway_id.as_deref() else {
            return Vec::new();
        };
        if id.is_empty() || !cfg.has_gateway(id) {
            return Vec::new();
        }
        return gateways.get(id).into_iter().collect();
    }
    cfg.gateways
        .iter()
        .filter(|e| e.enabled)
        .filter_map(|e| gateways.get(&e.gateway_id))
        .collect()
}

fn build_tun_spec(
    cfg: &SyncedGlobalDynamicProxyConfig,
    targets: &[&SyncedHost],
    keep_control_addresses: bool,
) -> TunRoutingSpec {
    TunRoutingSpec {
        port: cfg.http_port,
        global: cfg.mode == "global",
        gateways: targets
            .iter()
            .map(|h| TunGatewayRules {
                gateway_id: h.id.clone(),
                gateway_name: h.name.clone(),
                rules: cfg
                    .rules_for(&h.id)
                    .iter()
                    .map(SyncedProxyRule::trimmed)
                    .collect(),
            })
            .collect(),
        keep_control_addresses,
        system_proxy_enabled: cfg.auto_system_proxy,
    }
}

fn collect_control_hosts<'a>(
    targets: &[&SyncedHost],
    all_gateways: &HashMap<String, SyncedHost>,
    upstream: Option<&UpstreamProxyConfig>,
    extra: &[String],
    ssh_controls: impl Iterator<Item = &'a str>,
) -> Vec<String> {
    let mut seen = HashSet::new();
    let mut out = Vec::new();
    let mut push = |raw: &str| {
        let trimmed = raw.trim();
        if !trimmed.is_empty() && seen.insert(trimmed.to_owned()) {
            out.push(trimmed.to_owned());
        }
    };
    for h in targets {
        let first_hop = resolve_gateway_control_hostname(all_gateways, &h.id)
            .unwrap_or_else(|| h.hostname.clone());
        push(&first_hop);
    }
    for host in ssh_controls {
        push(host);
    }
    if let Some(up) = upstream {
        for host in up.hostnames() {
            push(&host);
        }
    }
    for host in extra {
        push(host);
    }
    out
}

fn build_engine_payload(
    cfg: &SyncedGlobalDynamicProxyConfig,
    targets: &[&SyncedHost],
    inner: &ProxyInner,
    upstream: Option<&UpstreamProxyConfig>,
    tun_active: bool,
) -> (String, Vec<ProxyGatewayBinding>) {
    let empty_pinned = HashMap::new();
    let payload = EngineConfigPayload {
        mode: &cfg.mode,
        global_gateway_id: cfg.global_gateway_id.as_deref().filter(|s| !s.is_empty()),
        http_enabled: cfg.http_enabled,
        http_port: cfg.http_port,
        https_enabled: cfg.http_enabled,
        https_port: cfg.http_port,
        socks5_enabled: cfg.socks5_enabled,
        socks5_port: cfg.socks5_port,
        gateways: targets
            .iter()
            .map(|h| EngineGatewayRouteSpec {
                id: &h.id,
                rules: cfg.rules_for(&h.id),
            })
            .collect(),
        upstream: upstream.filter(|u| u.has_endpoint()),
        tun_active,
        tun_control_addresses: if tun_active {
            &inner.tun_control_addresses
        } else {
            &empty_pinned
        },
        tun_local_addresses: if tun_active {
            local_interface_addresses()
        } else {
            Vec::new()
        },
    };
    let json = serde_json::to_string(&payload).unwrap_or_else(|_| "{}".into());
    let bindings = targets
        .iter()
        .map(|h| {
            let live = inner.runtimes.get(&h.id);
            ProxyGatewayBinding {
                gateway_id: h.id.clone(),
                ssh_gateway_id: live.and_then(GatewayRuntimeState::ssh_id),
                page_gateway: match live.and_then(|rt| rt.live.as_ref()) {
                    Some(LiveGateway::Page { gateway, .. }) => Some(gateway.clone()),
                    _ => None,
                },
            }
        })
        .collect();
    (json, bindings)
}

fn first_line_str(raw: &str) -> String {
    raw.lines().next().unwrap_or(raw).trim().to_owned()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::daemon::{
        proxy_os::{SystemProxyError, UpstreamProxyEndpoint, UpstreamProxyProtocol},
        proxy_tun::TunRuleType,
        ssh_connect::HostKeyReviewPrompt,
        state::{SyncedKnownHost, SyncedSettings},
    };
    use tokio::sync::oneshot;

    type UpdateRouteCall = (String, Vec<(String, Option<u32>, bool)>);

    struct FakeEngine {
        ssh_mode: StdMutex<String>, // "ok" | "untrusted" | "changed" | "fail"
        start_calls: Mutex<Vec<String>>,
        update_calls: Mutex<Vec<UpdateRouteCall>>,
        fail_update_once: StdMutex<bool>,
        stopped_proxies: Mutex<Vec<u32>>,
        disconnected_ssh: Arc<Mutex<Vec<u32>>>,
        traffic: Mutex<TrafficDetail>,
        ssh_exit_notify: Mutex<HashMap<u32, oneshot::Sender<()>>>,
        proxy_exit: CancellationToken,
        next_ssh_id: StdMutex<u32>,
    }

    impl FakeEngine {
        fn new() -> Arc<Self> {
            Arc::new(Self {
                ssh_mode: StdMutex::new("ok".into()),
                start_calls: Mutex::new(Vec::new()),
                update_calls: Mutex::new(Vec::new()),
                fail_update_once: StdMutex::new(false),
                stopped_proxies: Mutex::new(Vec::new()),
                disconnected_ssh: Arc::new(Mutex::new(Vec::new())),
                traffic: Mutex::new((100, 250, vec![("gw-ssh".into(), 100, 250)])),
                ssh_exit_notify: Mutex::new(HashMap::new()),
                proxy_exit: CancellationToken::new(),
                next_ssh_id: StdMutex::new(500),
            })
        }
    }

    impl ProxyEngineBackend for FakeEngine {
        fn connect_ssh_gateway(
            &self,
            _request: ConnectChainRequest,
            policy: HostKeyPolicy,
            cancel: CancellationToken,
        ) -> BoxFuture<'static, Result<ConnectedChain, ConnectError>> {
            let mode = self.ssh_mode.lock().unwrap().clone();
            let id = {
                let mut g = self.next_ssh_id.lock().unwrap();
                *g += 1;
                *g
            };
            Box::pin(async move {
                match mode.as_str() {
                    "pending" => {
                        cancel.cancelled().await;
                        Err(ConnectError::other("cancelled", "连接已取消"))
                    }
                    "untrusted" => {
                        if let HostKeyPolicy::Interactive(confirm) = policy {
                            let ok = confirm(HostKeyReviewPrompt {
                                host_id: "gw-ssh".into(),
                                hostname: "10.0.0.1".into(),
                                port: 22,
                                key_type: "ssh-ed25519".into(),
                                fingerprint: "SHA256:new".into(),
                            })
                            .await
                            .unwrap_or(false);
                            if !ok {
                                return Err(ConnectError::HostKeyUntrusted(Box::new(
                                    HostKeyReviewPrompt {
                                        host_id: "gw-ssh".into(),
                                        hostname: "10.0.0.1".into(),
                                        port: 22,
                                        key_type: "ssh-ed25519".into(),
                                        fingerprint: "SHA256:new".into(),
                                    },
                                )));
                            }
                            return Ok(ConnectedChain {
                                session_id: id,
                                newly_trusted: vec![SyncedKnownHost {
                                    protocol: "ssh".into(),
                                    hostname: "10.0.0.1".into(),
                                    port: 22,
                                    key_type: "ssh-ed25519".into(),
                                    fingerprint: "SHA256:new".into(),
                                }],
                            });
                        }
                        Err(ConnectError::HostKeyUntrusted(Box::new(
                            HostKeyReviewPrompt {
                                host_id: "gw-ssh".into(),
                                hostname: "10.0.0.1".into(),
                                port: 22,
                                key_type: "ssh-ed25519".into(),
                                fingerprint: "SHA256:new".into(),
                            },
                        )))
                    }
                    "changed" => Err(ConnectError::HostKeyChanged {
                        prompt: Box::new(HostKeyReviewPrompt {
                            host_id: "gw-ssh".into(),
                            hostname: "10.0.0.1".into(),
                            port: 22,
                            key_type: "ssh-ed25519".into(),
                            fingerprint: "SHA256:mutated".into(),
                        }),
                        expected_key_type: "ssh-ed25519".into(),
                        expected_fingerprint: "SHA256:old".into(),
                    }),
                    "fail" => Err(ConnectError::other("ssh_connect_failed", "连接被拒绝")),
                    _ => Ok(ConnectedChain {
                        session_id: id,
                        newly_trusted: Vec::new(),
                    }),
                }
            })
        }

        fn disconnect_ssh_gateway(&self, session_id: u32) -> BoxFuture<'static, ()> {
            let list = self.disconnected_ssh.clone();
            Box::pin(async move {
                list.lock().await.push(session_id);
            })
        }

        fn wait_ssh_gateway_closed(
            &self,
            session_id: u32,
        ) -> BoxFuture<'static, Result<(), String>> {
            let (tx, rx) = oneshot::channel();
            if let Ok(mut map) = self.ssh_exit_notify.try_lock() {
                map.insert(session_id, tx);
            }
            Box::pin(async move {
                let _ = rx.await;
                Ok(())
            })
        }

        fn start_multi(
            &self,
            config_json: String,
            _gateways: Vec<ProxyGatewayBinding>,
        ) -> BoxFuture<'static, Result<u32, String>> {
            if let Ok(mut g) = self.start_calls.try_lock() {
                g.push(config_json);
            }
            Box::pin(async move { Ok(900) })
        }

        fn update_routes(
            &self,
            _proxy_id: u32,
            config_json: String,
            gateways: Vec<ProxyGatewayBinding>,
        ) -> BoxFuture<'static, Result<(), String>> {
            let summary: Vec<(String, Option<u32>, bool)> = gateways
                .into_iter()
                .map(|b| (b.gateway_id, b.ssh_gateway_id, b.page_gateway.is_some()))
                .collect();
            if let Ok(mut g) = self.update_calls.try_lock() {
                g.push((config_json, summary));
            }
            if std::mem::take(&mut *self.fail_update_once.lock().unwrap()) {
                return Box::pin(async { Err("网关配置无效".into()) });
            }
            Box::pin(async move { Ok(()) })
        }

        fn read_traffic(&self, _proxy_id: u32) -> BoxFuture<'static, Option<TrafficDetail>> {
            let snap = self.traffic.try_lock().ok().map(|t| t.clone());
            Box::pin(async move { snap })
        }

        fn wait_proxy_exit(
            &self,
            _proxy_id: u32,
        ) -> BoxFuture<'static, Result<Option<String>, String>> {
            let exit = self.proxy_exit.clone();
            Box::pin(async move {
                exit.cancelled().await;
                Ok(Some("test exit".into()))
            })
        }

        fn stop_proxy(&self, _proxy_id: u32) -> BoxFuture<'static, ()> {
            if let Ok(mut g) = self.stopped_proxies.try_lock() {
                g.push(900);
            }
            Box::pin(async move {})
        }
    }

    struct FakeSpLease {
        upstream: Option<UpstreamProxyConfig>,
        fail_restore_once: StdMutex<bool>,
        restored_count: StdMutex<usize>,
    }

    impl SystemProxyLeaseHandle for FakeSpLease {
        fn chained_upstream(&self) -> Option<UpstreamProxyConfig> {
            self.upstream.clone()
        }

        fn apply(&self) -> BoxFuture<'_, Result<Option<UpstreamProxyConfig>, SystemProxyError>> {
            let up = self.upstream.clone();
            Box::pin(async move { Ok(up) })
        }

        fn restore(&self) -> BoxFuture<'_, Result<(), SystemProxyError>> {
            let mut fail = self.fail_restore_once.lock().unwrap();
            if *fail {
                *fail = false;
                return Box::pin(async {
                    Err(SystemProxyError::new(
                        "proxy_restore_failed",
                        "恢复系统代理失败，请重试停止代理",
                    ))
                });
            }
            *self.restored_count.lock().unwrap() += 1;
            Box::pin(async { Ok(()) })
        }
    }

    struct FakeSpBackend {
        last_lease: StdMutex<Option<Arc<FakeSpLease>>>,
        fail_restore_once: StdMutex<bool>,
    }

    impl FakeSpBackend {
        fn new() -> Arc<Self> {
            Arc::new(Self {
                last_lease: StdMutex::new(None),
                fail_restore_once: StdMutex::new(false),
            })
        }
    }

    impl SystemProxyBackend for FakeSpBackend {
        fn is_supported(&self) -> bool {
            true
        }

        fn shares_network_helper(&self) -> bool {
            true
        }

        fn prepare(
            &self,
            spec: ProxyPortSpec,
            _with_tun: bool,
        ) -> BoxFuture<'_, Result<Arc<dyn SystemProxyLeaseHandle>, SystemProxyError>> {
            let fail = std::mem::take(&mut *self.fail_restore_once.lock().unwrap());
            let lease = Arc::new(FakeSpLease {
                upstream: spec.chain_existing.then(|| UpstreamProxyConfig {
                    http: Some(UpstreamProxyEndpoint {
                        protocol: UpstreamProxyProtocol::Http,
                        host: "127.0.0.1".into(),
                        port: 7890,
                    }),
                    https: None,
                    socks5: None,
                    bypass: vec![],
                    exclude_simple_hostnames: false,
                }),
                fail_restore_once: StdMutex::new(fail),
                restored_count: StdMutex::new(0),
            });
            *self.last_lease.lock().unwrap() = Some(lease.clone());
            Box::pin(async move { Ok(lease as Arc<dyn SystemProxyLeaseHandle>) })
        }
    }

    struct FakeTunLease {
        done_tx: watch::Sender<bool>,
        reconfigured: StdMutex<Vec<TunRoutingSpec>>,
        fail_mode_once: StdMutex<Option<bool>>,
        fail_restore_once: StdMutex<bool>,
        restored_count: StdMutex<usize>,
    }

    impl ProxyTunLeaseHandle for FakeTunLease {
        fn prepare_control_hosts<'a>(
            &'a self,
            hosts: &'a [String],
        ) -> BoxFuture<'a, Result<HashMap<String, Vec<IpAddr>>, SystemProxyError>> {
            let map: HashMap<String, Vec<IpAddr>> = hosts
                .iter()
                .map(|h| (h.clone(), vec!["192.0.2.1".parse().unwrap()]))
                .collect();
            Box::pin(async move { Ok(map) })
        }

        fn enable(
            &self,
            _cancel: CancellationToken,
        ) -> BoxFuture<'_, Result<(), SystemProxyError>> {
            Box::pin(async { Ok(()) })
        }

        fn reconfigure<'a>(
            &'a self,
            spec: &'a TunRoutingSpec,
            control_hosts: &'a [String],
        ) -> BoxFuture<'a, Result<HashMap<String, Vec<IpAddr>>, SystemProxyError>> {
            self.reconfigured.lock().unwrap().push(spec.clone());
            if self
                .fail_mode_once
                .lock()
                .unwrap()
                .take_if(|v| *v == spec.global)
                .is_some()
            {
                return Box::pin(async {
                    Err(SystemProxyError::new(
                        "tun_reconfigure_failed",
                        "虚拟网卡与现有路由冲突",
                    ))
                });
            }
            let map: HashMap<String, Vec<IpAddr>> = control_hosts
                .iter()
                .map(|h| (h.clone(), vec!["192.0.2.1".parse().unwrap()]))
                .collect();
            Box::pin(async move { Ok(map) })
        }

        fn restore(&self) -> BoxFuture<'_, Result<(), SystemProxyError>> {
            if std::mem::take(&mut *self.fail_restore_once.lock().unwrap()) {
                return Box::pin(async {
                    Err(SystemProxyError::new(
                        "tun_restore_failed",
                        "tun restore fault",
                    ))
                });
            }
            *self.restored_count.lock().unwrap() += 1;
            let _ = self.done_tx.send(true);
            Box::pin(async {
                tokio::task::yield_now().await;
                Ok(())
            })
        }

        fn subscribe_done(&self) -> watch::Receiver<bool> {
            self.done_tx.subscribe()
        }
    }

    struct FakeTunBackend {
        last_lease: StdMutex<Option<Arc<FakeTunLease>>>,
    }

    impl FakeTunBackend {
        fn new() -> Arc<Self> {
            Arc::new(Self {
                last_lease: StdMutex::new(None),
            })
        }
    }

    impl ProxyTunBackend for FakeTunBackend {
        fn is_supported(&self) -> bool {
            true
        }

        fn exact_dns(&self) -> bool {
            false
        }

        fn inspect_installation(&self) -> BoxFuture<'_, TunInstallation> {
            Box::pin(async { TunInstallation::Installed })
        }

        fn install(&self, _lang: String) -> BoxFuture<'_, Result<(), SystemProxyError>> {
            Box::pin(async { Ok(()) })
        }

        fn uninstall(&self, _lang: String) -> BoxFuture<'_, Result<(), SystemProxyError>> {
            Box::pin(async { Ok(()) })
        }

        fn prepare_global<'a>(
            &'a self,
            _spec: &'a TunRoutingSpec,
            _lang: String,
        ) -> BoxFuture<'a, Result<Arc<dyn ProxyTunLeaseHandle>, SystemProxyError>> {
            let (done_tx, _) = watch::channel(false);
            let lease = Arc::new(FakeTunLease {
                done_tx,
                reconfigured: StdMutex::new(Vec::new()),
                fail_mode_once: StdMutex::new(None),
                fail_restore_once: StdMutex::new(false),
                restored_count: StdMutex::new(0),
            });
            *self.last_lease.lock().unwrap() = Some(lease.clone());
            Box::pin(async move { Ok(lease as Arc<dyn ProxyTunLeaseHandle>) })
        }
    }

    #[test]
    fn rates_reset_after_hidden_intervals_and_unchanged_traffic_still_seeds_new_runtimes() {
        let mut inner = ProxyInner::default();
        let sample = |n| (n, 12, vec![("g".to_owned(), n, 8)]);
        let initial = inner.sample_traffic(sample(8), 0, true).unwrap();
        assert_eq!(initial["sendBytesPerSecond"], 0);
        assert_eq!(
            initial["gateways"][0],
            json!({"gatewayId":"g","sentBytes":8,"receivedBytes":8})
        );
        inner.runtimes.insert(
            "g".into(),
            GatewayRuntimeState::new("g", ProxyGatewayPhase::Connected),
        );
        assert!(inner.sample_traffic(sample(8), 1000, false).is_none());
        assert_eq!(inner.runtimes["g"].sent_bytes, 8);
        assert_eq!(
            inner.sample_traffic(sample(13), 500, false).unwrap()["sendBytesPerSecond"],
            10
        );
        assert_eq!(
            inner.sample_traffic(sample(99), 0, false).unwrap()["sendBytesPerSecond"],
            0
        );
        assert_eq!(
            inner.sample_traffic(sample(1), 500, false).unwrap()["sendBytesPerSecond"],
            0
        );
        assert!(inner.sample_traffic(sample(1), 1000, false).is_none());
    }

    #[tokio::test]
    async fn unexpected_exit_restores_leases_even_when_the_backend_yields() {
        let (tx, _rx) = oneshot::channel();
        let hub = DaemonHub::new(tx);
        let engine = FakeEngine::new();
        let sp = FakeSpBackend::new();
        let tun = FakeTunBackend::new();
        let mgr = DynamicProxyManager::with_backends(
            Arc::downgrade(&hub),
            engine.clone(),
            sp.clone(),
            tun.clone(),
        );
        let config = SyncedGlobalDynamicProxyConfig {
            tun_enabled: true,
            auto_system_proxy: true,
            ..Default::default()
        };
        mgr.start(Some(config), false, HashMap::new(), HashSet::new())
            .await
            .unwrap();
        let watcher = mgr
            .inner
            .lock()
            .await
            .proxy_watch_task
            .as_ref()
            .unwrap()
            .abort_handle();
        engine.proxy_exit.cancel();
        tokio::time::timeout(Duration::from_secs(2), async {
            while !watcher.is_finished() {
                tokio::task::yield_now().await;
            }
        })
        .await
        .unwrap();
        let snap = mgr.status_snapshot().await;
        assert_eq!(snap["phase"], "stopped");
        assert_eq!(snap["error"], "test exit");
        assert_eq!(snap["tunPhase"], "off");
        assert_eq!(snap["systemProxyPhase"], "off");
        assert!(engine.stopped_proxies.lock().await.is_empty());
    }

    #[tokio::test]
    async fn canceled_reconnect_releases_the_start_slot_and_a_stale_watcher_cannot_remove_its_replacement(
    ) {
        let (tx, _rx) = oneshot::channel();
        let hub = DaemonHub::new(tx);
        let engine = FakeEngine::new();
        let mgr = DynamicProxyManager::with_backends(
            Arc::downgrade(&hub),
            engine.clone(),
            FakeSpBackend::new(),
            FakeTunBackend::new(),
        );
        {
            let mut state = hub.state.write().await;
            state.gateways.insert(
                "gw".into(),
                SyncedHost {
                    id: "gw".into(),
                    hostname: "host.example".into(),
                    port: 22,
                    username: "test".into(),
                    is_gateway: true,
                    gateway_type: "ssh".into(),
                    ..Default::default()
                },
            );
            state
                .secrets
                .apply_updates(HashMap::from([("sec-host-gw".into(), Some("test".into()))]));
        }
        let config = SyncedGlobalDynamicProxyConfig {
            gateways: vec![SyncedProxyGatewayEntry {
                gateway_id: "gw".into(),
                enabled: true,
                ..Default::default()
            }],
            ..Default::default()
        };
        mgr.start(Some(config), false, HashMap::new(), HashSet::new())
            .await
            .unwrap();
        *engine.ssh_mode.lock().unwrap() = "pending".into();
        let mut pending = Box::pin(mgr.reconnect_gateway("gw", false, None));
        assert!(futures_util::poll!(&mut pending).is_pending());
        assert!(mgr.cancels.lock().unwrap().start_cancel.is_some());
        mgr.cancel_start();
        let failed = tokio::time::timeout(Duration::from_secs(2), pending)
            .await
            .unwrap()
            .unwrap();
        assert_eq!(failed["runtimes"]["gw"]["phase"], "failed");
        assert!(mgr.cancels.lock().unwrap().start_cancel.is_none());
        *engine.ssh_mode.lock().unwrap() = "ok".into();
        mgr.reconnect_gateway("gw", false, None).await.unwrap();
        let current = mgr.inner.lock().await.runtimes["gw"].ssh_id().unwrap();
        let stale = mgr.spawn_ssh_gateway_watcher("gw".into(), 1);
        tokio::time::timeout(Duration::from_secs(2), async {
            loop {
                if let Some(tx) = engine.ssh_exit_notify.lock().await.remove(&1) {
                    tx.send(()).unwrap();
                    break;
                }
                tokio::task::yield_now().await;
            }
            stale.await.unwrap();
        })
        .await
        .unwrap();
        assert_eq!(
            mgr.inner.lock().await.runtimes["gw"].ssh_id(),
            Some(current)
        );
        mgr.stop().await.unwrap();
        assert_eq!(
            engine.disconnected_ssh.lock().await.as_slice(),
            &[501, current]
        );
    }

    #[tokio::test]
    async fn tray_wire_state_preserves_empty_defaults_and_all_busy_and_restore_indicators() {
        let mut state = DaemonState::default();
        let cold = state.services.snapshot();
        for key in ["proxyPhase", "proxyTunPhase", "proxySystemPhase"] {
            assert_eq!(cold[key], "");
        }
        for key in [
            "proxyBusy",
            "proxyTunBusy",
            "proxySystemBusy",
            "proxyNeedsRestore",
        ] {
            assert_eq!(cold[key], false);
        }
        let mgr = DynamicProxyManager::with_backends(
            Weak::new(),
            FakeEngine::new(),
            FakeSpBackend::new(),
            FakeTunBackend::new(),
        );
        let mut input = ProxyInner {
            phase: GlobalProxyPhase::Starting,
            tun_phase: TakeoverPhase::Enabling,
            system_proxy_phase: TakeoverPhase::Disabling,
            ..Default::default()
        };
        mgr.write_tray_summary(&mut state, &input);
        let busy = state.services.snapshot();
        assert_eq!(busy["proxyPhase"], "starting");
        assert_eq!(busy["proxySystemPhase"], "disabling");
        assert_eq!(busy["proxyTunPhase"], "enabling");
        for key in ["proxyBusy", "proxyTunBusy", "proxySystemBusy"] {
            assert_eq!(busy[key], true);
        }
        input.phase = GlobalProxyPhase::Running;
        input.tun_phase = TakeoverPhase::RestoreFailed;
        mgr.write_tray_summary(&mut state, &input);
        let failed = state.services.snapshot();
        assert_eq!(failed["proxyTunPhase"], "restoreFailed");
        assert_eq!(failed["proxyBusy"], false);
        assert_eq!(failed["proxyTunBusy"], false);
        assert_eq!(failed["proxyNeedsRestore"], true);
    }

    #[tokio::test]
    async fn page_token_stays_private_on_empty_host_and_snapshot_updates() {
        let (tx, _rx) = oneshot::channel();
        let hub = DaemonHub::new(tx);
        let engine = FakeEngine::new();
        let mgr = DynamicProxyManager::with_backends(
            Arc::downgrade(&hub),
            engine.clone(),
            FakeSpBackend::new(),
            FakeTunBackend::new(),
        );
        let mut gw = SyncedHost {
            id: "pg".into(),
            gateway_type: "page".into(),
            is_gateway: true,
            port: 443,
            ..Default::default()
        };
        {
            let mut state = hub.state.write().await;
            state.gateways.insert(gw.id.clone(), gw.clone());
            state.secrets.apply_updates(HashMap::from([(
                "sec-host-pg".into(),
                Some("opaque-test-value".into()),
            )]));
        }
        let config = SyncedGlobalDynamicProxyConfig {
            gateways: vec![SyncedProxyGatewayEntry {
                gateway_id: "pg".into(),
                enabled: true,
                rules: vec![],
            }],
            ..Default::default()
        };
        let failed = mgr
            .start(Some(config), false, HashMap::new(), HashSet::new())
            .await
            .unwrap();
        assert_eq!(failed["runtimes"]["pg"]["phase"], "failed");
        assert!(!failed.to_string().contains("opaque-test-value"));
        gw.hostname = "first.example".into();
        hub.state
            .write()
            .await
            .gateways
            .insert(gw.id.clone(), gw.clone());
        let connected = mgr.reconnect_gateway("pg", false, None).await.unwrap();
        assert_eq!(connected["runtimes"]["pg"]["phase"], "connected");
        assert!(!connected.to_string().contains("opaque-test-value"));
        assert!(connected["runtimes"]["pg"].get("live").is_none());
        gw.hostname = "next.example".into();
        hub.state.write().await.gateways.insert(gw.id.clone(), gw);
        mgr.on_snapshot_updated(&hub, false).await;
        {
            let inner = mgr.inner.lock().await;
            let Some(LiveGateway::Page { gateway, .. }) = &inner.runtimes["pg"].live else {
                panic!("missing page gateway")
            };
            assert_eq!(gateway.server_host, "next.example");
            assert!(gateway.token == "opaque-test-value");
        }
        hub.state.write().await.gateways.remove("pg");
        mgr.on_snapshot_updated(&hub, false).await;
        assert!(mgr.inner.lock().await.runtimes["pg"].live.is_none());
        mgr.stop().await.unwrap();
    }

    #[tokio::test]
    async fn stop_fails_fast_but_rollback_also_restores_system_proxy_after_tun_failure() {
        for rollback in [false, true] {
            let (tx, _rx) = oneshot::channel();
            let hub = DaemonHub::new(tx);
            let engine = FakeEngine::new();
            let sp = FakeSpBackend::new();
            let tun = FakeTunBackend::new();
            let mgr = DynamicProxyManager::with_backends(
                Arc::downgrade(&hub),
                engine.clone(),
                sp.clone(),
                tun.clone(),
            );
            let cfg = SyncedGlobalDynamicProxyConfig {
                tun_enabled: true,
                auto_system_proxy: true,
                ..Default::default()
            };
            mgr.start(Some(cfg), false, HashMap::new(), HashSet::new())
                .await
                .unwrap();
            let tun_lease = tun.last_lease.lock().unwrap().clone().unwrap();
            let sp_lease = sp.last_lease.lock().unwrap().clone().unwrap();
            *tun_lease.fail_restore_once.lock().unwrap() = true;
            if rollback {
                let _op = mgr.op_lock.lock().await;
                mgr.inner.lock().await.phase = GlobalProxyPhase::Starting;
                mgr.release_listener(true).await.unwrap();
            } else {
                assert_eq!(mgr.stop().await.unwrap_err().code, "proxy_restore_failed");
            }
            let state = mgr.status_snapshot().await;
            assert_eq!(state["phase"], "running");
            assert_eq!(state["tunPhase"], "restoreFailed");
            assert_eq!(
                state["systemProxyPhase"],
                if rollback { "off" } else { "active" }
            );
            assert_eq!(
                *sp_lease.restored_count.lock().unwrap(),
                usize::from(rollback)
            );
            assert!(engine.stopped_proxies.lock().await.is_empty());
            assert_eq!(mgr.stop().await.unwrap()["phase"], "stopped");
            assert_eq!(*tun_lease.restored_count.lock().unwrap(), 1);
            assert_eq!(*sp_lease.restored_count.lock().unwrap(), 1);
            assert_eq!(engine.stopped_proxies.lock().await.as_slice(), &[900]);
        }
    }

    #[tokio::test]
    async fn live_proxy_replacement_clears_upstream_and_recovers_after_route_failure() {
        let (tx, _rx) = oneshot::channel();
        let hub = DaemonHub::new(tx);
        let engine = FakeEngine::new();
        let sp = FakeSpBackend::new();
        let mgr = DynamicProxyManager::with_backends(
            Arc::downgrade(&hub),
            engine.clone(),
            sp.clone(),
            FakeTunBackend::new(),
        );
        {
            let mut inner = mgr.inner.lock().await;
            inner.phase = GlobalProxyPhase::Running;
            inner.proxy_id = Some(900);
        }
        *engine.fail_update_once.lock().unwrap() = true;
        let error = mgr.set_system_proxy(true).await.unwrap_err();
        assert_eq!(error.code, "proxy_update_failed");
        let failed = mgr.status_snapshot().await;
        assert_eq!(failed["systemProxyPhase"], "off");
        assert_eq!(failed["config"]["autoSystemProxy"], false);
        assert!(failed["chainedUpstream"].is_null());

        assert!(mgr.handle_tray_toggle_system_proxy().await);
        let lease = sp.last_lease.lock().unwrap().clone().unwrap();
        assert!(mgr.inner.lock().await.chained_upstream.is_some());
        let changed = mgr.set_chain_system_proxy(false).await.unwrap();
        assert_eq!(*lease.restored_count.lock().unwrap(), 1);
        assert_eq!(changed["systemProxyPhase"], "active");
        assert!(changed["chainedUpstream"].is_null());
        assert!(!engine
            .update_calls
            .lock()
            .await
            .last()
            .unwrap()
            .0
            .contains("127.0.0.1"));

        *engine.fail_update_once.lock().unwrap() = true;
        let error = mgr.set_chain_system_proxy(true).await.unwrap_err();
        assert_eq!(error.code, "proxy_update_failed");
        let rolled_back = mgr.status_snapshot().await;
        assert_eq!(rolled_back["phase"], "running");
        assert_eq!(rolled_back["systemProxyPhase"], "off");
        assert_eq!(rolled_back["config"]["autoSystemProxy"], false);
        assert_eq!(rolled_back["config"]["chainSystemProxy"], true);
        assert!(rolled_back["chainedUpstream"].is_null());
        assert!(mgr.cancels.lock().unwrap().route_update_cancel.is_none());
    }

    #[tokio::test]
    async fn stop_interrupts_pending_route_update_before_waiting_for_op_lock() {
        let (tx, _rx) = oneshot::channel();
        let hub = DaemonHub::new(tx);
        let mgr = DynamicProxyManager::with_backends(
            Arc::downgrade(&hub),
            FakeEngine::new(),
            FakeSpBackend::new(),
            FakeTunBackend::new(),
        );
        let (started, ready) = oneshot::channel();
        let update = async {
            let _op = mgr.op_lock.lock().await;
            mgr.route_update(|| {
                started.send(()).unwrap();
                std::future::pending::<()>()
            })
            .await
        };
        let stop = async {
            ready.await.unwrap();
            mgr.stop().await.unwrap()
        };
        let (result, state) =
            tokio::time::timeout(Duration::from_secs(2), async { tokio::join!(update, stop) })
                .await
                .expect("stop must cancel before locking");
        assert!(result.is_none());
        assert_eq!(state["phase"], "stopped");
        assert!(mgr.cancels.lock().unwrap().route_update_cancel.is_none());
    }

    #[tokio::test]
    async fn tray_counts_only_selected_targets_even_outside_the_visible_limit() {
        let (tx, _rx) = oneshot::channel();
        let hub = DaemonHub::new(tx);
        let mgr = DynamicProxyManager::with_backends(
            Arc::downgrade(&hub),
            FakeEngine::new(),
            FakeSpBackend::new(),
            FakeTunBackend::new(),
        );
        let mut input = ProxyInner::default();
        for i in 0..MAX_TRAY_GATEWAYS + 3 {
            let id = i.to_string();
            if i != 1 {
                hub.state.write().await.gateways.insert(
                    id.clone(),
                    SyncedHost {
                        id: id.clone(),
                        ..Default::default()
                    },
                );
            }
            input.config.gateways.push(SyncedProxyGatewayEntry {
                gateway_id: id.clone(),
                enabled: i != 0,
                rules: vec![],
            });
            let phase = if i == 2 {
                ProxyGatewayPhase::Failed
            } else {
                ProxyGatewayPhase::Connected
            };
            input
                .runtimes
                .insert(id.clone(), GatewayRuntimeState::new(id, phase));
        }
        mgr.write_tray_summary(&mut *hub.state.write().await, &input);
        {
            let state = hub.state.read().await;
            let svc = &state.services;
            assert_eq!(svc.proxy_gateways.len(), MAX_TRAY_GATEWAYS);
            assert_eq!(svc.proxy_gateways_overflow, 2);
            assert!(!svc.proxy_gateways[0].checked);
            assert_eq!(svc.proxy_gateways[1].gateway_id, "2");
            assert_eq!(svc.proxy_gateways_connected, MAX_TRAY_GATEWAYS);
            assert_eq!(svc.proxy_gateways_failed, 1);
        }
        input.config.mode = "global".into();
        for (id, count) in [("0", 1), ("1", 0), ("", 0)] {
            input.config.global_gateway_id = Some(id.into());
            mgr.write_tray_summary(&mut *hub.state.write().await, &input);
            let state = hub.state.read().await;
            assert_eq!(state.services.proxy_gateways_connected, count);
            assert_eq!(state.services.proxy_gateways_failed, 0);
        }
    }

    #[tokio::test]
    async fn live_tun_rule_edits_and_mode_changes_roll_back_without_restarting() {
        let (tx, _rx) = oneshot::channel();
        let hub = DaemonHub::new(tx);
        {
            let mut state = hub.state.write().await;
            for (id, hostname) in [("a", "192.0.2.1"), ("b", "192.0.2.2")] {
                state.gateways.insert(
                    id.into(),
                    SyncedHost {
                        id: id.into(),
                        name: id.into(),
                        hostname: hostname.into(),
                        port: 22,
                        username: "ops".into(),
                        is_gateway: true,
                        gateway_type: "ssh".into(),
                        ..SyncedHost::default()
                    },
                );
                state.secrets.apply_updates(HashMap::from([(
                    format!("sec-host-{id}"),
                    Some("test".into()),
                )]));
            }
        }
        let engine = FakeEngine::new();
        let tun = FakeTunBackend::new();
        let mgr = DynamicProxyManager::with_backends(
            Arc::downgrade(&hub),
            engine.clone(),
            FakeSpBackend::new(),
            tun.clone(),
        );
        mgr.inspect_tun_installation().await.unwrap();
        let cfg = SyncedGlobalDynamicProxyConfig {
            mode: "rule".into(),
            tun_enabled: true,
            gateways: ["a", "b"]
                .into_iter()
                .map(|id| SyncedProxyGatewayEntry {
                    gateway_id: id.into(),
                    enabled: id == "a",
                    rules: vec![],
                })
                .collect(),
            ..Default::default()
        };
        mgr.start(Some(cfg.clone()), false, HashMap::new(), HashSet::new())
            .await
            .unwrap();
        let lease = tun.last_lease.lock().unwrap().clone().unwrap();
        let mut edited = cfg.clone();
        edited.gateways[0].rules.push(SyncedProxyRule {
            kind: TunRuleType::Ip,
            value: "10.20.0.0/16".into(),
        });
        *engine.fail_update_once.lock().unwrap() = true;
        assert!(mgr.sync_config(edited.clone()).await.is_err());
        assert!(lease.reconfigured.lock().unwrap().is_empty());
        *lease.fail_mode_once.lock().unwrap() = Some(false);
        assert!(mgr.sync_config(edited.clone()).await.is_err());
        assert_eq!(mgr.inner.lock().await.config, cfg);
        assert!(!engine
            .update_calls
            .lock()
            .await
            .last()
            .unwrap()
            .0
            .contains("10.20.0.0/16"));
        mgr.sync_config(edited.clone()).await.unwrap();
        assert!(
            lease
                .reconfigured
                .lock()
                .unwrap()
                .last()
                .unwrap()
                .keep_control_addresses
        );

        let switch = || mgr.set_routing_mode("global", Some("b".into()), false, HashMap::new());
        *engine.ssh_mode.lock().unwrap() = "fail".into();
        assert_eq!(switch().await.unwrap_err().code, "proxy_gateway_failed");
        assert!(lease
            .reconfigured
            .lock()
            .unwrap()
            .iter()
            .all(|spec| !spec.global));
        assert_eq!(mgr.inner.lock().await.config, edited);
        *engine.ssh_mode.lock().unwrap() = "ok".into();
        *engine.fail_update_once.lock().unwrap() = true;
        assert_eq!(switch().await.unwrap_err().code, "proxy_update_failed");
        assert_eq!(mgr.inner.lock().await.config, edited);
        assert!(!lease.reconfigured.lock().unwrap().last().unwrap().global);
        assert_eq!(
            mgr.status_snapshot().await["runtimes"]["a"]["phase"],
            "connected"
        );
        let switched = switch().await.unwrap();
        assert_eq!(switched["runtimes"]["b"]["phase"], "connected");
        assert!(lease.reconfigured.lock().unwrap().last().unwrap().global);
        mgr.set_routing_mode("rule", None, false, HashMap::new())
            .await
            .unwrap();
        assert!(!lease.reconfigured.lock().unwrap().last().unwrap().global);
        assert_eq!(*lease.restored_count.lock().unwrap(), 0);
        assert_eq!(engine.start_calls.lock().await.len(), 1);
        *engine.fail_update_once.lock().unwrap() = true;
        *lease.fail_mode_once.lock().unwrap() = Some(false);
        assert_eq!(switch().await.unwrap_err().code, "proxy_update_failed");
        assert_eq!(*lease.restored_count.lock().unwrap(), 1);
        assert_eq!(mgr.status_snapshot().await["tunPhase"], "off");
        assert_eq!(mgr.inner.lock().await.config.mode, "rule");
        assert!(!mgr.inner.lock().await.config.tun_enabled);
        mgr.stop().await.unwrap();
    }

    #[tokio::test]
    async fn manages_multi_gateway_lifecycle_restore_failure_tun_and_tray() {
        let (tx, _rx) = oneshot::channel();
        let hub = DaemonHub::new(tx);
        {
            let mut state = hub.state.write().await;
            state.settings = SyncedSettings::default();
            state.gateways.insert(
                "gw-ssh".into(),
                SyncedHost {
                    id: "gw-ssh".into(),
                    name: "HK SSH".into(),
                    hostname: "10.0.0.1".into(),
                    port: 22,
                    username: "ops".into(),
                    is_gateway: true,
                    gateway_type: "ssh".into(),
                    ..SyncedHost::default()
                },
            );
            state.gateways.insert(
                "gw-page".into(),
                SyncedHost {
                    id: "gw-page".into(),
                    name: "US Page".into(),
                    hostname: "page.example.com".into(),
                    port: 443,
                    username: "ops".into(),
                    is_gateway: true,
                    gateway_type: "page".into(),
                    page_client_id: "cid-1".into(),
                    ..SyncedHost::default()
                },
            );
            state.gateways.insert(
                "gw-missing".into(),
                SyncedHost {
                    id: "gw-missing".into(),
                    name: "Missing Secret".into(),
                    hostname: "10.0.0.9".into(),
                    port: 22,
                    username: "ops".into(),
                    is_gateway: true,
                    gateway_type: "ssh".into(),
                    ..SyncedHost::default()
                },
            );
            state.record_known_host(SyncedKnownHost {
                protocol: "ssh".into(),
                hostname: "10.0.0.1".into(),
                port: 22,
                key_type: "ssh-ed25519".into(),
                fingerprint: "SHA256:first".into(),
            });
            state.secrets.apply_updates(HashMap::from([
                ("sec-host-gw-ssh".into(), Some("pw1".into())),
                ("sec-host-gw-page".into(), Some("page-tok".into())),
            ]));
        }

        let engine = FakeEngine::new();
        let sp = FakeSpBackend::new();
        *sp.fail_restore_once.lock().unwrap() = true;
        let tun = FakeTunBackend::new();
        let mgr = DynamicProxyManager::with_backends(
            Arc::downgrade(&hub),
            engine.clone(),
            sp.clone(),
            tun.clone(),
        );
        mgr.inspect_tun_installation().await.unwrap();

        let cfg = SyncedGlobalDynamicProxyConfig {
            mode: "rule".into(),
            auto_system_proxy: true,
            tun_enabled: true,
            gateways: vec![
                SyncedProxyGatewayEntry {
                    gateway_id: "gw-ssh".into(),
                    enabled: true,
                    rules: vec![SyncedProxyRule {
                        kind: TunRuleType::DomainSuffix,
                        value: "corp.local".into(),
                    }],
                },
                SyncedProxyGatewayEntry {
                    gateway_id: "gw-page".into(),
                    enabled: true,
                    rules: vec![SyncedProxyRule {
                        kind: TunRuleType::Ip,
                        value: "10.20.0.0/16".into(),
                    }],
                },
                SyncedProxyGatewayEntry {
                    gateway_id: "gw-missing".into(),
                    enabled: true,
                    rules: vec![SyncedProxyRule {
                        kind: TunRuleType::DomainSuffix,
                        value: "secret.local".into(),
                    }],
                },
            ],
            ..SyncedGlobalDynamicProxyConfig::default()
        };
        mgr.sync_config(cfg).await.unwrap();

        let snap = mgr
            .start(None, false, HashMap::new(), HashSet::new())
            .await
            .unwrap();
        assert_eq!(snap["phase"], "running");
        assert_eq!(snap["systemProxyPhase"], "active");
        assert_eq!(snap["tunPhase"], "active");
        assert_eq!(snap["runtimes"]["gw-ssh"]["phase"], "connected");
        assert_eq!(snap["runtimes"]["gw-page"]["phase"], "connected");
        assert_eq!(snap["runtimes"]["gw-missing"]["phase"], "failed");
        assert!(engine.start_calls.lock().await[0].contains("127.0.0.1"));
        // Verify EngineConfigPayload parses cleanly with proxy.rs::Config!
        assert_eq!(hub.state.read().await.services.proxy_gateways_connected, 2);
        assert_eq!(hub.state.read().await.services.proxy_gateways_failed, 1);

        // Live disable system proxy fails restore first -> keeps running with RestoreFailed.
        let restore_err = mgr.set_system_proxy(false).await.unwrap_err();
        assert_eq!(restore_err.code, "proxy_restore_failed");
        let after_fail = mgr.status_snapshot().await;
        assert_eq!(after_fail["phase"], "running");
        assert_eq!(after_fail["systemProxyPhase"], "restoreFailed");

        // Second stop succeeds (TUN restored first, then SP retry succeeds, then listener closes).
        let stopped = mgr.stop().await.unwrap();
        assert_eq!(stopped["phase"], "stopped");
        assert_eq!(stopped["tunPhase"], "off");
        assert_eq!(stopped["systemProxyPhase"], "off");
        assert_eq!(
            *tun.last_lease
                .lock()
                .unwrap()
                .as_ref()
                .unwrap()
                .restored_count
                .lock()
                .unwrap(),
            1
        );
        assert_eq!(
            *sp.last_lease
                .lock()
                .unwrap()
                .as_ref()
                .unwrap()
                .restored_count
                .lock()
                .unwrap(),
            1
        );
        assert_eq!(engine.stopped_proxies.lock().await.len(), 1);

        // HostKeyChanged records hostKeyFailure on interactive Rule-mode start.
        *engine.ssh_mode.lock().unwrap() = "changed".into();
        let changed_snap = mgr
            .start(None, true, HashMap::new(), HashSet::new())
            .await
            .unwrap();
        assert_eq!(changed_snap["runtimes"]["gw-ssh"]["phase"], "failed");
        assert_eq!(
            changed_snap["runtimes"]["gw-ssh"]["hostKeyFailure"]["presented"]["fingerprint"],
            "SHA256:mutated"
        );
        mgr.stop().await.unwrap();

        // In Global mode targeting gw-ssh, tray toggle with untrusted key returns false (wakes UI).
        mgr.set_routing_mode("global", Some("gw-ssh".into()), false, HashMap::new())
            .await
            .unwrap();
        *engine.ssh_mode.lock().unwrap() = "untrusted".into();
        let tray_ok = mgr.handle_tray_toggle().await;
        assert!(!tray_ok);
        assert_eq!(mgr.status_snapshot().await["phase"], "stopped");

        // Switch back to Rule mode, clear previous exit notifiers, start, then test SSH drop & TUN drop.
        mgr.set_routing_mode("rule", None, false, HashMap::new())
            .await
            .unwrap();
        engine.ssh_exit_notify.lock().await.clear();
        *engine.ssh_mode.lock().unwrap() = "ok".into();
        mgr.start(None, false, HashMap::new(), HashSet::new())
            .await
            .unwrap();
        tokio::time::sleep(Duration::from_millis(20)).await;
        let (_, ssh_tx) = engine.ssh_exit_notify.lock().await.drain().next().unwrap();
        let _ = ssh_tx.send(());
        tokio::time::sleep(Duration::from_millis(30)).await;
        let after_drop = mgr.status_snapshot().await;
        assert_eq!(after_drop["runtimes"]["gw-ssh"]["phase"], "failed");
        assert!(engine
            .update_calls
            .lock()
            .await
            .last()
            .unwrap()
            .1
            .iter()
            .any(|(id, ssh_id, _)| id == "gw-ssh" && ssh_id.is_none()));

        let tun_lease = tun.last_lease.lock().unwrap().as_ref().unwrap().clone();
        let _ = tun_lease.done_tx.send(true);
        tokio::time::sleep(Duration::from_millis(30)).await;
        let after_tun_drop = mgr.status_snapshot().await;
        assert_eq!(after_tun_drop["tunPhase"], "off");
        assert_eq!(after_tun_drop["config"]["tunEnabled"], false);

        mgr.shutdown().await;
    }

    #[test]
    fn engine_config_payload_is_accepted_by_proxy_rs_strict_config() {
        let cfg = SyncedGlobalDynamicProxyConfig {
            mode: "rule".into(),
            global_gateway_id: Some("gw1".into()),
            auto_system_proxy: true,
            tun_enabled: true,
            gateways: vec![SyncedProxyGatewayEntry {
                gateway_id: "gw1".into(),
                enabled: true,
                rules: vec![SyncedProxyRule {
                    kind: TunRuleType::DomainSuffix,
                    value: "example.com".into(),
                }],
            }],
            ..SyncedGlobalDynamicProxyConfig::default()
        };
        let upstream = UpstreamProxyConfig {
            http: Some(UpstreamProxyEndpoint {
                protocol: UpstreamProxyProtocol::Http,
                host: "127.0.0.1".into(),
                port: 7890,
            }),
            https: None,
            socks5: None,
            bypass: vec!["localhost".into()],
            exclude_simple_hostnames: true,
        };
        let mut pinned = HashMap::new();
        pinned.insert("gw1.example.com".into(), vec!["192.0.2.1".parse().unwrap()]);
        let target = SyncedHost {
            id: "gw1".into(),
            name: "GW1".into(),
            hostname: "gw1.example.com".into(),
            port: 22,
            ..SyncedHost::default()
        };
        let (json, _) = build_engine_payload(
            &cfg,
            &[&target],
            &ProxyInner {
                tun_control_addresses: pinned,
                ..Default::default()
            },
            Some(&upstream),
            true,
        );
        assert!(crate::proxy::validate_multi_config_json_for_test(&json).is_ok());
    }
}
