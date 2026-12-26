//! Daemon-owned global multi-gateway dynamic proxy orchestrator, system proxy & TUN coordinator.
use std::{
    collections::{HashMap, HashSet},
    net::IpAddr,
    sync::{Arc, Mutex as StdMutex, Weak},
    time::{Duration, Instant},
};

use anyhow::Result;
use futures_util::future::BoxFuture;
use ipnet::IpNet;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use tokio::sync::{watch, Mutex};
use tokio_util::sync::CancellationToken;

use crate::{
    api::{
        page::PageGateway,
        proxy::{
            proxy_start_multi, proxy_stop, proxy_traffic, proxy_update_routes, proxy_wait,
            proxy_wait_ssh_gateway, ProxyGatewayBinding, ProxyTraffic,
        },
        ssh::ssh_disconnect,
    },
    daemon::proxy_os::UpstreamProxyConfig,
};

use super::{
    forward::{HostKeyFailurePayload, HostKeyRecordPayload},
    ipc_server::DaemonHub,
    proxy_os::{
        DesktopSystemProxyBackend, ProxyPortSpec, SystemProxyBackend, SystemProxyLeaseHandle,
    },
    proxy_tun::{
        local_interface_addresses, normalize_control_hostname, DesktopProxyTunBackend,
        ProxyTunBackend, ProxyTunLeaseHandle, TunGatewayRules, TunInstallation,
        TunInstallationAction, TunRoutingSpec, TunRule, TunRuleType,
    },
    ssh_connect::{
        build_gateway_connect_target_from_override, build_gateway_connect_target_from_state,
        connect_chain, resolve_gateway_control_hostname, ConnectChainRequest, ConnectError,
        ConnectedChain, GatewayConnectTarget, HostKeyConfirmFn, HostKeyPolicy,
        OverrideConnectChain,
    },
    state::{DaemonState, ProxyGatewayTrayEntry, SyncedHost},
};

const MAX_TRAY_GATEWAYS: usize = 10;
const HOST_KEY_REVIEW_TIMEOUT: Duration = Duration::from_secs(120);
const CREDENTIAL_RESOLVE_TIMEOUT: Duration = Duration::from_secs(60);

fn default_mode() -> String {
    "rule".into()
}

fn default_true() -> bool {
    true
}

fn default_http_port() -> u16 {
    18080
}

fn default_socks_port() -> u16 {
    1080
}

fn default_schema_version() -> u32 {
    3
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct SyncedProxyRule {
    #[serde(rename = "type")]
    pub kind: TunRuleType,
    pub value: String,
}

impl SyncedProxyRule {
    fn to_tun_rule(&self) -> TunRule {
        TunRule {
            kind: self.kind,
            value: self.value.trim().to_owned(),
        }
    }

    fn validate(&self) -> Result<(), String> {
        let text = self.value.trim();
        match self.kind {
            TunRuleType::Ip => {
                if let Some((addr_part, prefix_part)) = text.split_once('/') {
                    let ip: IpAddr = addr_part
                        .parse()
                        .map_err(|_| "请填写有效的 IP 或 CIDR".to_owned())?;
                    if prefix_part.is_empty()
                        || prefix_part.len() > 3
                        || !prefix_part.bytes().all(|b| b.is_ascii_digit())
                    {
                        return Err("请填写有效的 IP 或 CIDR".into());
                    }
                    let bits: u8 = prefix_part
                        .parse()
                        .map_err(|_| "请填写有效的 IP 或 CIDR".to_owned())?;
                    let max = if ip.is_ipv4() { 32 } else { 128 };
                    if bits > max {
                        return Err("请填写有效的 IP 或 CIDR".into());
                    }
                    let _ =
                        IpNet::new(ip, bits).map_err(|_| "请填写有效的 IP 或 CIDR".to_owned())?;
                } else {
                    let _: IpAddr = text
                        .parse()
                        .map_err(|_| "请填写有效的 IP 或 CIDR".to_owned())?;
                }
            }
            TunRuleType::DomainExact | TunRuleType::DomainPrefix | TunRuleType::DomainSuffix => {
                let domain = text.trim_end_matches('.');
                if domain.is_empty()
                    || domain.parse::<IpAddr>().is_ok()
                    || domain
                        .chars()
                        .any(|c| c.is_whitespace() || matches!(c, '/' | '\\' | ':' | '*' | '?'))
                {
                    return Err("请填写有效的域名".into());
                }
                if self.kind != TunRuleType::DomainPrefix {
                    if domain.len() > 253 {
                        return Err("请填写有效的域名".into());
                    }
                    if domain.split('.').any(|l| l.is_empty() || l.len() > 63) {
                        return Err("请填写有效的域名".into());
                    }
                }
            }
        }
        Ok(())
    }
}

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
#[serde(rename_all = "camelCase")]
pub(crate) struct SyncedGlobalDynamicProxyConfig {
    #[serde(default = "default_schema_version")]
    pub schema_version: u32,
    #[serde(default = "default_mode")]
    pub mode: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub global_gateway_id: Option<String>,
    #[serde(default = "default_true")]
    pub http_enabled: bool,
    #[serde(default = "default_http_port")]
    pub http_port: u16,
    #[serde(default)]
    pub socks5_enabled: bool,
    #[serde(default = "default_socks_port")]
    pub socks5_port: u16,
    #[serde(default)]
    pub auto_system_proxy: bool,
    #[serde(default = "default_true")]
    pub chain_system_proxy: bool,
    #[serde(default)]
    pub tun_enabled: bool,
    #[serde(default)]
    pub gateways: Vec<SyncedProxyGatewayEntry>,
}

impl Default for SyncedGlobalDynamicProxyConfig {
    fn default() -> Self {
        Self {
            schema_version: default_schema_version(),
            mode: default_mode(),
            global_gateway_id: None,
            http_enabled: true,
            http_port: default_http_port(),
            socks5_enabled: false,
            socks5_port: default_socks_port(),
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

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum GlobalProxyPhase {
    Stopped,
    Starting,
    Running,
    Stopping,
}

impl GlobalProxyPhase {
    pub(crate) fn as_wire(self) -> &'static str {
        match self {
            Self::Stopped => "stopped",
            Self::Starting => "starting",
            Self::Running => "running",
            Self::Stopping => "stopping",
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum TakeoverPhase {
    Off,
    Enabling,
    Active,
    Disabling,
    RestoreFailed,
}

impl TakeoverPhase {
    pub(crate) fn as_wire(self) -> &'static str {
        match self {
            Self::Off => "off",
            Self::Enabling => "enabling",
            Self::Active => "active",
            Self::Disabling => "disabling",
            Self::RestoreFailed => "restoreFailed",
        }
    }

    fn is_busy(self) -> bool {
        matches!(self, Self::Enabling | Self::Disabling)
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum ProxyGatewayPhase {
    Connecting,
    HostKeyPending,
    Authenticating,
    Connected,
    Failed,
}

impl ProxyGatewayPhase {
    pub(crate) fn as_wire(self) -> &'static str {
        match self {
            Self::Connecting => "connecting",
            Self::HostKeyPending => "hostKeyPending",
            Self::Authenticating => "authenticating",
            Self::Connected => "connected",
            Self::Failed => "failed",
        }
    }

    fn is_busy(self) -> bool {
        matches!(
            self,
            Self::Connecting | Self::HostKeyPending | Self::Authenticating
        )
    }
}

#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct HostKeyReviewPayload {
    pub presented: HostKeyRecordPayload,
    pub trusted: Option<HostKeyRecordPayload>,
}

#[derive(Clone, Debug)]
pub(crate) struct GatewayRuntimeState {
    pub gateway_id: String,
    pub phase: ProxyGatewayPhase,
    pub error: Option<String>,
    pub host_key_review: Option<HostKeyReviewPayload>,
    pub host_key_failure: Option<HostKeyFailurePayload>,
    pub sent_bytes: u64,
    pub received_bytes: u64,
}

impl GatewayRuntimeState {
    fn new(gateway_id: impl Into<String>, phase: ProxyGatewayPhase) -> Self {
        Self {
            gateway_id: gateway_id.into(),
            phase,
            error: None,
            host_key_review: None,
            host_key_failure: None,
            sent_bytes: 0,
            received_bytes: 0,
        }
    }

    fn to_json(&self) -> Value {
        json!({
            "gatewayId": self.gateway_id,
            "phase": self.phase.as_wire(),
            "error": self.error,
            "hostKeyReview": self.host_key_review,
            "hostKeyFailure": self.host_key_failure,
            "sentBytes": self.sent_bytes,
            "receivedBytes": self.received_bytes,
        })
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

#[derive(Clone, Debug)]
pub(crate) struct DaemonProxyError {
    pub code: &'static str,
    pub message: String,
}

impl DaemonProxyError {
    pub(crate) fn new(code: &'static str, message: impl Into<String>) -> Self {
        Self {
            code,
            message: message.into(),
        }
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

    fn read_traffic(&self, proxy_id: u32) -> BoxFuture<'static, Option<ProxyTraffic>>;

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

    fn read_traffic(&self, proxy_id: u32) -> BoxFuture<'static, Option<ProxyTraffic>> {
        Box::pin(async move { proxy_traffic(proxy_id).await })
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

struct LiveSshGateway {
    session_id: u32,
    control_hostname: String,
    monitor_task: tokio::task::JoinHandle<()>,
}

struct LivePageGateway {
    gateway: PageGateway,
    control_hostname: String,
    host_snapshot: SyncedHost,
}

#[derive(Default)]
struct CancelRegistry {
    start_cancel: Option<CancellationToken>,
    route_update_cancel: Option<CancellationToken>,
    gateway_cancels: HashMap<String, CancellationToken>,
}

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
    ssh_gateways: HashMap<String, LiveSshGateway>,
    page_gateways: HashMap<String, LivePageGateway>,
    runtimes: HashMap<String, GatewayRuntimeState>,
    total_sent_bytes: u64,
    total_received_bytes: u64,
    send_bps: u64,
    receive_bps: u64,
}

impl Default for ProxyInner {
    fn default() -> Self {
        Self {
            config: SyncedGlobalDynamicProxyConfig::default(),
            has_explicit_config: false,
            phase: GlobalProxyPhase::Stopped,
            error: None,
            system_proxy_phase: TakeoverPhase::Off,
            system_proxy_error: None,
            chained_upstream: None,
            tun_phase: TakeoverPhase::Off,
            tun_error: None,
            tun_installation: TunInstallation::Unavailable,
            tun_installation_action: None,
            proxy_id: None,
            proxy_watch_task: None,
            traffic_task: None,
            tun_watch_task: None,
            system_proxy_lease: None,
            tun_lease: None,
            tun_control_addresses: HashMap::new(),
            ssh_gateways: HashMap::new(),
            page_gateways: HashMap::new(),
            runtimes: HashMap::new(),
            total_sent_bytes: 0,
            total_received_bytes: 0,
            send_bps: 0,
            receive_bps: 0,
        }
    }
}

struct ProxyTrayInput {
    config: SyncedGlobalDynamicProxyConfig,
    phase: GlobalProxyPhase,
    system_proxy_phase: TakeoverPhase,
    tun_phase: TakeoverPhase,
    tun_installation: TunInstallation,
    needs_restore: bool,
    runtime_phases: HashMap<String, ProxyGatewayPhase>,
}

impl ProxyTrayInput {
    fn from_inner(inner: &ProxyInner) -> Self {
        Self {
            config: inner.config.clone(),
            phase: inner.phase,
            system_proxy_phase: inner.system_proxy_phase,
            tun_phase: inner.tun_phase,
            tun_installation: inner.tun_installation,
            needs_restore: inner.needs_restore_cleanup(),
            runtime_phases: inner
                .runtimes
                .iter()
                .map(|(k, v)| (k.clone(), v.phase))
                .collect(),
        }
    }
}

impl ProxyInner {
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
    stop_notify: Mutex<Option<watch::Receiver<bool>>>,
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
            stop_notify: Mutex::new(None),
        })
    }

    pub(crate) async fn status_snapshot(&self) -> Value {
        let guard = self.inner.lock().await;
        self.build_snapshot_from(&guard, false)
    }

    fn build_snapshot_from(&self, inner: &ProxyInner, config_changed: bool) -> Value {
        let runtimes: serde_json::Map<String, Value> = inner
            .runtimes
            .iter()
            .map(|(k, v)| (k.clone(), v.to_json()))
            .collect();
        json!({
            "phase": inner.phase.as_wire(),
            "error": inner.error,
            "systemProxyPhase": inner.system_proxy_phase.as_wire(),
            "systemProxyError": inner.system_proxy_error,
            "chainedUpstream": inner.chained_upstream,
            "tunPhase": inner.tun_phase.as_wire(),
            "tunError": inner.tun_error,
            "tunInstallation": inner.tun_installation.as_wire(),
            "tunInstallationAction": inner.tun_installation_action.map(|a| a.as_wire()),
            "systemProxySupported": self.system_proxy.is_supported(),
            "tunSupported": self.proxy_tun.is_supported(),
            "sharedNetworkHelper": self.system_proxy.shares_network_helper(),
            "totalSentBytes": inner.total_sent_bytes,
            "totalReceivedBytes": inner.total_received_bytes,
            "sendBytesPerSecond": inner.send_bps,
            "receiveBytesPerSecond": inner.receive_bps,
            "runtimes": runtimes,
            "config": inner.config,
            "configChanged": config_changed,
        })
    }

    async fn emit_state(&self, config_changed: bool) {
        let (snap, tray_input) = {
            let guard = self.inner.lock().await;
            (
                self.build_snapshot_from(&guard, config_changed),
                ProxyTrayInput::from_inner(&guard),
            )
        };
        if let Some(hub) = self.hub.upgrade() {
            {
                let mut state = hub.state.write().await;
                Self::write_tray_summary(
                    &mut state,
                    &tray_input,
                    &*self.system_proxy,
                    &*self.proxy_tun,
                );
            }
            hub.refresh_tray().await;
            hub.send_event_to_ui("proxy.state", snap).await;
        }
    }

    async fn sync_tray_only(&self) {
        if let Some(hub) = self.hub.upgrade() {
            self.update_tray_summary(&hub).await;
            hub.refresh_tray().await;
        }
    }

    pub(crate) async fn update_tray_summary(&self, hub: &DaemonHub) {
        let tray_input = {
            let inner = self.inner.lock().await;
            ProxyTrayInput::from_inner(&inner)
        };
        let mut state = hub.state.write().await;
        Self::write_tray_summary(
            &mut state,
            &tray_input,
            &*self.system_proxy,
            &*self.proxy_tun,
        );
    }

    fn write_tray_summary(
        state: &mut DaemonState,
        inner: &ProxyTrayInput,
        sp: &dyn SystemProxyBackend,
        tun: &dyn ProxyTunBackend,
    ) {
        let cfg = &inner.config;
        let lang = &state.settings.language_code;
        let targets = targets_for_config(cfg, &state.gateways);

        let mut connected = 0usize;
        let mut failed = 0usize;
        for gw in &targets {
            if let Some(&phase) = inner.runtime_phases.get(&gw.id) {
                if phase == ProxyGatewayPhase::Connected {
                    connected += 1;
                } else if phase == ProxyGatewayPhase::Failed {
                    failed += 1;
                }
            }
        }

        let ordered: Vec<&SyncedHost> = cfg
            .gateways
            .iter()
            .filter_map(|e| state.gateways.get(&e.gateway_id))
            .collect();
        let running = inner.phase == GlobalProxyPhase::Running;
        let busy = matches!(
            inner.phase,
            GlobalProxyPhase::Starting | GlobalProxyPhase::Stopping
        );
        let overflow = ordered.len().saturating_sub(MAX_TRAY_GATEWAYS);

        let tray_entries: Vec<ProxyGatewayTrayEntry> = ordered
            .into_iter()
            .take(MAX_TRAY_GATEWAYS)
            .map(|gw| {
                let checked = if cfg.mode == "global" {
                    cfg.global_gateway_id.as_deref() == Some(gw.id.as_str())
                } else {
                    cfg.gateways
                        .iter()
                        .find(|e| e.gateway_id == gw.id)
                        .is_some_and(|e| e.enabled)
                };
                let gw_phase = inner.runtime_phases.get(&gw.id).copied();
                let gw_busy = gw_phase.is_some_and(ProxyGatewayPhase::is_busy);
                let status = if !running || !checked {
                    None
                } else {
                    gw_phase.map(|p| match p {
                        ProxyGatewayPhase::Connected => {
                            tr_lang(lang, "已连接", "已連線", "Connected")
                        }
                        ProxyGatewayPhase::Failed => {
                            tr_lang(lang, "已断开", "已中斷", "Disconnected")
                        }
                        ProxyGatewayPhase::Connecting
                        | ProxyGatewayPhase::HostKeyPending
                        | ProxyGatewayPhase::Authenticating => {
                            tr_lang(lang, "连接中", "連線中", "Connecting")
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

        let svc = &mut state.services;
        svc.proxy_configured = !cfg.gateways.is_empty()
            || inner.phase != GlobalProxyPhase::Stopped
            || inner.needs_restore;
        svc.proxy_phase = inner.phase.as_wire().to_owned();
        svc.proxy_needs_restore = inner.needs_restore;
        svc.proxy_system_supported = sp.is_supported();
        svc.proxy_system_phase = inner.system_proxy_phase.as_wire().to_owned();
        svc.proxy_system_enabled = cfg.auto_system_proxy;
        svc.proxy_system_busy = inner.system_proxy_phase.is_busy();
        svc.proxy_tun_supported = tun.is_supported();
        svc.proxy_tun_installed = inner.tun_installation == TunInstallation::Installed;
        svc.proxy_tun_phase = inner.tun_phase.as_wire().to_owned();
        svc.proxy_tun_enabled = cfg.tun_enabled;
        svc.proxy_tun_busy = inner.tun_phase.is_busy();
        svc.proxy_busy = busy;
        svc.proxy_mode = cfg.mode.clone();
        svc.proxy_http_port = cfg.http_enabled.then_some(cfg.http_port);
        svc.proxy_socks_port = cfg.socks5_enabled.then_some(cfg.socks5_port);
        svc.proxy_gateways_connected = connected;
        svc.proxy_gateways_failed = failed;
        svc.proxy_gateways = tray_entries;
        svc.proxy_gateways_overflow = overflow;
    }

    pub(crate) async fn inspect_tun_installation(&self) -> Result<Value, DaemonProxyError> {
        let state = self.proxy_tun.inspect_installation().await;
        self.inner.lock().await.tun_installation = state;
        self.emit_state(false).await;
        Ok(self.status_snapshot().await)
    }

    pub(crate) async fn change_tun_installation(
        &self,
        install: bool,
    ) -> Result<Value, DaemonProxyError> {
        let _op = self.op_lock.lock().await;
        {
            let mut guard = self.inner.lock().await;
            if guard.tun_installation_action.is_some() {
                return Ok(self.build_snapshot_from(&guard, false));
            }
            if guard.tun_phase != TakeoverPhase::Off || guard.tun_lease.is_some() {
                return Err(DaemonProxyError::new(
                    "tun_in_use",
                    "请先关闭虚拟网卡模式后再修改组件",
                ));
            }
            if self.system_proxy.shares_network_helper()
                && guard.system_proxy_phase != TakeoverPhase::Off
            {
                return Err(DaemonProxyError::new(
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

        if let Err(err) = res {
            return Err(DaemonProxyError::new(err.code, err.message));
        }
        Ok(self.status_snapshot().await)
    }

    pub(crate) async fn on_snapshot_updated(&self) {
        let Some(hub) = self.hub.upgrade() else {
            return;
        };
        self.on_snapshot_updated_inner(&hub, true).await;
    }

    pub(crate) async fn on_snapshot_updated_for_snapshot(&self, hub: &DaemonHub) {
        self.on_snapshot_updated_inner(hub, false).await;
    }

    async fn on_snapshot_updated_inner(&self, hub: &DaemonHub, refresh_tray: bool) {
        let page_ids: Vec<String> = {
            let inner = self.inner.lock().await;
            if inner.phase == GlobalProxyPhase::Running && inner.proxy_id.is_some() {
                inner.page_gateways.keys().cloned().collect()
            } else {
                Vec::new()
            }
        };
        let (snapshot_cfg, snapshot_gateways) = {
            let state = hub.state.read().await;
            let needed = page_ids
                .iter()
                .filter_map(|id| state.gateways.get(id).cloned().map(|gw| (id.clone(), gw)))
                .collect::<HashMap<_, _>>();
            (state.settings.dynamic_proxy_config.clone(), needed)
        };
        let mut reconfigured_needed = false;
        {
            let mut inner = self.inner.lock().await;
            if !inner.has_explicit_config && inner.phase == GlobalProxyPhase::Stopped {
                if let Some(raw) = snapshot_cfg {
                    if let Ok(parsed) =
                        serde_json::from_value::<SyncedGlobalDynamicProxyConfig>(raw)
                    {
                        inner.config = parsed.normalized();
                    }
                }
            }
            if inner.phase == GlobalProxyPhase::Running && inner.proxy_id.is_some() {
                let ids: Vec<String> = inner.page_gateways.keys().cloned().collect();
                for id in ids {
                    match snapshot_gateways.get(&id) {
                        None => {
                            inner.page_gateways.remove(&id);
                            reconfigured_needed = true;
                        }
                        Some(gw) => {
                            if let Some(live) = inner.page_gateways.get_mut(&id) {
                                if live.host_snapshot != *gw {
                                    live.gateway.server_host = gw.hostname.clone();
                                    live.gateway.server_port = gw.port;
                                    live.gateway.client_id = gw.page_client_id.clone();
                                    live.gateway.server_fingerprint =
                                        gw.page_server_fingerprint.clone();
                                    live.control_hostname = gw.hostname.clone();
                                    live.host_snapshot = gw.clone();
                                    reconfigured_needed = true;
                                }
                            }
                        }
                    }
                }
            }
        }

        if reconfigured_needed {
            let _op = self.op_lock.lock().await;
            if let Err(err) = self.reconfigure_running_locked(false).await {
                self.inner.lock().await.error = Some(err.message);
            }
            if refresh_tray {
                self.emit_state(false).await;
            } else {
                let (snap, tray_input) = {
                    let guard = self.inner.lock().await;
                    (
                        self.build_snapshot_from(&guard, false),
                        ProxyTrayInput::from_inner(&guard),
                    )
                };
                {
                    let mut state = hub.state.write().await;
                    Self::write_tray_summary(
                        &mut state,
                        &tray_input,
                        &*self.system_proxy,
                        &*self.proxy_tun,
                    );
                }
                hub.send_event_to_ui("proxy.state", snap).await;
            }
        } else if refresh_tray {
            self.sync_tray_only().await;
        } else {
            self.update_tray_summary(hub).await;
        }
    }

    pub(crate) async fn sync_config(
        &self,
        raw_config: SyncedGlobalDynamicProxyConfig,
    ) -> Result<Value, DaemonProxyError> {
        let next = raw_config.normalized();
        if let Err(msg) = next.validate(false) {
            return Err(DaemonProxyError::new("proxy_invalid_config", msg));
        }
        for entry in &next.gateways {
            for rule in &entry.rules {
                if let Err(msg) = rule.validate() {
                    return Err(DaemonProxyError::new("proxy_invalid_config", msg));
                }
            }
        }

        let _op = self.op_lock.lock().await;
        let (prev, is_running, has_proxy) = {
            let inner = self.inner.lock().await;
            (
                inner.config.clone(),
                inner.phase == GlobalProxyPhase::Running,
                inner.proxy_id.is_some(),
            )
        };
        if !is_running || !has_proxy {
            let mut inner = self.inner.lock().await;
            inner.config = next;
            inner.has_explicit_config = true;
            inner.error = None;
            drop(inner);
            self.emit_state(false).await;
            return Ok(self.status_snapshot().await);
        }

        if next.mode == "rule" {
            for entry in &next.gateways {
                let in_use = entry.enabled;
                if in_use {
                    if let Some(old) = prev
                        .gateways
                        .iter()
                        .find(|e| e.gateway_id == entry.gateway_id)
                    {
                        if let Err(msg) = check_rule_removal(&old.rules, &entry.rules) {
                            return Err(DaemonProxyError::new("proxy_rule_in_use", msg));
                        }
                    }
                }
            }
        }

        let tun_active = {
            let inner = self.inner.lock().await;
            inner.tun_phase == TakeoverPhase::Active && inner.tun_lease.is_some()
        };
        let reuse = tun_active && self.controls_are_pinned(&next).await;
        let mut published_tun = false;
        let mut published_listener = false;
        let result: Result<(), DaemonProxyError> = async {
            // A changed first hop requires new pins before binding the
            // listener. Pure edits can bind first and skip DNS resolution.
            if tun_active && !reuse {
                self.reconfigure_tun_locked(Some(next.clone()), None, false, &[], false)
                    .await?;
                published_tun = true;
            }
            self.sync_rust_routes_locked(Some(next.clone()), None, false, None)
                .await?;
            published_listener = true;
            if reuse {
                self.reconfigure_tun_locked(Some(next.clone()), None, false, &[], true)
                    .await?;
            }
            Ok(())
        }
        .await;
        if let Err(err) = result {
            if published_tun {
                self.restore_tun_routes_locked(&prev, true).await;
            }
            if published_listener || published_tun {
                if let Err(rollback) = self.sync_rust_routes_locked(None, None, false, None).await {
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
        self.emit_state(false).await;
        Ok(self.status_snapshot().await)
    }

    pub(crate) async fn start(
        &self,
        config_override: Option<SyncedGlobalDynamicProxyConfig>,
        allow_prompt: bool,
        mut override_chains: HashMap<String, OverrideConnectChain>,
        failed_gateways: HashSet<String>,
    ) -> Result<Value, DaemonProxyError> {
        let _op = self.op_lock.lock().await;
        {
            let mut inner = self.inner.lock().await;
            if inner.phase != GlobalProxyPhase::Stopped {
                return Ok(self.build_snapshot_from(&inner, false));
            }
            if inner.needs_restore_cleanup() {
                return Err(DaemonProxyError::new(
                    "proxy_restore_required",
                    inner
                        .restore_error()
                        .unwrap_or_else(|| "请先完成系统代理或虚拟网卡恢复".into()),
                ));
            }
            if let Some(cfg) = config_override {
                inner.config = cfg.normalized();
                inner.has_explicit_config = true;
            }
            if let Err(msg) = inner.config.validate(true) {
                inner.error = Some(msg.clone());
                drop(inner);
                self.emit_state(false).await;
                return Err(DaemonProxyError::new("proxy_invalid_config", msg));
            }
        }

        let Some(hub) = self.hub.upgrade() else {
            return Err(DaemonProxyError::new("daemon_stopped", "本地服务已停止"));
        };
        if hub.is_shutting_down() {
            return Err(DaemonProxyError::new("daemon_stopped", "本地服务正在退出"));
        }
        let all_gateways = hub.state.read().await.gateways.clone();
        let (cfg, targets) = {
            let inner = self.inner.lock().await;
            let targets = targets_for_config(&inner.config, &all_gateways);
            if inner.config.mode == "global" && targets.is_empty() {
                drop(inner);
                self.inner.lock().await.error = Some("全局模式所选网关不存在".into());
                self.emit_state(false).await;
                return Err(DaemonProxyError::new(
                    "proxy_invalid_config",
                    "全局模式所选网关不存在",
                ));
            }
            (inner.config.clone(), targets)
        };

        let start_cancel = CancellationToken::new();
        {
            let mut reg = self.cancels.lock().unwrap();
            reg.start_cancel = Some(start_cancel.clone());
        }
        {
            let mut inner = self.inner.lock().await;
            inner.phase = GlobalProxyPhase::Starting;
            inner.error = None;
            inner.system_proxy_error = None;
            inner.tun_error = None;
            inner.total_sent_bytes = 0;
            inner.total_received_bytes = 0;
            inner.send_bps = 0;
            inner.receive_bps = 0;
            inner.runtimes.clear();
        }
        self.emit_state(false).await;

        let res = self
            .start_inner(
                cfg,
                targets,
                all_gateways,
                allow_prompt,
                &mut override_chains,
                &failed_gateways,
                start_cancel.clone(),
            )
            .await;

        {
            let mut reg = self.cancels.lock().unwrap();
            if reg
                .start_cancel
                .as_ref()
                .is_some_and(|c| c.is_cancelled() == start_cancel.is_cancelled())
            {
                reg.start_cancel = None;
            }
        }

        match res {
            Ok(()) => {
                self.emit_state(false).await;
                Ok(self.status_snapshot().await)
            }
            Err(err) => {
                self.rollback_start_locked().await;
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
        targets: Vec<SyncedHost>,
        all_gateways: HashMap<String, SyncedHost>,
        allow_prompt: bool,
        override_chains: &mut HashMap<String, OverrideConnectChain>,
        failed_gateways: &HashSet<String>,
        cancel: CancellationToken,
    ) -> Result<(), DaemonProxyError> {
        let mut prepared_sp: Option<Arc<dyn SystemProxyLeaseHandle>> = None;
        let mut preview_upstream: Option<UpstreamProxyConfig> = None;
        if cfg.auto_system_proxy {
            if !self.system_proxy.is_supported() {
                return Err(DaemonProxyError::new(
                    "proxy_unsupported",
                    "当前平台不支持自动设置系统代理",
                ));
            }
            self.inner.lock().await.system_proxy_phase = TakeoverPhase::Enabling;
            self.emit_state(false).await;
            let lease = self
                .system_proxy
                .prepare(cfg.to_port_spec(), cfg.tun_enabled)
                .await
                .map_err(|e| DaemonProxyError::new(e.code, e.message))?;
            preview_upstream = lease.chained_upstream();
            prepared_sp = Some(lease.clone());
            let mut inner = self.inner.lock().await;
            inner.system_proxy_lease = Some(lease);
            inner.chained_upstream = preview_upstream.clone();
        }
        check_cancelled(&cancel)?;

        let mut prepared_tun: Option<Arc<dyn ProxyTunLeaseHandle>> = None;
        if cfg.tun_enabled {
            if !self.proxy_tun.is_supported() {
                return Err(DaemonProxyError::new(
                    "tun_unsupported",
                    "当前平台暂不支持虚拟网卡模式",
                ));
            }
            if self.inner.lock().await.tun_installation_action.is_some() {
                return Err(DaemonProxyError::new(
                    "tun_busy",
                    "正在变更虚拟网卡组件，请稍后再试",
                ));
            }
            self.inner.lock().await.tun_phase = TakeoverPhase::Enabling;
            self.emit_state(false).await;
            let spec = build_tun_spec(&cfg, &targets, false);
            let lang = self.language_code().await;
            let lease = self
                .proxy_tun
                .prepare_global(&spec, lang)
                .await
                .map_err(|e| DaemonProxyError::new(e.code, e.message))?;
            let control_hosts = collect_control_hosts(
                &targets,
                &all_gateways,
                preview_upstream.as_ref(),
                &[],
                &self.inner.lock().await.ssh_gateways,
            );
            let pinned = lease
                .prepare_control_hosts(&control_hosts)
                .await
                .map_err(|e| DaemonProxyError::new(e.code, e.message))?;
            prepared_tun = Some(lease.clone());
            let mut inner = self.inner.lock().await;
            inner.tun_lease = Some(lease);
            inner.tun_control_addresses = pinned;
        }
        check_cancelled(&cancel)?;

        for host in &targets {
            check_cancelled(&cancel)?;
            if failed_gateways.contains(&host.id) {
                let mut inner = self.inner.lock().await;
                let mut rt = GatewayRuntimeState::new(&host.id, ProxyGatewayPhase::Failed);
                rt.error = Some("未完成网关认证或凭据缺失".into());
                inner.runtimes.insert(host.id.clone(), rt);
                if cfg.mode == "global" {
                    return Err(DaemonProxyError::new(
                        "ssh_credentials_unavailable",
                        "未完成网关认证或凭据缺失",
                    ));
                }
                continue;
            }
            let override_chain = override_chains.remove(&host.id);
            let ok = self
                .connect_gateway_locked(host, allow_prompt, override_chain, cancel.clone(), None)
                .await?;
            if !ok && cfg.mode == "global" {
                let reason = self
                    .inner
                    .lock()
                    .await
                    .runtimes
                    .get(&host.id)
                    .and_then(|r| r.error.clone())
                    .unwrap_or_else(|| "无法连接所选网关".into());
                return Err(DaemonProxyError::new("proxy_gateway_failed", reason));
            }
        }
        check_cancelled(&cancel)?;

        // Refresh control hosts if actual SSH first-hop differs.
        if let Some(tun_lease) = &prepared_tun {
            let needs_repin = {
                let inner = self.inner.lock().await;
                inner.ssh_gateways.values().any(|conn| {
                    !inner
                        .tun_control_addresses
                        .contains_key(&normalize_control_hostname(&conn.control_hostname))
                })
            };
            if needs_repin {
                let hosts = {
                    let inner = self.inner.lock().await;
                    collect_control_hosts(
                        &targets,
                        &all_gateways,
                        preview_upstream.as_ref(),
                        &[],
                        &inner.ssh_gateways,
                    )
                };
                let pinned = tun_lease
                    .prepare_control_hosts(&hosts)
                    .await
                    .map_err(|e| DaemonProxyError::new(e.code, e.message))?;
                self.inner.lock().await.tun_control_addresses = pinned;
                check_cancelled(&cancel)?;
            }
        }

        let (engine_json, bindings) = {
            let inner = self.inner.lock().await;
            build_engine_payload(
                &cfg,
                &targets,
                &inner.ssh_gateways,
                &inner.page_gateways,
                preview_upstream.as_ref(),
                prepared_tun.is_some(),
                &inner.tun_control_addresses,
            )
        };
        let proxy_id = self
            .engine
            .start_multi(engine_json, bindings)
            .await
            .map_err(|msg| DaemonProxyError::new("proxy_start_failed", msg))?;
        self.inner.lock().await.proxy_id = Some(proxy_id);
        check_cancelled(&cancel)?;

        if let Some(tun_lease) = &prepared_tun {
            tun_lease
                .enable(cancel.clone())
                .await
                .map_err(|e| DaemonProxyError::new(e.code, e.message))?;
            check_cancelled(&cancel)?;
            {
                let mut inner = self.inner.lock().await;
                inner.tun_phase = TakeoverPhase::Active;
            }
            self.spawn_tun_watcher(tun_lease.clone()).await;
        }

        if let Some(sp_lease) = &prepared_sp {
            let applied_upstream = sp_lease
                .apply()
                .await
                .map_err(|e| DaemonProxyError::new(e.code, e.message))?;
            if applied_upstream != preview_upstream {
                if let Some(tun_lease) = &prepared_tun {
                    let hosts = {
                        let inner = self.inner.lock().await;
                        collect_control_hosts(
                            &targets,
                            &all_gateways,
                            applied_upstream.as_ref(),
                            &[],
                            &inner.ssh_gateways,
                        )
                    };
                    let pinned = tun_lease
                        .prepare_control_hosts(&hosts)
                        .await
                        .map_err(|e| DaemonProxyError::new(e.code, e.message))?;
                    self.inner.lock().await.tun_control_addresses = pinned;
                }
                let (next_json, next_bindings) = {
                    let inner = self.inner.lock().await;
                    build_engine_payload(
                        &cfg,
                        &targets,
                        &inner.ssh_gateways,
                        &inner.page_gateways,
                        applied_upstream.as_ref(),
                        prepared_tun.is_some(),
                        &inner.tun_control_addresses,
                    )
                };
                self.engine
                    .update_routes(proxy_id, next_json, next_bindings)
                    .await
                    .map_err(|msg| DaemonProxyError::new("proxy_update_failed", msg))?;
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

    pub(crate) async fn cancel_start(&self) {
        let reg = self.cancels.lock().unwrap();
        if let Some(c) = &reg.start_cancel {
            c.cancel();
        }
        for c in reg.gateway_cancels.values() {
            c.cancel();
        }
    }

    pub(crate) async fn stop(&self) -> Result<Value, DaemonProxyError> {
        self.cancel_start().await;
        {
            let reg = self.cancels.lock().unwrap();
            if let Some(c) = &reg.route_update_cancel {
                c.cancel();
            }
        }

        // Wait if a stop is already in progress.
        let existing_rx = self.stop_notify.lock().await.clone();
        if let Some(mut rx) = existing_rx {
            while !*rx.borrow_and_update() {
                if rx.changed().await.is_err() {
                    break;
                }
            }
            return Ok(self.status_snapshot().await);
        }

        let _op = self.op_lock.lock().await;
        let (tx, rx) = watch::channel(false);
        *self.stop_notify.lock().await = Some(rx);
        let res = self.stop_locked().await;
        let _ = tx.send(true);
        *self.stop_notify.lock().await = None;

        match res {
            Ok(()) => Ok(self.status_snapshot().await),
            Err(err) => Err(err),
        }
    }

    async fn stop_locked(&self) -> Result<(), DaemonProxyError> {
        {
            let mut inner = self.inner.lock().await;
            if inner.phase == GlobalProxyPhase::Stopped && !inner.needs_restore_cleanup() {
                return Ok(());
            }
            inner.phase = GlobalProxyPhase::Stopping;
            if let Some(h) = inner.traffic_task.take() {
                h.abort();
            }
            if let Some(h) = inner.proxy_watch_task.take() {
                h.abort();
            }
            if let Some(h) = inner.tun_watch_task.take() {
                h.abort();
            }
        }
        self.emit_state(false).await;

        let tun_lease = self.inner.lock().await.tun_lease.clone();
        if let Some(lease) = tun_lease {
            self.inner.lock().await.tun_phase = TakeoverPhase::Disabling;
            self.emit_state(false).await;
            if let Err(err) = lease.restore().await {
                let mut inner = self.inner.lock().await;
                inner.tun_phase = TakeoverPhase::RestoreFailed;
                inner.tun_error = Some(err.message.clone());
                inner.phase = if inner.proxy_id.is_some() {
                    GlobalProxyPhase::Running
                } else {
                    GlobalProxyPhase::Stopped
                };
                drop(inner);
                self.emit_state(false).await;
                return Err(DaemonProxyError::new("proxy_restore_failed", err.message));
            }
            let mut inner = self.inner.lock().await;
            inner.tun_lease = None;
            inner.tun_control_addresses.clear();
            inner.tun_phase = TakeoverPhase::Off;
            inner.tun_error = None;
        }

        let sp_lease = self.inner.lock().await.system_proxy_lease.clone();
        if let Some(lease) = sp_lease {
            self.inner.lock().await.system_proxy_phase = TakeoverPhase::Disabling;
            self.emit_state(false).await;
            if let Err(err) = lease.restore().await {
                let mut inner = self.inner.lock().await;
                inner.system_proxy_phase = TakeoverPhase::RestoreFailed;
                inner.system_proxy_error = Some(err.message.clone());
                inner.phase = if inner.proxy_id.is_some() {
                    GlobalProxyPhase::Running
                } else {
                    GlobalProxyPhase::Stopped
                };
                drop(inner);
                self.emit_state(false).await;
                return Err(DaemonProxyError::new("proxy_restore_failed", err.message));
            }
            let mut inner = self.inner.lock().await;
            inner.system_proxy_lease = None;
            inner.chained_upstream = None;
            inner.system_proxy_phase = TakeoverPhase::Off;
            inner.system_proxy_error = None;
        }

        let proxy_id = self.inner.lock().await.proxy_id.take();
        if let Some(id) = proxy_id {
            self.engine.stop_proxy(id).await;
        }
        self.close_all_gateways_locked().await;
        {
            let mut inner = self.inner.lock().await;
            inner.runtimes.clear();
            inner.send_bps = 0;
            inner.receive_bps = 0;
            inner.phase = GlobalProxyPhase::Stopped;
            inner.error = None;
        }
        self.emit_state(false).await;
        Ok(())
    }

    async fn rollback_start_locked(&self) {
        let mut keep_proxy_alive = false;
        let tun_lease = self.inner.lock().await.tun_lease.clone();
        if let Some(lease) = tun_lease {
            if let Err(err) = lease.restore().await {
                let mut inner = self.inner.lock().await;
                inner.tun_phase = TakeoverPhase::RestoreFailed;
                inner.tun_error = Some(err.message);
                keep_proxy_alive = true;
            } else {
                let mut inner = self.inner.lock().await;
                inner.tun_lease = None;
                inner.tun_control_addresses.clear();
                inner.tun_phase = TakeoverPhase::Off;
            }
        } else {
            let mut inner = self.inner.lock().await;
            inner.tun_phase = TakeoverPhase::Off;
            inner.tun_control_addresses.clear();
        }

        let sp_lease = self.inner.lock().await.system_proxy_lease.clone();
        if let Some(lease) = sp_lease {
            if let Err(err) = lease.restore().await {
                let mut inner = self.inner.lock().await;
                inner.system_proxy_phase = TakeoverPhase::RestoreFailed;
                inner.system_proxy_error = Some(err.message);
                keep_proxy_alive = true;
            } else {
                let mut inner = self.inner.lock().await;
                inner.system_proxy_lease = None;
                inner.chained_upstream = None;
                inner.system_proxy_phase = TakeoverPhase::Off;
            }
        } else {
            let mut inner = self.inner.lock().await;
            inner.system_proxy_phase = TakeoverPhase::Off;
            inner.chained_upstream = None;
        }

        if !keep_proxy_alive {
            let proxy_id = {
                let mut inner = self.inner.lock().await;
                if let Some(h) = inner.traffic_task.take() {
                    h.abort();
                }
                if let Some(h) = inner.proxy_watch_task.take() {
                    h.abort();
                }
                if let Some(h) = inner.tun_watch_task.take() {
                    h.abort();
                }
                inner.proxy_id.take()
            };
            if let Some(id) = proxy_id {
                self.engine.stop_proxy(id).await;
            }
            self.close_all_gateways_locked().await;
            self.inner.lock().await.phase = GlobalProxyPhase::Stopped;
        } else {
            let mut inner = self.inner.lock().await;
            inner.phase = if inner.proxy_id.is_some() {
                GlobalProxyPhase::Running
            } else {
                GlobalProxyPhase::Stopped
            };
        }
    }

    pub(crate) async fn set_routing_mode(
        &self,
        mode: &str,
        global_gateway_id: Option<String>,
        allow_prompt: bool,
        mut override_chains: HashMap<String, OverrideConnectChain>,
    ) -> Result<Value, DaemonProxyError> {
        let _op = self.op_lock.lock().await;
        let normalized_mode = if mode == "global" { "global" } else { "rule" };
        let (prev, next) = {
            let inner = self.inner.lock().await;
            let prev = inner.config.clone();
            let chosen = global_gateway_id
                .and_then(|s| (!s.trim().is_empty()).then(|| s.trim().to_owned()))
                .or_else(|| prev.global_gateway_id.clone())
                .or_else(|| prev.gateways.first().map(|g| g.gateway_id.clone()));
            if normalized_mode == "global" && chosen.as_deref().is_none_or(str::is_empty) {
                return Err(DaemonProxyError::new(
                    "proxy_invalid_config",
                    "请先添加至少一个网关",
                ));
            }
            let mut next = prev.clone();
            next.mode = normalized_mode.to_owned();
            next.global_gateway_id = chosen;
            (prev, next)
        };

        let (is_running, has_proxy) = {
            let mut inner = self.inner.lock().await;
            if inner.phase != GlobalProxyPhase::Running || inner.proxy_id.is_none() {
                inner.config = next.clone();
            }
            inner.has_explicit_config = true;
            inner.error = None;
            (
                inner.phase == GlobalProxyPhase::Running,
                inner.proxy_id.is_some(),
            )
        };
        if !is_running || !has_proxy {
            self.emit_state(false).await;
            return Ok(self.status_snapshot().await);
        }

        let Some(hub) = self.hub.upgrade() else {
            return Err(DaemonProxyError::new("daemon_stopped", "本地服务已停止"));
        };
        let all_gateways = hub.state.read().await.gateways.clone();
        let target_hosts = targets_for_config(&next, &all_gateways);
        let tun_active = {
            let inner = self.inner.lock().await;
            inner.tun_phase == TakeoverPhase::Active && inner.tun_lease.is_some()
        };
        let mut attempted = Vec::new();
        let mut published_tun = false;
        let result: Result<(), DaemonProxyError> = async {
            if tun_active && next.mode == "global" && target_hosts.is_empty() {
                return Err(DaemonProxyError::new(
                    "ssh_gateway_unavailable",
                    "所选网关已不存在",
                ));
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
                        CancellationToken::new(),
                        tun_active.then(|| prev.clone()),
                    )
                    .await?;
                let inner = self.inner.lock().await;
                if inner.phase != GlobalProxyPhase::Running {
                    return Ok(());
                }
                if !ready && tun_active && next.mode == "global" {
                    let reason = inner
                        .runtimes
                        .get(&host.id)
                        .and_then(|rt| rt.error.clone())
                        .unwrap_or_else(|| "无法连接所选网关".into());
                    return Err(DaemonProxyError::new("proxy_gateway_failed", reason));
                }
            }
            if tun_active {
                let reuse = self.controls_are_pinned(&next).await;
                self.reconfigure_tun_locked(Some(next.clone()), None, false, &[], reuse)
                    .await?;
                published_tun = true;
            }
            self.sync_rust_routes_locked(Some(next.clone()), None, false, None)
                .await?;
            let mut inner = self.inner.lock().await;
            if inner.phase != GlobalProxyPhase::Running {
                return Ok(());
            }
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
        self.emit_state(false).await;
        Ok(self.status_snapshot().await)
    }

    pub(crate) async fn add_gateway(
        &self,
        gateway_id: &str,
        insert_at: Option<usize>,
        enabled: bool,
        rules: Vec<SyncedProxyRule>,
        allow_prompt: bool,
        override_chain: Option<OverrideConnectChain>,
    ) -> Result<Value, DaemonProxyError> {
        for rule in &rules {
            if let Err(msg) = rule.validate() {
                return Err(DaemonProxyError::new("proxy_invalid_config", msg));
            }
        }
        let Some(hub) = self.hub.upgrade() else {
            return Err(DaemonProxyError::new("daemon_stopped", "本地服务已停止"));
        };
        let host = {
            let state = hub.state.read().await;
            state.gateways.get(gateway_id).cloned().ok_or_else(|| {
                DaemonProxyError::new("ssh_gateway_unavailable", "所选网关已不存在")
            })?
        };

        let _op = self.op_lock.lock().await;
        let (prev, next, added_new, is_running, has_proxy) = {
            let mut inner = self.inner.lock().await;
            let prev = inner.config.clone();
            let mut entries = prev.gateways.clone();
            let existing_idx = entries.iter().position(|e| e.gateway_id == gateway_id);
            if let Some(idx) = existing_idx {
                if let Some(pos) = insert_at {
                    let moved = entries.remove(idx);
                    let target = pos.min(entries.len());
                    if target != idx {
                        entries.insert(target, moved);
                    }
                }
                let mut next = prev.clone();
                next.gateways = entries;
                inner.config = next.clone();
                inner.has_explicit_config = true;
                (
                    prev,
                    next,
                    false,
                    inner.phase == GlobalProxyPhase::Running,
                    inner.proxy_id.is_some(),
                )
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
                let mut next = prev.clone();
                next.gateways = entries;
                if next.global_gateway_id.is_none() {
                    next.global_gateway_id = Some(gateway_id.to_owned());
                }
                inner.config = next.clone();
                inner.has_explicit_config = true;
                (
                    prev,
                    next,
                    true,
                    inner.phase == GlobalProxyPhase::Running,
                    inner.proxy_id.is_some(),
                )
            }
        };

        if !added_new {
            if is_running && has_proxy {
                self.sync_rust_routes_locked(Some(next), None, false, None)
                    .await?;
            }
            self.emit_state(false).await;
            return Ok(self.status_snapshot().await);
        }

        if is_running && has_proxy && enabled && next.mode == "rule" {
            self.activate_gateway_locked(&host, prev, allow_prompt, override_chain)
                .await?;
        }
        self.emit_state(false).await;
        Ok(self.status_snapshot().await)
    }

    pub(crate) async fn remove_gateway(&self, gateway_id: &str) -> Result<Value, DaemonProxyError> {
        let _op = self.op_lock.lock().await;
        let (is_active_or_cleanup, cfg) = {
            let inner = self.inner.lock().await;
            (
                inner.phase != GlobalProxyPhase::Stopped || inner.needs_restore_cleanup(),
                inner.config.clone(),
            )
        };
        let in_use = is_active_or_cleanup
            && if cfg.mode == "global" {
                cfg.global_gateway_id.as_deref() == Some(gateway_id)
            } else {
                cfg.gateways
                    .iter()
                    .find(|e| e.gateway_id == gateway_id)
                    .is_some_and(|e| e.enabled)
            };
        if in_use {
            return Err(DaemonProxyError::new(
                "proxy_gateway_in_use",
                "网关正在用于动态代理，请先停用该网关或停止代理",
            ));
        }

        let remaining: Vec<SyncedProxyGatewayEntry> = cfg
            .gateways
            .into_iter()
            .filter(|e| e.gateway_id != gateway_id)
            .collect();
        let next_global = if cfg.global_gateway_id.as_deref() == Some(gateway_id) {
            remaining.first().map(|e| e.gateway_id.clone())
        } else {
            cfg.global_gateway_id
        };
        let mut next = self.inner.lock().await.config.clone();
        next.gateways = remaining;
        next.global_gateway_id = next_global;

        let had_connection = {
            let inner = self.inner.lock().await;
            inner.ssh_gateways.contains_key(gateway_id)
                || inner.page_gateways.contains_key(gateway_id)
        };
        if self.inner.lock().await.phase == GlobalProxyPhase::Running {
            self.disconnect_gateway_locked(gateway_id).await;
            self.inner.lock().await.runtimes.remove(gateway_id);
        }
        self.inner.lock().await.config = next.clone();
        self.inner.lock().await.has_explicit_config = true;
        let tun_active = {
            let inner = self.inner.lock().await;
            inner.phase == GlobalProxyPhase::Running
                && inner.tun_phase == TakeoverPhase::Active
                && inner.tun_lease.is_some()
        };
        if had_connection && tun_active {
            self.reconfigure_tun_locked(Some(next.clone()), None, false, &[], false)
                .await?;
            self.sync_rust_routes_locked(Some(next), None, false, None)
                .await?;
        }
        self.emit_state(false).await;
        Ok(self.status_snapshot().await)
    }

    pub(crate) async fn set_gateway_enabled(
        &self,
        gateway_id: &str,
        enabled: bool,
        allow_prompt: bool,
        override_chain: Option<OverrideConnectChain>,
    ) -> Result<Value, DaemonProxyError> {
        let _op = self.op_lock.lock().await;
        let (prev, next, changed, is_running, has_proxy) = {
            let mut inner = self.inner.lock().await;
            let prev = inner.config.clone();
            let Some(idx) = prev
                .gateways
                .iter()
                .position(|e| e.gateway_id == gateway_id)
            else {
                return Ok(self.build_snapshot_from(&inner, false));
            };
            if prev.gateways[idx].enabled == enabled {
                return Ok(self.build_snapshot_from(&inner, false));
            }
            let mut next = prev.clone();
            next.gateways[idx].enabled = enabled;
            inner.config = next.clone();
            inner.has_explicit_config = true;
            (
                prev,
                next,
                true,
                inner.phase == GlobalProxyPhase::Running,
                inner.proxy_id.is_some(),
            )
        };
        if !changed || !is_running || !has_proxy {
            self.emit_state(false).await;
            return Ok(self.status_snapshot().await);
        }
        if next.mode == "global" && next.global_gateway_id.as_deref() != Some(gateway_id) {
            self.emit_state(false).await;
            return Ok(self.status_snapshot().await);
        }

        if enabled {
            let host = {
                let Some(hub) = self.hub.upgrade() else {
                    return Err(DaemonProxyError::new("daemon_stopped", "本地服务已停止"));
                };
                let state = hub.state.read().await;
                state.gateways.get(gateway_id).cloned()
            };
            let Some(host) = host else {
                self.emit_state(false).await;
                return Ok(self.status_snapshot().await);
            };
            self.activate_gateway_locked(&host, prev, allow_prompt, override_chain)
                .await?;
        } else {
            self.disconnect_gateway_locked(gateway_id).await;
            self.inner.lock().await.runtimes.remove(gateway_id);
            let tun_active = {
                let inner = self.inner.lock().await;
                inner.tun_phase == TakeoverPhase::Active && inner.tun_lease.is_some()
            };
            let step_res: Result<(), DaemonProxyError> = async {
                if tun_active {
                    // Fail closed before DNS/routes withdraw.
                    self.sync_rust_routes_locked(Some(prev.clone()), None, false, None)
                        .await?;
                    self.reconfigure_tun_locked(Some(next.clone()), None, false, &[], false)
                        .await?;
                }
                self.sync_rust_routes_locked(Some(next), None, false, None)
                    .await
            }
            .await;
            if let Err(err) = step_res {
                self.rollback_gateway_change_locked(&[gateway_id], prev, &err.message, false)
                    .await;
                self.emit_state(false).await;
                return Err(err);
            }
        }
        self.emit_state(false).await;
        Ok(self.status_snapshot().await)
    }

    pub(crate) async fn reconnect_gateway(
        &self,
        gateway_id: &str,
        allow_prompt: bool,
        override_chain: Option<OverrideConnectChain>,
    ) -> Result<Value, DaemonProxyError> {
        let _op = self.op_lock.lock().await;
        let Some(hub) = self.hub.upgrade() else {
            return Err(DaemonProxyError::new("daemon_stopped", "本地服务已停止"));
        };
        let all_gateways = hub.state.read().await.gateways.clone();
        let (is_running, has_proxy, prev, host) = {
            let inner = self.inner.lock().await;
            let is_target = targets_for_config(&inner.config, &all_gateways)
                .iter()
                .any(|h| h.id == gateway_id);
            let host = if is_target {
                all_gateways.get(gateway_id).cloned()
            } else {
                None
            };
            (
                inner.phase == GlobalProxyPhase::Running,
                inner.proxy_id.is_some(),
                inner.config.clone(),
                host,
            )
        };
        if !is_running || !has_proxy {
            return Ok(self.status_snapshot().await);
        }
        let Some(host) = host else {
            return Ok(self.status_snapshot().await);
        };
        self.activate_gateway_locked(&host, prev, allow_prompt, override_chain)
            .await?;
        self.emit_state(false).await;
        Ok(self.status_snapshot().await)
    }

    pub(crate) async fn set_system_proxy(&self, enabled: bool) -> Result<Value, DaemonProxyError> {
        let _op = self.op_lock.lock().await;
        self.set_system_proxy_locked(enabled, false).await
    }

    async fn set_system_proxy_locked(
        &self,
        enabled: bool,
        mark_config_changed: bool,
    ) -> Result<Value, DaemonProxyError> {
        let (current, is_running, has_proxy, sp_active) = {
            let inner = self.inner.lock().await;
            (
                inner.config.clone(),
                inner.phase == GlobalProxyPhase::Running,
                inner.proxy_id.is_some(),
                inner.system_proxy_phase == TakeoverPhase::Active,
            )
        };
        if !is_running || !has_proxy {
            let mut inner = self.inner.lock().await;
            inner.config.auto_system_proxy = enabled;
            inner.has_explicit_config = true;
            inner.system_proxy_error = None;
            drop(inner);
            self.emit_state(mark_config_changed).await;
            return Ok(self.status_snapshot().await);
        }

        if enabled {
            if sp_active {
                return Ok(self.status_snapshot().await);
            }
            if !self.system_proxy.is_supported() {
                let mut inner = self.inner.lock().await;
                inner.system_proxy_error = Some("当前平台不支持自动设置系统代理".into());
                drop(inner);
                self.emit_state(false).await;
                return Err(DaemonProxyError::new(
                    "proxy_unsupported",
                    "当前平台不支持自动设置系统代理",
                ));
            }
            let mut next = current.clone();
            next.auto_system_proxy = true;
            {
                let mut inner = self.inner.lock().await;
                inner.system_proxy_phase = TakeoverPhase::Enabling;
                inner.system_proxy_error = None;
            }
            self.emit_state(false).await;

            let mut created_lease: Option<Arc<dyn SystemProxyLeaseHandle>> = None;
            let res: Result<(), DaemonProxyError> = async {
                let tun_active = {
                    let inner = self.inner.lock().await;
                    inner.tun_phase == TakeoverPhase::Active && inner.tun_lease.is_some()
                };
                if tun_active && current.mode == "rule" {
                    self.reconfigure_tun_locked(Some(next.clone()), None, false, &[], true)
                        .await?;
                    if self.inner.lock().await.phase != GlobalProxyPhase::Running {
                        return Ok(());
                    }
                }
                let lease = self
                    .system_proxy
                    .prepare(next.to_port_spec(), tun_active)
                    .await
                    .map_err(|e| DaemonProxyError::new(e.code, e.message))?;
                let preview = lease.chained_upstream();
                created_lease = Some(lease.clone());
                if preview.is_some() {
                    self.sync_rust_routes_locked(Some(next.clone()), preview.clone(), false, None)
                        .await?;
                }
                if self.inner.lock().await.phase != GlobalProxyPhase::Running {
                    return Ok(());
                }
                let applied = lease
                    .apply()
                    .await
                    .map_err(|e| DaemonProxyError::new(e.code, e.message))?;
                {
                    let mut inner = self.inner.lock().await;
                    inner.system_proxy_lease = Some(lease);
                    inner.chained_upstream = applied.clone();
                    inner.config = next.clone();
                    inner.has_explicit_config = true;
                }
                if tun_active {
                    self.reconfigure_tun_locked(
                        Some(next.clone()),
                        applied.clone(),
                        applied.is_none(),
                        &[],
                        false,
                    )
                    .await?;
                }
                self.sync_rust_routes_locked(Some(next), applied.clone(), applied.is_none(), None)
                    .await?;
                self.inner.lock().await.system_proxy_phase = TakeoverPhase::Active;
                Ok(())
            }
            .await;

            match res {
                Ok(()) => {
                    self.emit_state(mark_config_changed).await;
                    Ok(self.status_snapshot().await)
                }
                Err(err) => {
                    self.resume_without_system_proxy(
                        created_lease,
                        current,
                        Some(err.message.clone()),
                        mark_config_changed,
                    )
                    .await?;
                    Err(err)
                }
            }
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

    async fn resume_without_system_proxy(
        &self,
        lease: Option<Arc<dyn SystemProxyLeaseHandle>>,
        next: SyncedGlobalDynamicProxyConfig,
        error: Option<String>,
        mark_config_changed: bool,
    ) -> Result<(), DaemonProxyError> {
        if let Some(l) = lease {
            if let Err(restore_err) = l.restore().await {
                let mut inner = self.inner.lock().await;
                inner.system_proxy_lease = Some(l);
                inner.system_proxy_phase = TakeoverPhase::RestoreFailed;
                inner.system_proxy_error = Some(restore_err.message.clone());
                drop(inner);
                self.emit_state(false).await;
                return Err(DaemonProxyError::new(
                    "proxy_restore_failed",
                    restore_err.message,
                ));
            }
        }
        {
            let mut inner = self.inner.lock().await;
            inner.system_proxy_lease = None;
            inner.chained_upstream = None;
            inner.system_proxy_phase = TakeoverPhase::Off;
            inner.system_proxy_error = error;
            inner.config = next.clone();
            inner.has_explicit_config = true;
        }
        let tun_active = {
            let inner = self.inner.lock().await;
            inner.tun_phase == TakeoverPhase::Active && inner.tun_lease.is_some()
        };
        let tun_res = if tun_active {
            self.reconfigure_tun_locked(Some(next.clone()), None, true, &[], false)
                .await
        } else {
            Ok(())
        };
        let route_res = self
            .sync_rust_routes_locked(Some(next), None, true, None)
            .await;
        if let Err(err) = tun_res {
            self.inner.lock().await.tun_error = Some(err.message.clone());
            self.emit_state(mark_config_changed).await;
            return Err(err);
        }
        self.emit_state(mark_config_changed).await;
        route_res
    }

    pub(crate) async fn set_chain_system_proxy(
        &self,
        chain: bool,
    ) -> Result<Value, DaemonProxyError> {
        let _op = self.op_lock.lock().await;
        let (next, is_running, sp_active, sp_lease) = {
            let mut inner = self.inner.lock().await;
            let mut next = inner.config.clone();
            next.chain_system_proxy = chain;
            inner.config = next.clone();
            inner.has_explicit_config = true;
            (
                next,
                inner.phase == GlobalProxyPhase::Running,
                inner.system_proxy_phase == TakeoverPhase::Active,
                inner.system_proxy_lease.clone(),
            )
        };
        if !is_running || !sp_active || sp_lease.is_none() || !self.system_proxy.is_supported() {
            self.emit_state(false).await;
            return Ok(self.status_snapshot().await);
        }

        self.inner.lock().await.system_proxy_phase = TakeoverPhase::Disabling;
        self.emit_state(false).await;
        if let Err(err) = sp_lease.unwrap().restore().await {
            let mut inner = self.inner.lock().await;
            inner.system_proxy_phase = TakeoverPhase::RestoreFailed;
            inner.system_proxy_error = Some(err.message.clone());
            drop(inner);
            self.emit_state(false).await;
            return Err(DaemonProxyError::new("proxy_restore_failed", err.message));
        }
        {
            let mut inner = self.inner.lock().await;
            inner.system_proxy_lease = None;
            inner.chained_upstream = None;
            inner.system_proxy_phase = TakeoverPhase::Enabling;
        }
        self.emit_state(false).await;

        let mut new_lease: Option<Arc<dyn SystemProxyLeaseHandle>> = None;
        let res: Result<(), DaemonProxyError> = async {
            let tun_active = {
                let inner = self.inner.lock().await;
                inner.tun_phase == TakeoverPhase::Active && inner.tun_lease.is_some()
            };
            let lease = self
                .system_proxy
                .prepare(next.to_port_spec(), tun_active)
                .await
                .map_err(|e| DaemonProxyError::new(e.code, e.message))?;
            let preview = lease.chained_upstream();
            new_lease = Some(lease.clone());
            self.sync_rust_routes_locked(
                Some(next.clone()),
                preview.clone(),
                preview.is_none(),
                None,
            )
            .await?;
            if self.inner.lock().await.phase != GlobalProxyPhase::Running {
                return Ok(());
            }
            let applied = lease
                .apply()
                .await
                .map_err(|e| DaemonProxyError::new(e.code, e.message))?;
            {
                let mut inner = self.inner.lock().await;
                inner.system_proxy_lease = Some(lease);
                inner.chained_upstream = applied.clone();
            }
            if tun_active {
                self.reconfigure_tun_locked(
                    Some(next.clone()),
                    applied.clone(),
                    applied.is_none(),
                    &[],
                    false,
                )
                .await?;
            }
            self.sync_rust_routes_locked(
                Some(next.clone()),
                applied.clone(),
                applied.is_none(),
                None,
            )
            .await?;
            let mut inner = self.inner.lock().await;
            inner.system_proxy_phase = TakeoverPhase::Active;
            inner.system_proxy_error = None;
            Ok(())
        }
        .await;

        match res {
            Ok(()) => {
                self.emit_state(false).await;
                Ok(self.status_snapshot().await)
            }
            Err(err) => {
                let mut reverted = next;
                reverted.auto_system_proxy = false;
                self.resume_without_system_proxy(
                    new_lease,
                    reverted,
                    Some(err.message.clone()),
                    true,
                )
                .await?;
                Err(err)
            }
        }
    }

    pub(crate) async fn set_tun_enabled(&self, enabled: bool) -> Result<Value, DaemonProxyError> {
        let _op = self.op_lock.lock().await;
        self.set_tun_enabled_locked(enabled, false).await
    }

    async fn set_tun_enabled_locked(
        &self,
        enabled: bool,
        mark_config_changed: bool,
    ) -> Result<Value, DaemonProxyError> {
        let (current, is_running, has_proxy, tun_active, tun_lease) = {
            let inner = self.inner.lock().await;
            (
                inner.config.clone(),
                inner.phase == GlobalProxyPhase::Running,
                inner.proxy_id.is_some(),
                inner.tun_phase == TakeoverPhase::Active,
                inner.tun_lease.clone(),
            )
        };
        if enabled && !current.http_enabled {
            self.inner.lock().await.tun_error = Some("虚拟网卡模式需要启用 HTTP(S)".into());
            self.emit_state(false).await;
            return Err(DaemonProxyError::new(
                "tun_invalid_config",
                "虚拟网卡模式需要启用 HTTP(S)",
            ));
        }
        if !is_running || !has_proxy {
            let mut inner = self.inner.lock().await;
            inner.config.tun_enabled = enabled;
            inner.has_explicit_config = true;
            inner.tun_error = None;
            drop(inner);
            self.emit_state(mark_config_changed).await;
            return Ok(self.status_snapshot().await);
        }

        if enabled {
            if tun_active {
                return Ok(self.status_snapshot().await);
            }
            if !self.proxy_tun.is_supported() {
                self.inner.lock().await.tun_error = Some("当前平台暂不支持虚拟网卡模式".into());
                self.emit_state(false).await;
                return Err(DaemonProxyError::new(
                    "tun_unsupported",
                    "当前平台暂不支持虚拟网卡模式",
                ));
            }
            if self.inner.lock().await.tun_installation_action.is_some() {
                self.inner.lock().await.tun_error = Some("正在变更虚拟网卡组件，请稍后再试".into());
                self.emit_state(false).await;
                return Err(DaemonProxyError::new(
                    "tun_busy",
                    "正在变更虚拟网卡组件，请稍后再试",
                ));
            }
            let Some(hub) = self.hub.upgrade() else {
                return Err(DaemonProxyError::new("daemon_stopped", "本地服务已停止"));
            };
            let all_gateways = hub.state.read().await.gateways.clone();
            let targets = targets_for_config(&current, &all_gateways);
            let mut next = current.clone();
            next.tun_enabled = true;
            {
                let mut inner = self.inner.lock().await;
                inner.tun_phase = TakeoverPhase::Enabling;
                inner.tun_error = None;
            }
            self.emit_state(false).await;

            let cancel = CancellationToken::new();
            self.cancels.lock().unwrap().start_cancel = Some(cancel.clone());

            let mut prepared: Option<Arc<dyn ProxyTunLeaseHandle>> = None;
            let res: Result<(), DaemonProxyError> = async {
                let spec = build_tun_spec(&next, &targets, false);
                let lang = self.language_code().await;
                let lease = self
                    .proxy_tun
                    .prepare_global(&spec, lang)
                    .await
                    .map_err(|e| DaemonProxyError::new(e.code, e.message))?;
                prepared = Some(lease.clone());
                let hosts = {
                    let inner = self.inner.lock().await;
                    collect_control_hosts(
                        &targets,
                        &all_gateways,
                        inner.chained_upstream.as_ref(),
                        &[],
                        &inner.ssh_gateways,
                    )
                };
                let pinned = lease
                    .prepare_control_hosts(&hosts)
                    .await
                    .map_err(|e| DaemonProxyError::new(e.code, e.message))?;
                self.inner.lock().await.tun_control_addresses = pinned;
                self.sync_rust_routes_locked(Some(next.clone()), None, false, Some(true))
                    .await?;
                check_cancelled(&cancel)?;
                lease
                    .enable(cancel.clone())
                    .await
                    .map_err(|e| DaemonProxyError::new(e.code, e.message))?;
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
                Ok(()) => {
                    self.emit_state(mark_config_changed).await;
                    Ok(self.status_snapshot().await)
                }
                Err(err) => {
                    if let Some(lease) = prepared {
                        if let Err(restore_err) = lease.restore().await {
                            let mut inner = self.inner.lock().await;
                            inner.tun_lease = Some(lease);
                            inner.tun_phase = TakeoverPhase::RestoreFailed;
                            inner.tun_error = Some(restore_err.message);
                            drop(inner);
                            self.emit_state(false).await;
                            return Err(err);
                        }
                    }
                    {
                        let mut inner = self.inner.lock().await;
                        inner.tun_control_addresses.clear();
                        inner.tun_phase = TakeoverPhase::Off;
                        inner.tun_error = Some(err.message.clone());
                    }
                    let _ = self
                        .sync_rust_routes_locked(None, None, false, Some(false))
                        .await;
                    self.emit_state(false).await;
                    Err(err)
                }
            }
        } else {
            let mut next = current;
            next.tun_enabled = false;
            let Some(lease) = tun_lease else {
                let mut inner = self.inner.lock().await;
                inner.config = next;
                inner.has_explicit_config = true;
                inner.tun_phase = TakeoverPhase::Off;
                inner.tun_error = None;
                inner.tun_control_addresses.clear();
                drop(inner);
                self.emit_state(mark_config_changed).await;
                return Ok(self.status_snapshot().await);
            };
            {
                let mut inner = self.inner.lock().await;
                inner.tun_phase = TakeoverPhase::Disabling;
                inner.tun_error = None;
            }
            self.emit_state(false).await;
            if let Err(err) = lease.restore().await {
                let mut inner = self.inner.lock().await;
                inner.tun_phase = TakeoverPhase::RestoreFailed;
                inner.tun_error = Some(err.message.clone());
                drop(inner);
                self.emit_state(false).await;
                return Err(DaemonProxyError::new("proxy_restore_failed", err.message));
            }
            {
                let mut inner = self.inner.lock().await;
                if let Some(h) = inner.tun_watch_task.take() {
                    h.abort();
                }
                inner.tun_lease = None;
                inner.tun_control_addresses.clear();
                inner.tun_phase = TakeoverPhase::Off;
                inner.config = next.clone();
                inner.has_explicit_config = true;
            }
            self.sync_rust_routes_locked(Some(next), None, false, Some(false))
                .await?;
            self.emit_state(mark_config_changed).await;
            Ok(self.status_snapshot().await)
        }
    }

    pub(crate) async fn handle_tray_toggle(&self) -> bool {
        let (phase, needs_restore) = {
            let inner = self.inner.lock().await;
            (inner.phase, inner.needs_restore_cleanup())
        };
        if needs_restore || phase == GlobalProxyPhase::Running {
            if let Err(err) = self.stop().await {
                self.emit_tray_notice("proxy_error", &err.message).await;
                return false;
            }
            return true;
        }
        if phase == GlobalProxyPhase::Starting {
            self.cancel_start().await;
            return true;
        }
        if phase == GlobalProxyPhase::Stopping {
            return true;
        }
        match self
            .start(None, false, HashMap::new(), HashSet::new())
            .await
        {
            Ok(_) => true,
            Err(err) => {
                self.emit_tray_notice("proxy_error", &err.message).await;
                false
            }
        }
    }

    pub(crate) async fn handle_tray_toggle_system_proxy(&self) -> bool {
        let enabled = !self.inner.lock().await.config.auto_system_proxy;
        match self.set_system_proxy_locked_top(enabled, true).await {
            Ok(_) => true,
            Err(err) => {
                self.emit_tray_notice("proxy_error", &err.message).await;
                false
            }
        }
    }

    async fn set_system_proxy_locked_top(
        &self,
        enabled: bool,
        mark_config_changed: bool,
    ) -> Result<Value, DaemonProxyError> {
        let _op = self.op_lock.lock().await;
        self.set_system_proxy_locked(enabled, mark_config_changed)
            .await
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
        match self.set_tun_enabled_locked(enabled, true).await {
            Ok(_) => true,
            Err(err) => {
                self.emit_tray_notice("proxy_error", &err.message).await;
                false
            }
        }
    }

    pub(crate) async fn handle_tray_toggle_gateway(&self, gateway_id: &str) -> bool {
        let (mode, currently_enabled) = {
            let inner = self.inner.lock().await;
            (
                inner.config.mode.clone(),
                inner
                    .config
                    .gateways
                    .iter()
                    .find(|e| e.gateway_id == gateway_id)
                    .is_some_and(|e| e.enabled),
            )
        };
        let res = if mode == "global" {
            self.set_routing_mode("global", Some(gateway_id.to_owned()), false, HashMap::new())
                .await
        } else {
            self.set_gateway_enabled(gateway_id, !currently_enabled, false, None)
                .await
        };
        match res {
            Ok(_) => {
                self.emit_state(true).await;
                true
            }
            Err(err) => {
                self.emit_tray_notice("proxy_error", &err.message).await;
                false
            }
        }
    }

    pub(crate) async fn shutdown(&self) {
        self.cancel_start().await;
        let _ = self.stop().await;
    }

    async fn emit_tray_notice(&self, kind: &str, message: &str) {
        if let Some(hub) = self.hub.upgrade() {
            hub.send_event_to_ui(
                "tray.notice",
                json!({ "kind": kind, "ok": false, "message": message }),
            )
            .await;
        }
    }

    async fn activate_gateway_locked(
        &self,
        host: &SyncedHost,
        previous: SyncedGlobalDynamicProxyConfig,
        allow_prompt: bool,
        override_chain: Option<OverrideConnectChain>,
    ) -> Result<(), DaemonProxyError> {
        let next = self.inner.lock().await.config.clone();
        let step_res: Result<(), DaemonProxyError> = async {
            let ready = self
                .connect_gateway_locked(
                    host,
                    allow_prompt,
                    override_chain,
                    CancellationToken::new(),
                    Some(previous.clone()),
                )
                .await?;
            if self.inner.lock().await.phase != GlobalProxyPhase::Running {
                return Ok(());
            }
            // Fail closed even if auth failed.
            self.sync_rust_routes_locked(Some(next.clone()), None, false, None)
                .await?;
            let tun_active = {
                let inner = self.inner.lock().await;
                inner.tun_phase == TakeoverPhase::Active && inner.tun_lease.is_some()
            };
            if tun_active && next != previous {
                self.reconfigure_tun_locked(Some(next), None, false, &[], true)
                    .await?;
            }
            if ready && self.inner.lock().await.phase == GlobalProxyPhase::Running {
                let mut inner = self.inner.lock().await;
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
        if self.inner.lock().await.phase != GlobalProxyPhase::Running {
            return;
        }
        for id in attempted {
            self.disconnect_gateway_locked(id).await;
        }
        let Some(hub) = self.hub.upgrade() else {
            return;
        };
        let all_gateways = hub.state.read().await.gateways.clone();
        let previous_targets = targets_for_config(&previous, &all_gateways);
        {
            let mut inner = self.inner.lock().await;
            for &id in attempted {
                if previous_targets.iter().any(|h| h.id == id) {
                    let mut rt = GatewayRuntimeState::new(id, ProxyGatewayPhase::Failed);
                    rt.error = Some(cause.to_owned());
                    inner.runtimes.insert(id.to_owned(), rt);
                } else {
                    inner.runtimes.remove(id);
                }
            }
            inner.config = previous.clone();
        }
        self.restore_tun_routes_locked(&previous, published_tun)
            .await;
        if let Err(err) = self.sync_rust_routes_locked(None, None, false, None).await {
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
            .reconfigure_tun_locked(Some(previous.clone()), None, false, &[], reuse)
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
        mut override_chain: Option<OverrideConnectChain>,
        outer_cancel: CancellationToken,
        before_activation: Option<SyncedGlobalDynamicProxyConfig>,
    ) -> Result<bool, DaemonProxyError> {
        self.disconnect_gateway_locked(&host.id).await;
        if self.inner.lock().await.phase == GlobalProxyPhase::Stopping {
            return Ok(false);
        }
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
        if let Some(prev_cfg) = &before_activation {
            let tun_active = self.inner.lock().await.tun_phase == TakeoverPhase::Active;
            if tun_active {
                let extra = {
                    let state = hub.state.read().await;
                    resolve_gateway_control_hostname(&state, &host.id)
                        .unwrap_or_else(|| host.hostname.clone())
                };
                self.reconfigure_tun_locked(Some(prev_cfg.clone()), None, false, &[extra], false)
                    .await?;
                if self.inner.lock().await.phase != GlobalProxyPhase::Running {
                    return Ok(false);
                }
            }
        }

        let gw_cancel = outer_cancel.child_token();
        self.cancels
            .lock()
            .unwrap()
            .gateway_cancels
            .insert(host.id.clone(), gw_cancel.clone());

        let result = self
            .connect_gateway_inner(
                host,
                allow_prompt,
                override_chain.take(),
                gw_cancel.clone(),
                before_activation,
            )
            .await;

        self.cancels
            .lock()
            .unwrap()
            .gateway_cancels
            .remove(&host.id);
        result
    }

    async fn connect_gateway_inner(
        &self,
        host: &SyncedHost,
        allow_prompt: bool,
        mut override_chain: Option<OverrideConnectChain>,
        gw_cancel: CancellationToken,
        before_activation: Option<SyncedGlobalDynamicProxyConfig>,
    ) -> Result<bool, DaemonProxyError> {
        let Some(hub) = self.hub.upgrade() else {
            return Ok(false);
        };
        let target = {
            let initial = {
                let state = hub.state.read().await;
                if let Some(chain) = override_chain.take() {
                    build_gateway_connect_target_from_override(&state, chain)
                } else {
                    build_gateway_connect_target_from_state(&state, &host.id)
                }
            };
            match initial {
                Ok(t) => t,
                Err(ConnectError::Other { code, .. })
                    if allow_prompt
                        && matches!(
                            code,
                            "ssh_credentials_unavailable" | "ssh_gateway_unavailable"
                        ) =>
                {
                    match self.request_ui_gateway_credentials(&host.id).await {
                        Ok(Some(chain)) => {
                            let state = hub.state.read().await;
                            build_gateway_connect_target_from_override(&state, chain)
                        }
                        Ok(None) => {
                            let state = hub.state.read().await;
                            build_gateway_connect_target_from_state(&state, &host.id)
                        }
                        Err(msg) => Err(ConnectError::other(code, msg)),
                    }
                    .unwrap_or_else(|e| {
                        // Will be converted below via marker error.
                        GatewayConnectTarget::Page {
                            gateway: PageGateway {
                                server_host: String::new(),
                                server_port: 0,
                                client_id: String::new(),
                                token: e.message(),
                                server_fingerprint: String::new(),
                            },
                            control_hostname: String::new(),
                        }
                    })
                }
                Err(e) => {
                    let mut inner = self.inner.lock().await;
                    let mut rt = GatewayRuntimeState::new(&host.id, ProxyGatewayPhase::Failed);
                    rt.error = Some(e.message());
                    inner.runtimes.insert(host.id.clone(), rt);
                    return Ok(false);
                }
            }
        };

        if gw_cancel.is_cancelled() {
            return Ok(false);
        }

        match target {
            GatewayConnectTarget::Page {
                gateway,
                control_hostname,
            } => {
                if control_hostname.is_empty() {
                    let mut inner = self.inner.lock().await;
                    let mut rt = GatewayRuntimeState::new(&host.id, ProxyGatewayPhase::Failed);
                    rt.error = Some(if gateway.token.is_empty() {
                        "未完成网关认证或凭据缺失".into()
                    } else {
                        gateway.token
                    });
                    inner.runtimes.insert(host.id.clone(), rt);
                    return Ok(false);
                }
                let phase = if before_activation.is_none() {
                    ProxyGatewayPhase::Connected
                } else {
                    ProxyGatewayPhase::Connecting
                };
                let mut inner = self.inner.lock().await;
                inner.page_gateways.insert(
                    host.id.clone(),
                    LivePageGateway {
                        gateway,
                        control_hostname,
                        host_snapshot: host.clone(),
                    },
                );
                inner
                    .runtimes
                    .insert(host.id.clone(), GatewayRuntimeState::new(&host.id, phase));
                Ok(true)
            }
            GatewayConnectTarget::Ssh {
                mut request,
                control_hostname,
            } => {
                let normalized = normalize_control_hostname(&control_hostname);
                let tun_active = {
                    let inner = self.inner.lock().await;
                    inner.tun_phase == TakeoverPhase::Active
                        && !inner.tun_control_addresses.contains_key(&normalized)
                };
                if tun_active {
                    self.reconfigure_tun_locked(
                        before_activation.clone(),
                        None,
                        false,
                        std::slice::from_ref(&control_hostname),
                        false,
                    )
                    .await?;
                }
                if self.inner.lock().await.phase == GlobalProxyPhase::Stopping {
                    return Ok(false);
                }
                if let Some(ips) = self
                    .inner
                    .lock()
                    .await
                    .tun_control_addresses
                    .get(&normalized)
                {
                    request.direct_addresses = ips.iter().map(ToString::to_string).collect();
                }

                let policy = if allow_prompt {
                    let confirm = self.make_host_key_confirm(&host.id);
                    HostKeyPolicy::Interactive(confirm)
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
                        if !connected.newly_trusted.is_empty() {
                            let mut state = hub.state.write().await;
                            for rec in connected.newly_trusted {
                                state.record_known_host(rec);
                            }
                        }
                        let monitor =
                            self.spawn_ssh_gateway_watcher(host.id.clone(), connected.session_id);
                        let mut inner = self.inner.lock().await;
                        inner.ssh_gateways.insert(
                            host.id.clone(),
                            LiveSshGateway {
                                session_id: connected.session_id,
                                control_hostname,
                                monitor_task: monitor,
                            },
                        );
                        let phase = if before_activation.is_none() {
                            ProxyGatewayPhase::Connected
                        } else {
                            ProxyGatewayPhase::Connecting
                        };
                        inner
                            .runtimes
                            .insert(host.id.clone(), GatewayRuntimeState::new(&host.id, phase));
                        Ok(true)
                    }
                    Err(err) => {
                        let mut rt = GatewayRuntimeState::new(&host.id, ProxyGatewayPhase::Failed);
                        rt.error = Some(err.message());
                        if let ConnectError::HostKeyChanged {
                            prompt,
                            expected_key_type,
                            expected_fingerprint,
                        } = &err
                        {
                            rt.host_key_failure = Some(HostKeyFailurePayload {
                                presented: HostKeyRecordPayload {
                                    protocol: "ssh".into(),
                                    hostname: prompt.hostname.clone(),
                                    port: prompt.port,
                                    key_type: prompt.key_type.clone(),
                                    fingerprint: prompt.fingerprint.clone(),
                                },
                                trusted: Some(HostKeyRecordPayload {
                                    protocol: "ssh".into(),
                                    hostname: prompt.hostname.clone(),
                                    port: prompt.port,
                                    key_type: expected_key_type.clone(),
                                    fingerprint: expected_fingerprint.clone(),
                                }),
                            });
                        }
                        self.inner.lock().await.runtimes.insert(host.id.clone(), rt);
                        self.emit_state(false).await;
                        Ok(false)
                    }
                }
            }
        }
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
        if let Some(raw_chain) = reply.get("overrideChain").filter(|v| !v.is_null()) {
            let parsed: OverrideConnectChain = serde_json::from_value(raw_chain.clone())
                .map_err(|_| "未完成网关认证或凭据缺失".to_owned())?;
            return Ok(Some(parsed));
        }
        Ok(None)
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
                                presented: HostKeyRecordPayload {
                                    protocol: "ssh".into(),
                                    hostname: prompt.hostname.clone(),
                                    port: prompt.port,
                                    key_type: prompt.key_type.clone(),
                                    fingerprint: prompt.fingerprint.clone(),
                                },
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
                let approved = res
                    .as_ref()
                    .ok()
                    .and_then(|v| v.get("approved").and_then(Value::as_bool))
                    == Some(true);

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
        if let Some(c) = self
            .cancels
            .lock()
            .unwrap()
            .gateway_cancels
            .remove(gateway_id)
        {
            c.cancel();
        }
        let ssh = {
            let mut inner = self.inner.lock().await;
            inner.page_gateways.remove(gateway_id);
            inner.ssh_gateways.remove(gateway_id)
        };
        if let Some(live) = ssh {
            live.monitor_task.abort();
            self.engine.disconnect_ssh_gateway(live.session_id).await;
        }
    }

    async fn close_all_gateways_locked(&self) {
        {
            let mut reg = self.cancels.lock().unwrap();
            for c in reg.gateway_cancels.values() {
                c.cancel();
            }
            reg.gateway_cancels.clear();
        }
        let ssh_list: Vec<LiveSshGateway> = {
            let mut inner = self.inner.lock().await;
            inner.page_gateways.clear();
            inner.ssh_gateways.drain().map(|(_, v)| v).collect()
        };
        for live in ssh_list {
            live.monitor_task.abort();
            self.engine.disconnect_ssh_gateway(live.session_id).await;
        }
    }

    async fn reconfigure_running_locked(&self, keep_control: bool) -> Result<(), DaemonProxyError> {
        let tun_active = {
            let inner = self.inner.lock().await;
            inner.tun_phase == TakeoverPhase::Active && inner.tun_lease.is_some()
        };
        if tun_active {
            self.reconfigure_tun_locked(None, None, false, &[], keep_control)
                .await?;
        }
        self.sync_rust_routes_locked(None, None, false, None).await
    }

    async fn controls_are_pinned(&self, cfg: &SyncedGlobalDynamicProxyConfig) -> bool {
        let Some(hub) = self.hub.upgrade() else {
            return false;
        };
        let gateways = hub.state.read().await.gateways.clone();
        let inner = self.inner.lock().await;
        let hosts: HashSet<_> = collect_control_hosts(
            &targets_for_config(cfg, &gateways),
            &gateways,
            inner.chained_upstream.as_ref(),
            &[],
            &inner.ssh_gateways,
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

    async fn reconfigure_tun_locked(
        &self,
        config_override: Option<SyncedGlobalDynamicProxyConfig>,
        upstream_override: Option<UpstreamProxyConfig>,
        clear_upstream: bool,
        extra_control_hosts: &[String],
        keep_control_addresses: bool,
    ) -> Result<(), DaemonProxyError> {
        let Some(hub) = self.hub.upgrade() else {
            return Ok(());
        };
        let all_gateways = hub.state.read().await.gateways.clone();
        let (lease, cfg, hosts, spec) = {
            let inner = self.inner.lock().await;
            let Some(lease) = inner.tun_lease.clone() else {
                return Ok(());
            };
            if inner.tun_phase != TakeoverPhase::Active || inner.phase == GlobalProxyPhase::Stopping
            {
                return Ok(());
            }
            let cfg = config_override.unwrap_or_else(|| inner.config.clone());
            let targets = targets_for_config(&cfg, &all_gateways);
            let upstream = if clear_upstream {
                None
            } else {
                upstream_override.or_else(|| inner.chained_upstream.clone())
            };
            let spec = build_tun_spec(&cfg, &targets, keep_control_addresses);
            let hosts = collect_control_hosts(
                &targets,
                &all_gateways,
                upstream.as_ref(),
                extra_control_hosts,
                &inner.ssh_gateways,
            );
            (lease, cfg, hosts, spec)
        };
        let _ = cfg;

        let cancel = CancellationToken::new();
        self.cancels.lock().unwrap().route_update_cancel = Some(cancel.clone());
        let res = tokio::select! {
            _ = cancel.cancelled() => None,
            out = lease.reconfigure(&spec, &hosts) => Some(out),
        };
        self.cancels.lock().unwrap().route_update_cancel = None;

        match res {
            Some(Ok(addresses)) => {
                self.inner.lock().await.tun_control_addresses = addresses;
                Ok(())
            }
            Some(Err(err)) => Err(DaemonProxyError::new(err.code, err.message)),
            None => Ok(()),
        }
    }

    async fn sync_rust_routes_locked(
        &self,
        config_override: Option<SyncedGlobalDynamicProxyConfig>,
        upstream_override: Option<UpstreamProxyConfig>,
        clear_upstream: bool,
        tun_active_override: Option<bool>,
    ) -> Result<(), DaemonProxyError> {
        let Some(hub) = self.hub.upgrade() else {
            return Ok(());
        };
        let all_gateways = hub.state.read().await.gateways.clone();
        let (proxy_id, engine_json, bindings) = {
            let inner = self.inner.lock().await;
            let Some(proxy_id) = inner.proxy_id else {
                return Ok(());
            };
            if inner.phase == GlobalProxyPhase::Stopping {
                return Ok(());
            }
            let cfg = config_override.unwrap_or_else(|| inner.config.clone());
            let targets = targets_for_config(&cfg, &all_gateways);
            let upstream = if clear_upstream {
                None
            } else {
                upstream_override.or_else(|| inner.chained_upstream.clone())
            };
            let is_tun_on = tun_active_override
                .unwrap_or(inner.tun_phase == TakeoverPhase::Active || inner.tun_lease.is_some());
            let (json, bindings) = build_engine_payload(
                &cfg,
                &targets,
                &inner.ssh_gateways,
                &inner.page_gateways,
                upstream.as_ref(),
                is_tun_on,
                &inner.tun_control_addresses,
            );
            (proxy_id, json, bindings)
        };

        let cancel = CancellationToken::new();
        self.cancels.lock().unwrap().route_update_cancel = Some(cancel.clone());
        let res = tokio::select! {
            _ = cancel.cancelled() => None,
            out = self.engine.update_routes(proxy_id, engine_json, bindings) => Some(out),
        };
        self.cancels.lock().unwrap().route_update_cancel = None;

        match res {
            Some(Ok(())) | None => Ok(()),
            Some(Err(msg)) => Err(DaemonProxyError::new("proxy_update_failed", msg)),
        }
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
            let still_same = {
                let mut inner = mgr.inner.lock().await;
                if inner
                    .ssh_gateways
                    .get(&gateway_id)
                    .is_some_and(|g| g.session_id == session_id)
                {
                    inner.ssh_gateways.remove(&gateway_id);
                    if inner.phase != GlobalProxyPhase::Running || inner.proxy_id.is_none() {
                        false
                    } else {
                        let mut rt =
                            GatewayRuntimeState::new(&gateway_id, ProxyGatewayPhase::Failed);
                        rt.error = Some(reason);
                        inner.runtimes.insert(gateway_id.clone(), rt);
                        true
                    }
                } else {
                    false
                }
            };
            if still_same {
                if let Err(err) = mgr.sync_rust_routes_locked(None, None, false, None).await {
                    mgr.inner.lock().await.error = Some(err.message);
                }
                let tun_active = mgr.inner.lock().await.tun_phase == TakeoverPhase::Active;
                if tun_active {
                    let _ = mgr
                        .reconfigure_tun_locked(None, None, false, &[], false)
                        .await;
                    let _ = mgr.sync_rust_routes_locked(None, None, false, None).await;
                }
                mgr.emit_state(false).await;
            }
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
            loop {
                if *done_rx.borrow_and_update() {
                    break;
                }
                if done_rx.changed().await.is_err() {
                    return;
                }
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
            if let Err(err) = lease.restore().await {
                let mut inner = mgr.inner.lock().await;
                inner.tun_phase = TakeoverPhase::RestoreFailed;
                inner.tun_error = Some(err.message);
                drop(inner);
                mgr.emit_state(false).await;
                return;
            }
            let (is_running, has_proxy) = {
                let mut inner = mgr.inner.lock().await;
                inner.tun_lease = None;
                inner.tun_control_addresses.clear();
                inner.tun_phase = TakeoverPhase::Off;
                inner.tun_error = Some("虚拟网卡已意外断开，已恢复网络设置".into());
                inner.config.tun_enabled = false;
                (
                    inner.phase == GlobalProxyPhase::Running,
                    inner.proxy_id.is_some(),
                )
            };
            if is_running && has_proxy {
                let _ = mgr
                    .sync_rust_routes_locked(None, None, false, Some(false))
                    .await;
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
            let mut last_sent = 0u64;
            let mut last_recv = 0u64;
            let mut last_at: Option<Instant> = None;
            type TrafficFingerprint = (u64, u64, u64, u64, Vec<(String, u64, u64)>);
            let mut last_emitted: Option<TrafficFingerprint> = None;

            loop {
                tick.tick().await;
                let Some(mgr) = mgr_weak.upgrade() else {
                    break;
                };
                let Some(hub) = hub_weak.upgrade() else {
                    break;
                };
                let visible = {
                    let state = hub.state.read().await;
                    state.ui_attached && state.ui_visible
                };
                if !visible {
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
                let (send_bps, recv_bps) = match last_at {
                    Some(prev) => {
                        let ms = now.saturating_duration_since(prev).as_millis() as u64;
                        (
                            snapshot
                                .sent
                                .saturating_sub(last_sent)
                                .saturating_mul(1000)
                                .checked_div(ms)
                                .unwrap_or(0),
                            snapshot
                                .received
                                .saturating_sub(last_recv)
                                .saturating_mul(1000)
                                .checked_div(ms)
                                .unwrap_or(0),
                        )
                    }
                    None => (0, 0),
                };
                last_sent = snapshot.sent;
                last_recv = snapshot.received;
                last_at = Some(now);
                let gw_totals: Vec<(String, u64, u64)> = snapshot
                    .gateways
                    .iter()
                    .map(|gw| (gw.gateway_id.clone(), gw.sent, gw.received))
                    .collect();
                let fingerprint = (
                    snapshot.sent,
                    snapshot.received,
                    send_bps,
                    recv_bps,
                    gw_totals,
                );
                let unchanged = last_emitted.as_ref() == Some(&fingerprint);
                if !unchanged {
                    last_emitted = Some(fingerprint);
                }

                let payload = {
                    let mut inner = mgr.inner.lock().await;
                    if inner.proxy_id != Some(proxy_id) || inner.phase != GlobalProxyPhase::Running
                    {
                        continue;
                    }
                    inner.total_sent_bytes = snapshot.sent;
                    inner.total_received_bytes = snapshot.received;
                    inner.send_bps = send_bps;
                    inner.receive_bps = recv_bps;
                    for gw in &snapshot.gateways {
                        if let Some(rt) = inner.runtimes.get_mut(&gw.gateway_id) {
                            rt.sent_bytes = gw.sent;
                            rt.received_bytes = gw.received;
                        }
                    }
                    if unchanged {
                        continue;
                    }
                    json!({
                        "totalSentBytes": snapshot.sent,
                        "totalReceivedBytes": snapshot.received,
                        "sendBytesPerSecond": send_bps,
                        "receiveBytesPerSecond": recv_bps,
                        "gateways": snapshot.gateways.iter().map(|gw| json!({
                            "gatewayId": gw.gateway_id,
                            "sentBytes": gw.sent,
                            "receivedBytes": gw.received,
                        })).collect::<Vec<_>>(),
                    })
                };
                hub.send_event_to_ui("proxy.traffic", payload).await;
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

fn check_cancelled(cancel: &CancellationToken) -> Result<(), DaemonProxyError> {
    if cancel.is_cancelled() {
        Err(DaemonProxyError::new("cancelled", "连接已取消"))
    } else {
        Ok(())
    }
}

fn check_rule_removal(active: &[SyncedProxyRule], next: &[SyncedProxyRule]) -> Result<(), String> {
    if active.is_empty() {
        return Ok(());
    }
    if next.len() < active.len() {
        return Err("请先停用网关或停止代理再移除规则".into());
    }
    Ok(())
}

fn targets_for_config(
    cfg: &SyncedGlobalDynamicProxyConfig,
    gateways: &HashMap<String, SyncedHost>,
) -> Vec<SyncedHost> {
    if cfg.mode == "global" {
        let Some(id) = cfg.global_gateway_id.as_deref() else {
            return Vec::new();
        };
        if id.is_empty() || !cfg.has_gateway(id) {
            return Vec::new();
        }
        return gateways.get(id).cloned().into_iter().collect();
    }
    cfg.gateways
        .iter()
        .filter(|e| e.enabled)
        .filter_map(|e| gateways.get(&e.gateway_id).cloned())
        .collect()
}

fn build_tun_spec(
    cfg: &SyncedGlobalDynamicProxyConfig,
    targets: &[SyncedHost],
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
                    .map(SyncedProxyRule::to_tun_rule)
                    .collect(),
            })
            .collect(),
        keep_control_addresses,
        system_proxy_enabled: cfg.auto_system_proxy,
    }
}

fn collect_control_hosts(
    targets: &[SyncedHost],
    all_gateways: &HashMap<String, SyncedHost>,
    upstream: Option<&UpstreamProxyConfig>,
    extra: &[String],
    ssh_connections: &HashMap<String, LiveSshGateway>,
) -> Vec<String> {
    let dummy_state_gateways = all_gateways;
    let mut seen = HashSet::new();
    let mut out = Vec::new();
    let mut push = |raw: &str| {
        let trimmed = raw.trim();
        if !trimmed.is_empty() && seen.insert(trimmed.to_owned()) {
            out.push(trimmed.to_owned());
        }
    };
    for h in targets {
        let first_hop = resolve_control_hostname_in_map(dummy_state_gateways, &h.id)
            .unwrap_or_else(|| h.hostname.clone());
        push(&first_hop);
    }
    for conn in ssh_connections.values() {
        push(&conn.control_hostname);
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

fn resolve_control_hostname_in_map(
    gateways: &HashMap<String, SyncedHost>,
    gateway_id: &str,
) -> Option<String> {
    let root = gateways.get(gateway_id)?;
    let mut current = root;
    let mut visited = HashSet::new();
    visited.insert(root.id.as_str());
    while current.gateway_type != "page" {
        let Some(next_id) = current.gateway_id.as_deref() else {
            break;
        };
        if !visited.insert(next_id) || visited.len() > 6 {
            return Some(root.hostname.clone());
        }
        let Some(next) = gateways.get(next_id) else {
            return Some(root.hostname.clone());
        };
        current = next;
    }
    Some(current.hostname.clone())
}

fn build_engine_payload(
    cfg: &SyncedGlobalDynamicProxyConfig,
    targets: &[SyncedHost],
    ssh_gateways: &HashMap<String, LiveSshGateway>,
    page_gateways: &HashMap<String, LivePageGateway>,
    upstream: Option<&UpstreamProxyConfig>,
    tun_active: bool,
    tun_control_addresses: &HashMap<String, Vec<IpAddr>>,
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
            tun_control_addresses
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
        .map(|h| ProxyGatewayBinding {
            gateway_id: h.id.clone(),
            ssh_gateway_id: ssh_gateways.get(&h.id).map(|g| g.session_id),
            page_gateway: page_gateways.get(&h.id).map(|g| g.gateway.clone()),
        })
        .collect();
    (json, bindings)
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

fn first_line_str(raw: &str) -> String {
    raw.lines().next().unwrap_or(raw).trim().to_owned()
}

pub(crate) fn map_proxy_ipc_error(err: DaemonProxyError) -> super::protocol::IpcError {
    super::protocol::IpcError::new(err.code, err.message)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::api::proxy::ProxyGatewayTraffic;
    use crate::daemon::{
        proxy_os::{SystemProxyError, UpstreamProxyEndpoint, UpstreamProxyProtocol},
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
        traffic: Mutex<ProxyTraffic>,
        ssh_exit_notify: Mutex<HashMap<u32, oneshot::Sender<()>>>,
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
                traffic: Mutex::new(ProxyTraffic {
                    sent: 100,
                    received: 250,
                    gateways: vec![ProxyGatewayTraffic {
                        gateway_id: "gw-ssh".into(),
                        sent: 100,
                        received: 250,
                    }],
                }),
                ssh_exit_notify: Mutex::new(HashMap::new()),
                next_ssh_id: StdMutex::new(500),
            })
        }
    }

    impl ProxyEngineBackend for FakeEngine {
        fn connect_ssh_gateway(
            &self,
            _request: ConnectChainRequest,
            policy: HostKeyPolicy,
            _cancel: CancellationToken,
        ) -> BoxFuture<'static, Result<ConnectedChain, ConnectError>> {
            let mode = self.ssh_mode.lock().unwrap().clone();
            let id = {
                let mut g = self.next_ssh_id.lock().unwrap();
                *g += 1;
                *g
            };
            Box::pin(async move {
                match mode.as_str() {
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

        fn read_traffic(&self, _proxy_id: u32) -> BoxFuture<'static, Option<ProxyTraffic>> {
            let snap = self.traffic.try_lock().ok().map(|t| ProxyTraffic {
                sent: t.sent,
                received: t.received,
                gateways: t
                    .gateways
                    .iter()
                    .map(|g| ProxyGatewayTraffic {
                        gateway_id: g.gateway_id.clone(),
                        sent: g.sent,
                        received: g.received,
                    })
                    .collect(),
            });
            Box::pin(async move { snap })
        }

        fn wait_proxy_exit(
            &self,
            _proxy_id: u32,
        ) -> BoxFuture<'static, Result<Option<String>, String>> {
            Box::pin(std::future::pending())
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
            _spec: ProxyPortSpec,
            _with_tun: bool,
        ) -> BoxFuture<'_, Result<Arc<dyn SystemProxyLeaseHandle>, SystemProxyError>> {
            let fail = std::mem::take(&mut *self.fail_restore_once.lock().unwrap());
            let lease = Arc::new(FakeSpLease {
                upstream: Some(UpstreamProxyConfig {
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
            *self.restored_count.lock().unwrap() += 1;
            let _ = self.done_tx.send(true);
            Box::pin(async { Ok(()) })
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
                restored_count: StdMutex::new(0),
            });
            *self.last_lease.lock().unwrap() = Some(lease.clone());
            Box::pin(async move { Ok(lease as Arc<dyn ProxyTunLeaseHandle>) })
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
        let targets = vec![SyncedHost {
            id: "gw1".into(),
            name: "GW1".into(),
            hostname: "gw1.example.com".into(),
            port: 22,
            ..SyncedHost::default()
        }];
        let (json, _) = build_engine_payload(
            &cfg,
            &targets,
            &HashMap::new(),
            &HashMap::new(),
            Some(&upstream),
            true,
            &pinned,
        );
        assert!(crate::proxy::validate_multi_config_json_for_test(&json).is_ok());
    }
}
