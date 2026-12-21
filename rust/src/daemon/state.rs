//! Synchronized non-UI domain snapshot and runtime summary owned by the daemon.
use std::{collections::HashMap, fmt};

use serde::{Deserialize, Serialize};
use serde_json::Value;
use zeroize::Zeroizing;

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
    #[serde(default = "default_ssh")]
    pub gateway_type: String,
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
    #[serde(default = "default_ssh")]
    pub service_type: String,
    #[serde(default)]
    pub mosh_enabled: bool,
    #[serde(default)]
    pub x11_enabled: bool,
    #[serde(default = "default_proxy_config")]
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
    #[serde(default = "default_ssh")]
    pub service_type: String,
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
    #[serde(default = "default_ssh")]
    pub protocol: String,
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
}

#[derive(Clone, Debug, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub(crate) struct SyncedCodeProject {
    pub id: String,
    pub name: String,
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
        let id_ok = self.id.len() == 22
            && self
                .id
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-');
        let access_ok = matches!(self.access.as_str(), "status" | "view" | "code");
        if !id_ok
            || !Self::valid_text(&self.name, 80)
            || !Self::valid_text(&self.host_id, 256)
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
            let trimmed = after.trim_start_matches(|c: char| c.is_ascii_whitespace());
            if trimmed.starts_with(':') || trimmed.starts_with('=') {
                return true;
            }
            search_from += pos + kw.len();
        }
    }
    false
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct SyncedSettings {
    #[serde(default = "default_language")]
    pub language_code: String,
    #[serde(default)]
    pub minimize_to_tray_on_close: bool,
    #[serde(default)]
    pub saving_minimize_to_tray_on_close: bool,
    #[serde(default)]
    pub experimental_remote_code: bool,
    #[serde(default)]
    pub ssh_agent_endpoint: Option<String>,
    #[serde(default)]
    pub port_forward_config: Option<Value>,
    #[serde(default)]
    pub dynamic_proxy_config: Option<Value>,
    #[serde(default)]
    pub x11_service_ids: Vec<String>,
    #[serde(default)]
    pub mcp_config: Option<Value>,
    #[serde(default)]
    pub code_projects: Option<Value>,
}

impl Default for SyncedSettings {
    fn default() -> Self {
        Self {
            language_code: default_language(),
            minimize_to_tray_on_close: false,
            saving_minimize_to_tray_on_close: false,
            experimental_remote_code: false,
            ssh_agent_endpoint: None,
            port_forward_config: None,
            dynamic_proxy_config: None,
            x11_service_ids: Vec::new(),
            mcp_config: None,
            code_projects: None,
        }
    }
}

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct DaemonSnapshot {
    #[serde(default)]
    pub settings: SyncedSettings,
    #[serde(default)]
    pub hosts: Vec<SyncedHost>,
    #[serde(default)]
    pub gateways: Vec<SyncedHost>,
    #[serde(default)]
    pub identities: Vec<SyncedIdentity>,
    #[serde(default)]
    pub known_hosts: Vec<SyncedKnownHost>,
    #[serde(default)]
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
#[derive(Clone, Debug, Default, Serialize, Deserialize)]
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
    pub proxy_phase: String,
    pub proxy_needs_restore: bool,
    pub proxy_system_supported: bool,
    pub proxy_system_phase: String,
    pub proxy_system_enabled: bool,
    pub proxy_system_busy: bool,
    pub proxy_tun_supported: bool,
    pub proxy_tun_installed: bool,
    pub proxy_tun_phase: String,
    pub proxy_tun_enabled: bool,
    pub proxy_tun_busy: bool,
    pub proxy_busy: bool,
    pub proxy_mode: String,
    pub proxy_http_port: Option<u16>,
    pub proxy_socks_port: Option<u16>,
    pub proxy_gateways_connected: usize,
    pub proxy_gateways_failed: usize,
    pub proxy_gateways: Vec<ProxyGatewayTrayEntry>,
    pub proxy_gateways_overflow: usize,

    pub mcp_configured: bool,
    pub mcp_running: bool,
    pub mcp_busy: bool,
    pub mcp_port: u16,
    pub mcp_clients: usize,
    pub mcp_has_error: bool,
    pub project_mcp_count: usize,
}

#[derive(Default)]
pub(crate) struct SecretVault(HashMap<String, Zeroizing<String>>);

impl SecretVault {
    pub(crate) fn apply_updates(&mut self, updates: HashMap<String, Option<String>>) {
        for (key, value) in updates {
            match value {
                Some(secret) => {
                    self.0.insert(key, Zeroizing::new(secret));
                }
                None => {
                    self.0.remove(&key);
                }
            }
        }
    }

    #[allow(dead_code)]
    pub(crate) fn get(&self, key: &str) -> Option<&str> {
        self.0.get(key).map(|v| v.as_str())
    }

    #[allow(dead_code)]
    pub(crate) fn contains(&self, key: &str) -> bool {
        self.0.contains_key(key)
    }

    pub(crate) fn clear(&mut self) {
        self.0.clear();
    }

    pub(crate) fn len(&self) -> usize {
        self.0.len()
    }
}

impl fmt::Debug for SecretVault {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "SecretVault({} entries)", self.0.len())
    }
}

#[derive(Debug, Default)]
pub(crate) struct DaemonState {
    pub settings: SyncedSettings,
    pub ui_attached: bool,
    pub ui_visible: bool,
    pub hosts: HashMap<String, SyncedHost>,
    pub gateways: HashMap<String, SyncedHost>,
    pub identities: HashMap<String, SyncedIdentity>,
    pub known_hosts: Vec<SyncedKnownHost>,
    pub ui_sessions: Vec<SyncedUiSession>,
    pub services: RunningServiceSummary,
    pub secrets: SecretVault,
}

impl DaemonState {
    pub(crate) fn apply_snapshot(&mut self, snapshot: DaemonSnapshot) {
        self.settings = snapshot.settings;
        self.hosts = snapshot
            .hosts
            .into_iter()
            .map(|h| (h.id.clone(), h))
            .collect();
        self.gateways = snapshot
            .gateways
            .into_iter()
            .map(|g| (g.id.clone(), g))
            .collect();
        self.identities = snapshot
            .identities
            .into_iter()
            .map(|i| (i.id.clone(), i))
            .collect();
        self.known_hosts = snapshot.known_hosts;
        self.ui_sessions = snapshot.ui_sessions;
    }

    #[allow(dead_code)]
    pub(crate) fn find_known_host(
        &self,
        protocol: &str,
        hostname: &str,
        port: u16,
    ) -> Option<&SyncedKnownHost> {
        let host_lower = hostname.trim().to_ascii_lowercase();
        self.known_hosts.iter().find(|entry| {
            entry.protocol == protocol
                && entry.port == port
                && entry.hostname.trim().to_ascii_lowercase() == host_lower
        })
    }

    #[allow(dead_code)]
    pub(crate) fn record_known_host(&mut self, record: SyncedKnownHost) {
        let target = record.hostname.trim().to_ascii_lowercase();
        if !self.known_hosts.iter().any(|existing| {
            existing.protocol == record.protocol
                && existing.port == record.port
                && existing.hostname.trim().to_ascii_lowercase() == target
        }) {
            self.known_hosts.push(record);
        }
    }

    pub(crate) fn remove_known_host_if_matches(
        &mut self,
        protocol: &str,
        hostname: &str,
        port: u16,
        key_type: &str,
        fingerprint: &str,
    ) -> bool {
        let target = hostname.trim().to_ascii_lowercase();
        let before = self.known_hosts.len();
        self.known_hosts.retain(|entry| {
            !(entry.protocol == protocol
                && entry.port == port
                && entry.hostname.trim().to_ascii_lowercase() == target
                && entry.key_type == key_type
                && entry.fingerprint == fingerprint)
        });
        self.known_hosts.len() != before
    }
}

fn default_ssh() -> String {
    "ssh".into()
}

fn default_proxy_config() -> String {
    "{}".into()
}

fn default_language() -> String {
    "zh_CN".into()
}
