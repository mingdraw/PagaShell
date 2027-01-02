//! Synchronized domain snapshot and runtime state owned by the daemon.
use std::{
    borrow::{Borrow, Cow},
    collections::{HashMap, VecDeque},
    fmt,
    hash::{Hash, Hasher},
    sync::{Arc, Mutex},
};

use serde::{Deserialize, Deserializer, Serialize};
use serde_json::Value;
use tokio::sync::{mpsc, oneshot};
use zeroize::Zeroizing;

use super::{
    protocol::{IpcError, IpcMessage},
    proxy::{GlobalProxyPhase, TakeoverPhase},
    tray_menu::TrayMenuState,
};

fn intern_known_str(raw: String) -> Cow<'static, str> {
    match raw.as_str() {
        "ssh" => Cow::Borrowed("ssh"),
        "page" => Cow::Borrowed("page"),
        "pagacode" => Cow::Borrowed("pagacode"),
        "rdp" => Cow::Borrowed("rdp"),
        "vnc" => Cow::Borrowed("vnc"),
        "telnet" => Cow::Borrowed("telnet"),
        _ => Cow::Owned(raw),
    }
}

fn deserialize_known_str<'de, D>(
    deserializer: D,
) -> std::result::Result<Cow<'static, str>, D::Error>
where
    D: Deserializer<'de>,
{
    let raw = String::deserialize(deserializer)?;
    Ok(intern_known_str(raw))
}

fn default_ssh_cow() -> Cow<'static, str> {
    Cow::Borrowed("ssh")
}

#[derive(Clone, Debug, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub(crate) struct SyncedHost {
    pub id: String,
    pub name: String,
    pub hostname: String,
    pub port: u16,
    pub username: String,
    #[serde(default)]
    pub is_gateway: bool,
    #[serde(default)]
    pub gateway_id: Option<String>,
    #[serde(
        default = "default_ssh_cow",
        deserialize_with = "deserialize_known_str"
    )]
    pub gateway_type: Cow<'static, str>,
    #[serde(default)]
    pub identity_id: Option<String>,
    #[serde(default)]
    pub ssh_auth: Option<String>,
    #[serde(default)]
    pub ssh_agent_fingerprint: Option<String>,
    #[serde(default)]
    pub page_client_id: String,
    #[serde(default)]
    pub page_server_fingerprint: String,
    #[serde(default)]
    pub secret_ref: Option<String>,
    #[serde(
        default = "default_ssh_cow",
        deserialize_with = "deserialize_known_str"
    )]
    pub service_type: Cow<'static, str>,
    #[serde(default)]
    pub mosh_enabled: bool,
    #[serde(default)]
    pub x11_enabled: bool,
    #[serde(default)]
    pub proxy_config_json: String,
    #[serde(default)]
    pub tags: Vec<String>,
    #[serde(default)]
    pub has_saved_credentials: Option<bool>,
    #[serde(default)]
    pub note: String,
    #[serde(default)]
    pub folder_id: Option<String>,
    #[serde(default)]
    pub sort_order: i32,
}

impl SyncedHost {
    pub(crate) fn supports_ssh_channels(&self) -> bool {
        self.service_type == "ssh" && !self.mosh_enabled
    }

    pub(crate) fn is_ssh(&self) -> bool {
        self.service_type == "ssh"
    }

    pub(crate) fn display_address_with_user(&self, username: &str) -> String {
        let user = if username.is_empty() {
            String::new()
        } else {
            format!("{username}@")
        };
        if self.is_ssh() && self.port == 22 {
            format!("{user}{}", self.hostname)
        } else if self.hostname.contains(':') {
            format!("{user}[{}]:{}", self.hostname, self.port)
        } else {
            format!("{user}{}:{}", self.hostname, self.port)
        }
    }
}

#[derive(Clone, Debug, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub(crate) struct SyncedIdentity {
    pub id: String,
    pub name: String,
    pub username: String,
    #[serde(default)]
    pub auth_type: i32,
    #[serde(
        default = "default_ssh_cow",
        deserialize_with = "deserialize_known_str"
    )]
    pub service_type: Cow<'static, str>,
    #[serde(default)]
    pub agent_fingerprint: Option<String>,
    #[serde(default)]
    pub secret_ref: Option<String>,
    #[serde(default)]
    pub passphrase_ref: Option<String>,
}

#[derive(Clone, Debug, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub(crate) struct SyncedKnownHost {
    #[serde(
        default = "default_ssh_cow",
        deserialize_with = "deserialize_known_str"
    )]
    pub protocol: Cow<'static, str>,
    pub hostname: String,
    pub port: u16,
    pub key_type: String,
    pub fingerprint: String,
}

#[derive(Clone, Debug, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub(crate) struct SyncedUiSession {
    pub id: String,
    pub title: String,
    pub kind: String,
    pub phase: String,
    #[serde(default)]
    pub host_id: Option<String>,
    #[serde(default)]
    pub is_local_shell: bool,
    #[serde(default)]
    pub mosh_enabled: bool,
    #[serde(default)]
    pub is_vnc: bool,
    #[serde(default)]
    pub is_x11_forwarding: bool,
    #[serde(default)]
    pub x11_active: bool,
    #[serde(default)]
    pub x11_status: Option<String>,
    #[serde(default)]
    pub needs_proxy_cleanup: bool,
    #[serde(default)]
    pub proxy_summary: Option<String>,
    #[serde(default)]
    pub hostname: String,
    #[serde(default)]
    pub port: u16,
    #[serde(default)]
    pub username: String,
    #[serde(default)]
    pub protocol: String,
    #[serde(default)]
    pub via_gateway: bool,
    #[serde(default)]
    pub active: bool,
    #[serde(default)]
    pub supports_ops: bool,
    #[serde(default)]
    pub supports_exec: bool,
    #[serde(default)]
    pub supports_file_ops: bool,
    #[serde(default)]
    pub supports_remote_code: bool,
    #[serde(default)]
    pub supports_desktop: bool,
}

#[derive(Clone, Copy, Debug, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub(crate) enum ProjectBackend {
    #[default]
    Ssh,
    Node,
}

#[derive(Clone, Copy, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub(crate) enum CodeNodeMode {
    Direct,
    PageReverse,
    PageForward,
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct SyncedCodeNode {
    pub id: String,
    pub name: String,
    pub mode: CodeNodeMode,
    #[serde(default)]
    pub hostname: String,
    pub port: u16,
    pub gateway_id: Option<String>,
    pub secret_ref: String,
}

impl SyncedCodeNode {
    pub(super) fn valid(&self) -> bool {
        let direct = self.mode == CodeNodeMode::Direct;
        let target_ok = if self.mode == CodeNodeMode::PageReverse {
            self.hostname.is_empty() && self.port == 9443
        } else {
            self.port != 0 && Self::valid_hostname(&self.hostname)
        };
        super::mcp::valid_project_id(&self.id)
            && SyncedCodeProject::valid_text(&self.name, 80)
            && self.secret_ref == format!("pagacode.node.{}", self.id)
            && target_ok
            && self.gateway_id.as_ref().map_or(direct, |id| {
                SyncedCodeProject::valid_text(id, 256) && !id.contains(['/', '@', ':'])
            })
    }

    pub(super) fn valid_hostname(value: &str) -> bool {
        SyncedCodeProject::valid_text(value, 253)
            && !value.chars().any(char::is_whitespace)
            && !value.contains(['/', '\\', '@', '[', ']', '#', '?'])
            && (!value.contains(':') || value.parse::<std::net::Ipv6Addr>().is_ok())
    }
}

#[derive(Clone, Debug, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub(crate) struct SyncedCodeProject {
    pub id: String,
    pub name: String,
    #[serde(default)]
    pub backend: ProjectBackend,
    #[serde(default)]
    pub node_id: String,
    #[serde(default)]
    pub host_id: String,
    pub address: String,
    pub selector: String,
    #[serde(default = "default_project_access")]
    pub access: String,
    #[serde(default)]
    pub writable: bool,
    #[serde(default)]
    pub run: bool,
}

impl SyncedCodeProject {
    pub(crate) fn client_name(&self) -> String {
        let prefix: String = self.id.chars().take(8).collect();
        format!("pagacode_{prefix}")
    }

    pub(crate) fn valid_text(value: &str, max_utf16: usize) -> bool {
        !value.trim().is_empty()
            && value.encode_utf16().count() <= max_utf16
            && !contains_unsafe_project_text(value)
    }

    pub(crate) fn valid_selector(value: &str) -> bool {
        if !Self::valid_text(value, 2048) {
            return false;
        }
        let is_id = !value.is_empty()
            && value.len() <= 64
            && value
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-');
        if is_id {
            return true;
        }
        let bytes = value.as_bytes();
        let is_abs = value.starts_with('/')
            || value.starts_with(r"\\")
            || (bytes.len() >= 3
                && bytes[0].is_ascii_alphabetic()
                && bytes[1] == b':'
                && (bytes[2] == b'/' || bytes[2] == b'\\'));
        is_abs && !value.split(['/', '\\']).any(|part| part == "..")
    }

    pub(crate) fn validate(&self) -> Result<(), &'static str> {
        let id_ok = super::mcp::valid_project_id(&self.id);
        let binding_ok = match self.backend {
            ProjectBackend::Ssh => self.node_id.is_empty() && Self::valid_text(&self.host_id, 256),
            ProjectBackend::Node => {
                self.host_id.is_empty() && super::mcp::valid_project_id(&self.node_id)
            }
        };
        let access_ok = matches!(self.access.as_str(), "status" | "view" | "code");
        if !id_ok
            || !Self::valid_text(&self.name, 80)
            || !binding_ok
            || !Self::valid_text(&self.address, 1024)
            || !Self::valid_selector(&self.selector)
            || !access_ok
            || (self.writable && self.access != "code")
        {
            return Err("protocol_mismatch");
        }
        Ok(())
    }
}

fn default_project_access() -> String {
    "status".into()
}

fn contains_unsafe_project_text(value: &str) -> bool {
    if value
        .chars()
        .any(|c| matches!(c as u32, 0x00..=0x1f | 0x7f))
    {
        return true;
    }
    let lower = value.to_ascii_lowercase();
    if lower.contains("://") || lower.contains("private key") {
        return true;
    }
    const KEYS: &[&str] = &[
        "password",
        "secret",
        "api_key",
        "api-key",
        "apikey",
        "token",
        "authorization",
    ];
    for kw in KEYS {
        let mut search_from = 0usize;
        while let Some(pos) = lower[search_from..].find(kw) {
            let after = &lower[search_from + pos + kw.len()..];
            let trimmed = after.trim_start();
            if trimmed.starts_with(':') || trimmed.starts_with('=') {
                return true;
            }
            search_from += pos + kw.len();
        }
    }
    false
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(default, rename_all = "camelCase")]
pub(crate) struct SyncedSettings {
    pub language_code: String,
    pub minimize_to_tray_on_close: bool,
    pub saving_minimize_to_tray_on_close: bool,
    pub experimental_remote_code: bool,
    pub ssh_agent_endpoint: Option<String>,
    pub port_forward_config: Option<Value>,
    pub dynamic_proxy_config: Option<Value>,
    pub x11_service_ids: Vec<String>,
    pub mcp_config: Option<Value>,
    pub code_projects: Option<Value>,
    pub code_nodes: Vec<SyncedCodeNode>,
}

/// UI-only preferences. Applying these must not reset service configuration.
#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct TrayPreferences {
    pub language_code: String,
    pub minimize_to_tray_on_close: bool,
    pub saving_minimize_to_tray_on_close: bool,
}

impl Default for SyncedSettings {
    fn default() -> Self {
        Self {
            language_code: "zh_CN".into(),
            minimize_to_tray_on_close: false,
            saving_minimize_to_tray_on_close: false,
            experimental_remote_code: false,
            ssh_agent_endpoint: None,
            port_forward_config: None,
            dynamic_proxy_config: None,
            x11_service_ids: Vec::new(),
            mcp_config: None,
            code_projects: None,
            code_nodes: Vec::new(),
        }
    }
}

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
#[serde(default, rename_all = "camelCase")]
pub(crate) struct DaemonSnapshot {
    pub settings: SyncedSettings,
    pub hosts: Vec<SyncedHost>,
    pub gateways: Vec<SyncedHost>,
    pub identities: Vec<SyncedIdentity>,
    pub known_hosts: Vec<SyncedKnownHost>,
    pub ui_sessions: Vec<SyncedUiSession>,
}

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct ForwardTrayEntry {
    pub host_id: String,
    pub label: String,
    pub checked: bool,
    pub enabled: bool,
}

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct X11TrayEntry {
    pub id: String,
    pub label: String,
    pub is_stop: bool,
    pub checked: bool,
    pub enabled: bool,
}

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct ProxyGatewayTrayEntry {
    pub gateway_id: String,
    pub label: String,
    pub checked: bool,
    pub enabled: bool,
}

/// Summary populated by the background service orchestrators (Milestones 2–4)
/// and rendered immediately into the native tray menu.
#[derive(Clone, Debug, Default, Serialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct RunningServiceSummary {
    pub port_forward_configured: bool,
    pub port_forward_running: usize,
    pub port_forward_busy: usize,
    pub port_forward_entries: Vec<ForwardTrayEntry>,
    pub port_forward_overflow: usize,

    pub x11_supported: bool,
    pub x11_running: usize,
    pub x11_busy: bool,
    pub x11_interrupted: bool,
    pub x11_has_terminals: bool,
    pub x11_entries: Vec<X11TrayEntry>,
    pub x11_overflow: usize,

    pub proxy_configured: bool,
    pub proxy_phase: Option<GlobalProxyPhase>,
    pub proxy_system_supported: bool,
    pub proxy_system_phase: Option<TakeoverPhase>,
    pub proxy_system_enabled: bool,
    pub proxy_tun_supported: bool,
    pub proxy_tun_installed: bool,
    pub proxy_tun_phase: Option<TakeoverPhase>,
    pub proxy_tun_enabled: bool,
    pub proxy_mode: String,
    pub proxy_http_port: Option<u16>,
    pub proxy_socks_port: Option<u16>,
    pub proxy_gateways_connected: usize,
    pub proxy_gateways_failed: usize,
    pub proxy_gateways: Vec<ProxyGatewayTrayEntry>,
    pub proxy_gateways_overflow: usize,
}

impl RunningServiceSummary {
    pub(super) fn proxy_needs_restore(&self) -> bool {
        [self.proxy_system_phase, self.proxy_tun_phase]
            .contains(&Some(TakeoverPhase::RestoreFailed))
    }

    pub(super) fn snapshot(&self) -> Value {
        let mut value = serde_json::json!(self);
        // daemon.status uses empty strings before the first tray update.
        for key in ["proxyPhase", "proxySystemPhase", "proxyTunPhase"] {
            if value[key].is_null() {
                value[key] = "".into();
            }
        }
        value["proxyNeedsRestore"] = self.proxy_needs_restore().into();
        value["proxyBusy"] = self
            .proxy_phase
            .is_some_and(GlobalProxyPhase::is_busy)
            .into();
        value["proxySystemBusy"] = self
            .proxy_system_phase
            .is_some_and(TakeoverPhase::is_busy)
            .into();
        value["proxyTunBusy"] = self
            .proxy_tun_phase
            .is_some_and(TakeoverPhase::is_busy)
            .into();
        value
    }
}

#[derive(Default)]
pub(crate) struct SecretVault {
    entries: HashMap<String, (Zeroizing<String>, u64)>,
    membership_revision: u64,
    value_revision: u64,
}

impl SecretVault {
    pub(crate) fn apply_updates(&mut self, updates: HashMap<String, Option<String>>) {
        for (key, value) in updates {
            let changed = match value {
                Some(secret) => {
                    let secret = Zeroizing::new(secret);
                    if self.get(&key) == Some(secret.as_str()) {
                        continue;
                    }
                    self.value_revision = self.value_revision.wrapping_add(1);
                    self.entries
                        .insert(key, (secret, self.value_revision))
                        .is_none()
                }
                None => self.entries.remove(&key).is_some(),
            };
            if changed {
                self.membership_revision = self.membership_revision.wrapping_add(1);
            }
        }
    }

    pub(crate) fn get(&self, key: &str) -> Option<&str> {
        self.entries.get(key).map(|v| v.0.as_str())
    }

    pub(super) fn revision(&self, key: &str) -> Option<u64> {
        self.entries.get(key).map(|v| v.1)
    }

    pub(crate) fn contains(&self, key: &str) -> bool {
        self.entries.contains_key(key)
    }

    pub(crate) fn clear(&mut self) {
        self.entries.clear();
        self.membership_revision = self.membership_revision.wrapping_add(1);
    }

    pub(crate) fn len(&self) -> usize {
        self.entries.len()
    }
}

impl fmt::Debug for SecretVault {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "SecretVault({} entries)", self.entries.len())
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Hash)]
struct EndpointKey {
    protocol: Cow<'static, str>,
    port: u16,
    hostname: String,
}

#[derive(Clone, Copy, PartialEq, Eq, Hash)]
struct EndpointKeyRef<'a> {
    protocol: &'a str,
    port: u16,
    hostname: &'a str,
}

trait EndpointLookupKey {
    fn as_lookup_key(&self) -> EndpointKeyRef<'_>;
}

impl EndpointLookupKey for EndpointKey {
    fn as_lookup_key(&self) -> EndpointKeyRef<'_> {
        EndpointKeyRef {
            protocol: self.protocol.as_ref(),
            port: self.port,
            hostname: self.hostname.as_str(),
        }
    }
}

impl EndpointLookupKey for EndpointKeyRef<'_> {
    fn as_lookup_key(&self) -> EndpointKeyRef<'_> {
        *self
    }
}

impl<'a> Borrow<dyn EndpointLookupKey + 'a> for EndpointKey {
    fn borrow(&self) -> &(dyn EndpointLookupKey + 'a) {
        self
    }
}

impl PartialEq for dyn EndpointLookupKey + '_ {
    fn eq(&self, other: &Self) -> bool {
        self.as_lookup_key() == other.as_lookup_key()
    }
}

impl Eq for dyn EndpointLookupKey + '_ {}

impl Hash for dyn EndpointLookupKey + '_ {
    fn hash<H: Hasher>(&self, state: &mut H) {
        self.as_lookup_key().hash(state);
    }
}

// The first record wins if a legacy snapshot contains equivalent endpoints.
// Keep the original records so conditional removal can expose the next one.
#[derive(Debug, Default)]
pub(crate) struct KnownHosts {
    records: Vec<SyncedKnownHost>,
    first: HashMap<EndpointKey, usize>,
    revision: u64,
}

impl KnownHosts {
    fn normalized<'a>(protocol: &str, hostname: &'a str) -> Cow<'a, str> {
        let trimmed = hostname.trim();
        // Synthetic endpoint prefixes are opaque, case-sensitive IDs. Their
        // DNS component was already normalized by the route builder.
        if protocol == "pagacode" && trimmed.contains(['@', '/']) {
            return Cow::Borrowed(trimmed);
        }
        if trimmed.bytes().any(|b| b.is_ascii_uppercase()) {
            Cow::Owned(trimmed.to_ascii_lowercase())
        } else {
            Cow::Borrowed(trimmed)
        }
    }

    fn endpoint(protocol: Cow<'static, str>, hostname: &str, port: u16) -> EndpointKey {
        let normalized = Self::normalized(&protocol, hostname).into_owned();
        EndpointKey {
            protocol,
            port,
            hostname: normalized,
        }
    }

    fn lookup(&self, protocol: &str, hostname: &str, port: u16) -> Option<usize> {
        let normalized = Self::normalized(protocol, hostname);
        let key = EndpointKeyRef {
            protocol,
            port,
            hostname: &normalized,
        };
        self.first.get(&key as &dyn EndpointLookupKey).copied()
    }

    fn reindex(&mut self) {
        self.revision = self.revision.wrapping_add(1);
        self.first.clear();
        self.first.reserve(self.records.len());
        for (index, record) in self.records.iter().enumerate() {
            self.first
                .entry(Self::endpoint(
                    record.protocol.clone(),
                    &record.hostname,
                    record.port,
                ))
                .or_insert(index);
        }
    }

    pub(crate) fn len(&self) -> usize {
        self.records.len()
    }
}

#[derive(Debug)]
pub(super) struct UiReply {
    pub(super) tx: oneshot::Sender<Result<Value, IpcError>>,
    pub(super) desktop_open: Option<std::sync::Weak<super::mcp::McpSessionHandle>>,
    pub(super) notified: bool,
}
pub(super) type UiCallbacks = Mutex<HashMap<u64, UiReply>>;

#[derive(Debug)]
pub(crate) struct ActiveUiConnection {
    pub(super) tx: mpsc::Sender<IpcMessage>,
    pub(super) callbacks: Arc<UiCallbacks>,
    pub(super) tray: Option<Arc<tokio::sync::Mutex<Option<TrayMenuState>>>>,
    pub(super) visible: bool,
}

#[derive(Debug, Default)]
pub(crate) struct DaemonState {
    pub settings: SyncedSettings,
    pub(crate) ui: Option<ActiveUiConnection>,
    pub(super) pending_ui_commands: VecDeque<Value>,
    pub hosts: HashMap<String, SyncedHost>,
    pub gateways: HashMap<String, SyncedHost>,
    pub identities: HashMap<String, SyncedIdentity>,
    pub known_hosts: KnownHosts,
    pub ui_sessions: Vec<SyncedUiSession>,
    pub services: RunningServiceSummary,
    pub secrets: SecretVault,
}

impl DaemonState {
    pub(super) fn ui_visible(&self) -> bool {
        self.ui.as_ref().is_some_and(|ui| ui.visible)
    }

    // Full snapshots always replace the trust index together with hosts and
    // identities. A password rotation alone does not change the public catalog.
    pub(crate) fn catalog_revision(&self) -> (u64, u64) {
        (self.known_hosts.revision, self.secrets.membership_revision)
    }

    pub(crate) fn apply_tray_preferences(&mut self, prefs: TrayPreferences) -> bool {
        let old = &mut self.settings;
        if old.language_code == prefs.language_code
            && old.minimize_to_tray_on_close == prefs.minimize_to_tray_on_close
            && old.saving_minimize_to_tray_on_close == prefs.saving_minimize_to_tray_on_close
        {
            return false;
        }
        old.language_code = prefs.language_code;
        old.minimize_to_tray_on_close = prefs.minimize_to_tray_on_close;
        old.saving_minimize_to_tray_on_close = prefs.saving_minimize_to_tray_on_close;
        true
    }

    pub(crate) fn apply_snapshot(&mut self, snapshot: DaemonSnapshot) {
        self.settings = snapshot.settings;
        self.hosts.clear();
        self.hosts
            .extend(snapshot.hosts.into_iter().map(|h| (h.id.clone(), h)));
        self.gateways.clear();
        self.gateways
            .extend(snapshot.gateways.into_iter().map(|g| (g.id.clone(), g)));
        self.identities.clear();
        self.identities
            .extend(snapshot.identities.into_iter().map(|i| (i.id.clone(), i)));
        self.known_hosts.records = snapshot.known_hosts;
        self.known_hosts.reindex();
        self.ui_sessions = snapshot.ui_sessions;
    }

    pub(crate) fn find_known_host(
        &self,
        protocol: &str,
        hostname: &str,
        port: u16,
    ) -> Option<&SyncedKnownHost> {
        let index = self.known_hosts.lookup(protocol, hostname, port)?;
        self.known_hosts.records.get(index)
    }

    pub(crate) fn record_known_host(&mut self, record: SyncedKnownHost) {
        let key = KnownHosts::endpoint(record.protocol.clone(), &record.hostname, record.port);
        self.known_hosts.first.entry(key).or_insert_with(|| {
            self.known_hosts.revision = self.known_hosts.revision.wrapping_add(1);
            self.known_hosts.records.push(record);
            self.known_hosts.records.len() - 1
        });
    }

    pub(crate) fn remove_known_host_if_matches(
        &mut self,
        protocol: &str,
        hostname: &str,
        port: u16,
        key_type: &str,
        fingerprint: &str,
    ) -> bool {
        let before = self.known_hosts.len();
        let normalized = KnownHosts::normalized(protocol, hostname);
        self.known_hosts.records.retain(|entry| {
            !(entry.protocol == protocol
                && entry.port == port
                && KnownHosts::normalized(protocol, &entry.hostname) == normalized
                && entry.key_type == key_type
                && entry.fingerprint == fingerprint)
        });
        if self.known_hosts.len() == before {
            return false;
        }
        self.known_hosts.reindex();
        true
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn missing_settings_use_wire_defaults_but_invalid_values_still_fail() {
        use crate::daemon::{
            forward::SyncedGlobalPortForwardConfig as Forward,
            proxy::SyncedGlobalDynamicProxyConfig as Proxy,
        };
        use serde_json::{from_value, json};
        let snapshot = from_value::<DaemonSnapshot>(json!({"settings": {}})).unwrap();
        assert_eq!(snapshot.settings.language_code, "zh_CN");
        assert!(snapshot.hosts.is_empty() && !snapshot.settings.experimental_remote_code);
        let proxy =
            from_value::<Proxy>(json!({"httpEnabled": false, "gateways": [{"gatewayId":"gw"}]}))
                .unwrap();
        assert_eq!(
            (proxy.schema_version, proxy.http_port, proxy.socks5_port),
            (3, 18080, 1080)
        );
        assert!(!proxy.http_enabled && proxy.chain_system_proxy && proxy.gateways[0].enabled);
        assert!(from_value::<Proxy>(json!({"httpEnabled": null})).is_err());
        assert!(from_value::<Proxy>(json!({"gateways":[{}]})).is_err());
        let forward = from_value::<Forward>(json!({"services":[{"hostId":"h", "ports":[{
            "direction":"remote", "localPort":1, "listenPort":2, "remotePort":3, "targetPort":4
        }]}]}))
        .unwrap();
        assert_eq!(
            (
                forward.schema_version,
                forward.services[0].ports[0].listen_port
            ),
            (2, 3)
        );
        assert!(from_value::<Forward>(json!({"services":[{}]})).is_err());
        assert!(from_value::<DaemonSnapshot>(json!({"hosts": null})).is_err());
    }

    #[test]
    fn trust_index_keeps_first_match_and_never_crosses_protocol_or_port() {
        let record = |protocol: &'static str, port, key: &str| SyncedKnownHost {
            protocol: protocol.into(),
            hostname: " EDGE.test ".into(),
            port,
            key_type: "ssh-ed25519".into(),
            fingerprint: key.into(),
        };
        let mut state = DaemonState::default();
        state.apply_snapshot(DaemonSnapshot {
            known_hosts: vec![
                record("ssh", 22, "one"),
                record("ssh", 22, "two"),
                record("ssh", 2200, "alternate"),
                record("rdp", 22, "desktop"),
            ],
            ..Default::default()
        });
        state.record_known_host(record("ssh", 22, "replacement"));
        assert_eq!(state.known_hosts.len(), 4);
        assert_eq!(
            state
                .find_known_host("ssh", "edge.test", 22)
                .unwrap()
                .fingerprint,
            "one"
        );
        assert!(!state.remove_known_host_if_matches("ssh", "edge.test", 22, "ssh-rsa", "one"));
        assert!(!state.remove_known_host_if_matches(
            "ssh",
            "edge.test",
            22,
            "ssh-ed25519",
            "other"
        ));
        assert!(state.remove_known_host_if_matches("ssh", " Edge.Test ", 22, "ssh-ed25519", "one"));
        assert_eq!(
            state
                .find_known_host("ssh", "edge.test ", 22)
                .unwrap()
                .fingerprint,
            "two"
        );
        assert_eq!(
            state
                .find_known_host("ssh", "edge.test", 2200)
                .unwrap()
                .fingerprint,
            "alternate"
        );
        assert_eq!(
            state
                .find_known_host("rdp", "edge.test", 22)
                .unwrap()
                .fingerprint,
            "desktop"
        );
        assert!(state.find_known_host("ssh", "edge.test", 23).is_none());
        state.apply_snapshot(DaemonSnapshot::default());
        assert!(state.find_known_host("ssh", "edge.test", 22).is_none());
        state.record_known_host(record("ssh", 22, "new"));
        assert_eq!(
            state
                .find_known_host("ssh", "edge.test", 22)
                .unwrap()
                .fingerprint,
            "new"
        );
    }

    #[test]
    fn known_hosts_lookup_and_snapshot_reuse_preserve_defaults() {
        let host: SyncedHost = serde_json::from_str(
            r#"{"id":"h1","name":"One","hostname":"example.test","port":22,"username":"ops"}"#,
        )
        .unwrap();
        assert!(matches!(host.service_type, Cow::Borrowed("ssh")));
        assert!(matches!(host.gateway_type, Cow::Borrowed("ssh")));
        assert!(host.proxy_config_json.is_empty());

        let mut state = DaemonState::default();
        let initial_hosts: Vec<SyncedHost> = (0..16)
            .map(|i| SyncedHost {
                id: format!("h{i}"),
                name: format!("Host {i}"),
                hostname: format!("h{i}.example.test"),
                port: 22,
                username: "ops".into(),
                ..Default::default()
            })
            .collect();
        state.apply_snapshot(DaemonSnapshot {
            hosts: initial_hosts,
            known_hosts: vec![SyncedKnownHost {
                protocol: Cow::Borrowed("ssh"),
                hostname: "EDGE.Example.Test".into(),
                port: 22,
                key_type: "ssh-ed25519".into(),
                fingerprint: "fp-1".into(),
            }],
            ..Default::default()
        });
        let capacity = state.hosts.capacity();
        assert_eq!(
            state
                .find_known_host("ssh", "edge.example.test", 22)
                .unwrap()
                .fingerprint,
            "fp-1"
        );
        assert_eq!(
            state
                .find_known_host("ssh", "  EDGE.EXAMPLE.TEST  ", 22)
                .unwrap()
                .fingerprint,
            "fp-1"
        );
        state.apply_snapshot(DaemonSnapshot {
            hosts: vec![host],
            ..Default::default()
        });
        assert!(state.hosts.capacity() >= capacity);
        assert_eq!(state.hosts.len(), 1);
        assert!(state.hosts.contains_key("h1"));
        assert!(state
            .find_known_host("ssh", "edge.example.test", 22)
            .is_none());
    }
}
