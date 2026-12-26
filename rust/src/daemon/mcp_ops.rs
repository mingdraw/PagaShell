//! Daemon-owned Operations MCP service manager, delegate, headless SSH pool, and audit log.
use std::{
    collections::{HashMap, VecDeque},
    sync::{
        atomic::{AtomicU64, Ordering},
        Arc, Weak,
    },
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};

use futures_util::future::BoxFuture;
use serde::{Deserialize, Serialize};
use serde_json::value::{to_raw_value, RawValue};
use serde_json::{json, Map, Value};
use tokio::sync::{Mutex, OnceCell, RwLock};
use tokio_util::sync::CancellationToken;

use crate::api::{
    agent_ops::{
        run_exec_capture, ssh_read_remote_text, ssh_read_server_profile, ssh_restore_remote_backup,
        ssh_write_remote_text, RemoteWriteRequest,
    },
    docker::{ssh_read_docker_details, ssh_read_docker_resources, DockerResourceKind},
    network_ports::ssh_read_network_ports,
    ssh::{
        sftp_list_dir, ssh_disconnect, ssh_read_processes, ssh_read_server_status,
        ssh_session_is_alive,
    },
};

use crate::call_log::{scrub_text, CallLog, LIMIT};

use super::{
    ipc_server::DaemonHub,
    mcp::{
        McpConnection, McpDelegate, McpPromptDefinition, McpPromptMessage, McpPromptResult,
        McpResourceContent, McpResourceDefinition, McpScope, McpSessionHandle, McpToolDefinition,
        McpToolResult,
    },
    mcp_ops_remote_code::{
        execute_remote_code_tool, is_remote_code_tool, remote_code_tool_writes, RemoteCodeCache,
    },
    mcp_ops_schema::{ops_instructions, ops_list_prompts, ops_list_resources, ops_list_tools},
    ops_collectors::{
        docker_resource_summary, parse_docker_details, parse_docker_resources,
        parse_server_profile, parse_server_status_snapshot, port_summary, process_summary,
    },
    ops_parsers::{
        apply_text_file_edits, classify_shell_command, clean_ssh_output_text,
        contains_sensitive_output, find_skill, generate_remote_backup_suffix,
        has_ssh_control_characters, is_agent_validation_command, is_protected_config,
        is_valid_agent_command, is_valid_agent_path, scrub_agent_output, truncate_tool_output,
        unified_diff_between, utf16_len, AgentCommandRisk,
    },
    ssh_connect::{build_connect_chain_from_state, connect_chain, ConnectError, HostKeyPolicy},
    state::{DaemonState, SyncedHost, SyncedUiSession},
};

pub(crate) struct McpInvocation {
    pub scope: &'static str,
    pub tool: String,
    pub target: Option<String>,
    pub arguments: Value,
    pub started: Instant,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct McpAuditEntry {
    pub timestamp_ms: u64,
    pub tool_name: String,
    pub target: Option<String>,
    pub status: String, // "success" | "denied" | "error"
    pub duration_ms: u64,
    pub summary: String,
}

#[derive(Clone)]
struct DaemonSshSession {
    session_id: String,
    ssh_session_id: u32,
    host_id: String,
    name: String,
    hostname: String,
    port: u16,
    username: String,
    via_gateway: bool,
}

struct OpsRuntime {
    access_mode: String, // "fullAccess" | "readOnly"
    remote_code_enabled: bool,
}

impl Default for OpsRuntime {
    fn default() -> Self {
        Self {
            // Do not expose writes until the settings snapshot has arrived.
            access_mode: "readOnly".into(),
            remote_code_enabled: false,
        }
    }
}

// One unfiltered public response per daemon, never search terms or vault data.
// Session membership is compared exactly, including order and headless liveness.
struct CachedHostCatalog {
    revision: (u64, u64),
    sessions: Vec<(String, String)>,
    count: usize,
    text: String,
    encoded: Option<(CatalogEnvelopeShell, Arc<RawValue>)>,
}

struct CatalogEnvelopeShell {
    container_key: &'static str,
    shell: Value,
}

impl CatalogEnvelopeShell {
    fn from_result(result: &Value) -> Option<Self> {
        let obj = result.as_object()?;
        let container_key = if obj.contains_key("content") {
            "content"
        } else if obj.contains_key("contents") {
            "contents"
        } else {
            return None;
        };
        let mut shell_map = Map::with_capacity(obj.len());
        for (k, v) in obj {
            if k == container_key {
                let arr = v.as_array()?;
                let first = arr.first()?.as_object()?;
                let mut first_shell = Map::with_capacity(first.len());
                for (ik, iv) in first {
                    first_shell.insert(
                        ik.clone(),
                        if ik == "text" {
                            Value::Null
                        } else {
                            iv.clone()
                        },
                    );
                }
                let mut arr_shell = Vec::with_capacity(arr.len());
                arr_shell.push(Value::Object(first_shell));
                arr_shell.extend(arr[1..].iter().cloned());
                shell_map.insert(k.clone(), Value::Array(arr_shell));
            } else {
                shell_map.insert(k.clone(), v.clone());
            }
        }
        Some(Self {
            container_key,
            shell: Value::Object(shell_map),
        })
    }

    fn matches(&self, result: &Value) -> bool {
        let (Some(obj), Some(shell_obj)) = (result.as_object(), self.shell.as_object()) else {
            return false;
        };
        if obj.len() != shell_obj.len() {
            return false;
        }
        for (k, v) in obj {
            let Some(sv) = shell_obj.get(k) else {
                return false;
            };
            if k == self.container_key {
                let (Some(arr), Some(shell_arr)) = (v.as_array(), sv.as_array()) else {
                    return false;
                };
                if arr.len() != shell_arr.len() || arr.is_empty() {
                    return false;
                }
                let (Some(first), Some(first_shell)) =
                    (arr[0].as_object(), shell_arr[0].as_object())
                else {
                    return false;
                };
                if first.len() != first_shell.len() {
                    return false;
                }
                for (ik, iv) in first {
                    let Some(siv) = first_shell.get(ik) else {
                        return false;
                    };
                    if ik == "text" {
                        if !siv.is_null() {
                            return false;
                        }
                    } else if iv != siv {
                        return false;
                    }
                }
                if arr[1..] != shell_arr[1..] {
                    return false;
                }
            } else if v != sv {
                return false;
            }
        }
        true
    }
}

impl CachedHostCatalog {
    fn same_sessions<'a>(&self, mut live: impl Iterator<Item = (&'a str, &'a str)>) -> bool {
        self.sessions
            .iter()
            .all(|(host, id)| live.next().is_some_and(|(h, s)| h == host && s == id))
            && live.next().is_none()
    }
}

pub(crate) struct OpsMcpManager {
    hub: Weak<DaemonHub>,
    scope: McpScope,
    op_lock: Mutex<()>,
    runtime: RwLock<OpsRuntime>,
    code_generation: AtomicU64,
    code_cache: Arc<RemoteCodeCache>,
    audit_logs: OnceCell<Mutex<VecDeque<McpAuditEntry>>>,
    daemon_sessions: Mutex<HashMap<String, DaemonSshSession>>,
    host_catalog: std::sync::Mutex<Option<CachedHostCatalog>>,
    next_session_seq: AtomicU64,
    in_flight_cancels: std::sync::Mutex<HashMap<u64, CancellationToken>>,
    next_exec_seq: AtomicU64,
}

struct CancelWatchGuard(Option<tokio::task::JoinHandle<()>>);

impl Drop for CancelWatchGuard {
    fn drop(&mut self) {
        if let Some(handle) = self.0.take() {
            handle.abort();
        }
    }
}

fn link_client_cancel(
    base: &CancellationToken,
    client_session: Option<&McpSessionHandle>,
) -> (CancellationToken, Option<CancelWatchGuard>) {
    let Some(cs) = client_session else {
        return (base.clone(), None);
    };
    let c = base.child_token();
    let cs_tok = cs.cancellation_token();
    let c_watch = c.clone();
    let guard = CancelWatchGuard(Some(tokio::spawn(async move {
        tokio::select! {
            _ = cs_tok.cancelled() => c_watch.cancel(),
            _ = c_watch.cancelled() => {}
        }
    })));
    (c, Some(guard))
}

impl OpsMcpManager {
    pub(crate) fn new(hub: Weak<DaemonHub>) -> Arc<Self> {
        Arc::new(Self {
            hub,
            scope: McpScope::default(),
            op_lock: Mutex::new(()),
            runtime: RwLock::new(OpsRuntime::default()),
            code_generation: AtomicU64::new(0),
            code_cache: RemoteCodeCache::new(),
            audit_logs: OnceCell::new(),
            daemon_sessions: Mutex::new(HashMap::new()),
            host_catalog: std::sync::Mutex::new(None),
            next_session_seq: AtomicU64::new(1),
            in_flight_cancels: std::sync::Mutex::new(HashMap::new()),
            next_exec_seq: AtomicU64::new(1),
        })
    }

    fn hub(&self) -> Option<Arc<DaemonHub>> {
        self.hub.upgrade()
    }

    pub(crate) fn connect_mcp(self: &Arc<Self>) -> Option<McpConnection> {
        self.scope.connect(Arc::new(OpsMcpDelegate {
            manager: self.clone(),
        }))
    }

    pub(crate) async fn apply_snapshot_settings(&self, rc_enabled: bool, mode: String) {
        let _op = self.op_lock.lock().await;
        let normalized = normalize_access_mode(&mode);
        let (mode_changed, rc_changed) = {
            let mut rt = self.runtime.write().await;
            let mode_changed = if rt.access_mode == normalized {
                false
            } else {
                rt.access_mode = normalized;
                true
            };
            let rc_changed = if rt.remote_code_enabled == rc_enabled {
                false
            } else {
                rt.remote_code_enabled = rc_enabled;
                true
            };
            (mode_changed, rc_changed)
        };
        if mode_changed || rc_changed {
            self.invalidate_pending_code_requests();
            if rc_changed {
                self.code_cache.clear().await;
            }
            self.scope.notify_changed();
        }
    }

    pub(crate) async fn set_access_mode(&self, mode: String) -> Value {
        let _op = self.op_lock.lock().await;
        let normalized = normalize_access_mode(&mode);
        let changed = {
            let mut rt = self.runtime.write().await;
            if rt.access_mode == normalized {
                false
            } else {
                rt.access_mode = normalized;
                true
            }
        };
        if changed {
            self.invalidate_pending_code_requests();
            self.scope.notify_changed();
        }
        self.status_snapshot().await
    }

    pub(crate) async fn set_remote_code_enabled(&self, enabled: bool) -> Value {
        let _op = self.op_lock.lock().await;
        let changed = {
            let mut rt = self.runtime.write().await;
            if rt.remote_code_enabled == enabled {
                false
            } else {
                rt.remote_code_enabled = enabled;
                true
            }
        };
        if changed {
            self.invalidate_pending_code_requests();
            self.code_cache.clear().await;
            self.scope.notify_changed();
        }
        self.status_snapshot().await
    }

    async fn audit_logs(&self) -> &Mutex<VecDeque<McpAuditEntry>> {
        self.audit_logs
            .get_or_init(|| async {
                let entries =
                    tokio::task::spawn_blocking(|| CallLog::Mcp.recent::<McpAuditEntry>())
                        .await
                        .unwrap_or_default();
                Mutex::new(entries.into())
            })
            .await
    }

    pub(crate) async fn clear_audit(&self) -> Value {
        {
            let mut logs = self.audit_logs().await.lock().await;
            if matches!(
                tokio::task::spawn_blocking(|| CallLog::Mcp.clear_ordered()).await,
                Ok(Ok(()))
            ) {
                logs.clear();
            }
        }
        let snap = self.status_snapshot().await;
        if let Some(hub) = self.hub() {
            hub.send_event_to_ui("mcp.state", snap.clone()).await;
        }
        snap
    }

    pub(crate) async fn status_snapshot(&self) -> Value {
        let _ = tokio::task::spawn_blocking(|| CallLog::Mcp.flush()).await;
        let rt = self.runtime.read().await;
        let audits: Vec<McpAuditEntry> = self
            .audit_logs()
            .await
            .lock()
            .await
            .iter()
            .cloned()
            .collect();
        json!({
            "transport": "stdio",
            "accessMode": rt.access_mode,
            "remoteCodeEnabled": rt.remote_code_enabled,
            "auditLogs": audits,
        })
    }

    pub(crate) async fn shutdown(&self) {
        let _op = self.op_lock.lock().await;
        self.scope.close();
        self.invalidate_pending_code_requests();
        self.release_idle_sessions().await;
        self.host_catalog
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .take();
        self.code_cache.clear().await;
        let _ = tokio::task::spawn_blocking(|| CallLog::Mcp.flush()).await;
    }

    fn invalidate_pending_code_requests(&self) {
        self.code_generation.fetch_add(1, Ordering::AcqRel);
        let mut guard = self
            .in_flight_cancels
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        for (_, tok) in guard.drain() {
            tok.cancel();
        }
    }

    async fn register_cancel(&self) -> (u64, CancellationToken) {
        let id = self.next_exec_seq.fetch_add(1, Ordering::Relaxed);
        let token = CancellationToken::new();
        self.in_flight_cancels
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .insert(id, token.clone());
        (id, token)
    }

    async fn unregister_cancel(&self, id: u64) {
        self.in_flight_cancels
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .remove(&id);
    }

    pub(crate) async fn record_audit(
        &self,
        call: McpInvocation,
        result: &McpToolResult,
        override_status: Option<&'static str>,
        note: Option<String>,
    ) {
        let duration_ms = call.started.elapsed().as_millis() as u64;
        let status = override_status.unwrap_or(if result.is_error { "error" } else { "success" });
        let summary = note
            .as_deref()
            .unwrap_or(if result.is_error { &result.text } else { "ok" });
        let now_ms = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap_or_default()
            .as_millis() as u64;
        let entry = McpAuditEntry {
            timestamp_ms: now_ms,
            tool_name: truncate_tool_output(&scrub_text(&call.tool), 256),
            target: call
                .target
                .map(|t| truncate_tool_output(&scrub_text(&t), 512)),
            status: status.to_owned(),
            duration_ms,
            summary: truncate_tool_output(&scrub_text(summary), 160),
        };
        {
            // Serialize initial load, appends and clear without blocking on disk sync.
            // The full transcript never travels over the UI event channel.
            let mut logs = self.audit_logs().await.lock().await;
            let audit = serde_json::to_value(&entry).unwrap_or_default();
            let details = json!({
                "scope": call.scope,
                "request": { "name": call.tool, "arguments": call.arguments },
                "response": {
                    "isError": result.is_error,
                    "text": result.text,
                    "structuredContent": result.structured_content,
                }
            });
            CallLog::Mcp.enqueue_append(audit, details);
            logs.push_front(entry.clone());
            logs.truncate(LIMIT);
        }
        if let Some(hub) = self.hub() {
            hub.send_event_to_ui("mcp.audit", serde_json::to_value(entry).unwrap_or_default())
                .await;
        }
    }

    // Operations clients can share headless SSH channels. The last client
    // releases them without touching SSH sessions opened by the UI.
    pub(crate) async fn release_idle_sessions(&self) {
        let drained: Vec<DaemonSshSession> = {
            let mut guard = self.daemon_sessions.lock().await;
            if self.scope.has_clients() {
                return;
            }
            guard.drain().map(|(_, s)| s).collect()
        };
        for sess in drained {
            let _ = ssh_disconnect(sess.ssh_session_id).await;
        }
    }

    async fn live_daemon_sessions(&self) -> Vec<DaemonSshSession> {
        let snapshot: Vec<DaemonSshSession> = {
            self.daemon_sessions
                .lock()
                .await
                .values()
                .cloned()
                .collect()
        };
        let mut live = Vec::with_capacity(snapshot.len());
        let mut dead_ids = Vec::new();
        for s in snapshot {
            if ssh_session_is_alive(s.ssh_session_id).await {
                live.push(s);
            } else {
                dead_ids.push(s.session_id);
            }
        }
        if !dead_ids.is_empty() {
            let mut guard = self.daemon_sessions.lock().await;
            for id in dead_ids {
                guard.remove(&id);
            }
        }
        live
    }

    async fn session_summaries(&self) -> Vec<Value> {
        let rc_enabled = self.runtime.read().await.remote_code_enabled;
        let ui_sessions = if let Some(hub) = self.hub() {
            hub.state.read().await.ui_sessions.clone()
        } else {
            Vec::new()
        };
        let daemon_sessions = self.live_daemon_sessions().await;

        let mut out = Vec::new();
        for s in ui_sessions {
            let ready_ops = is_ready_ui_ssh(&s);
            let mut obj = Map::new();
            obj.insert("session_id".into(), json!(s.id));
            obj.insert("host_id".into(), json!(s.host_id));
            obj.insert("name".into(), json!(s.title));
            obj.insert("hostname".into(), json!(s.hostname));
            obj.insert("port".into(), json!(s.port));
            obj.insert("username".into(), json!(s.username));
            obj.insert(
                "protocol".into(),
                json!(if s.protocol.is_empty() {
                    if s.is_vnc {
                        "vnc"
                    } else {
                        "ssh"
                    }
                } else {
                    s.protocol.as_str()
                }),
            );
            obj.insert("tab".into(), json!(s.kind));
            obj.insert("phase".into(), json!(s.phase));
            obj.insert("viaGateway".into(), json!(s.via_gateway));
            obj.insert("active".into(), json!(s.active));
            obj.insert("supportsOps".into(), json!(ready_ops));
            if rc_enabled {
                obj.insert(
                    "supportsRemoteCode".into(),
                    json!(ready_ops && s.supports_remote_code),
                );
            }
            obj.insert("supportsExec".into(), json!(ready_ops && s.supports_exec));
            obj.insert(
                "supportsFileOps".into(),
                json!(ready_ops && s.supports_file_ops),
            );
            out.push(Value::Object(obj));
        }

        for d in daemon_sessions {
            let mut obj = Map::new();
            obj.insert("session_id".into(), json!(d.session_id));
            obj.insert("host_id".into(), json!(d.host_id));
            obj.insert("name".into(), json!(d.name));
            obj.insert("hostname".into(), json!(d.hostname));
            obj.insert("port".into(), json!(d.port));
            obj.insert("username".into(), json!(d.username));
            obj.insert("protocol".into(), json!("ssh"));
            obj.insert("tab".into(), json!("terminal"));
            obj.insert("phase".into(), json!("ready"));
            obj.insert("viaGateway".into(), json!(d.via_gateway));
            obj.insert("active".into(), json!(false));
            obj.insert("supportsOps".into(), json!(true));
            if rc_enabled {
                obj.insert("supportsRemoteCode".into(), json!(true));
            }
            obj.insert("supportsExec".into(), json!(true));
            obj.insert("supportsFileOps".into(), json!(true));
            out.push(Value::Object(obj));
        }

        out
    }

    async fn host_summaries(&self, query: Option<&str>, include_all: bool) -> (usize, String) {
        // Serialize only the public fields. Do not materialize an intermediate
        // Value per host or expose notes, credentials or the host key itself.
        #[derive(Serialize)]
        #[serde(rename_all = "camelCase")]
        struct HostSummary<'a> {
            connected_session_ids: &'a [&'a str],
            has_saved_credentials: bool,
            host_key_trusted: bool,
            #[serde(rename = "host_id")]
            host_id: &'a str,
            hostname: &'a str,
            #[serde(skip_serializing_if = "Option::is_none")]
            mosh_enabled: Option<bool>,
            name: &'a str,
            port: u16,
            #[serde(skip_serializing_if = "Option::is_none")]
            protocol: Option<&'a str>,
            #[serde(skip_serializing_if = "Option::is_none")]
            supports_ops: Option<bool>,
            tags: &'a [String],
            username: &'a str,
            via_gateway: bool,
        }

        #[derive(Serialize)]
        struct Catalog<'a> {
            hosts: Vec<HostSummary<'a>>,
        }

        let Some(hub) = self.hub() else {
            return (0, r#"{"hosts":[]}"#.into());
        };
        let q = query
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_ascii_lowercase);
        let daemon_live = self.live_daemon_sessions().await;

        let state = hub.state.read().await;
        let sessions = state
            .ui_sessions
            .iter()
            .filter(|s| {
                if include_all {
                    s.phase == "ready"
                        && matches!(
                            s.kind.as_str(),
                            "terminal" | "remoteDesktop" | "fileTransfer"
                        )
                } else {
                    is_ready_ui_ssh(s)
                }
            })
            .filter_map(|s| Some((s.host_id.as_deref()?, s.id.as_str())))
            .chain(
                daemon_live
                    .iter()
                    .map(|s| (s.host_id.as_str(), s.session_id.as_str())),
            );
        let revision = state.catalog_revision();
        if q.is_none() && !include_all {
            let catalog = self.host_catalog.lock().unwrap_or_else(|e| e.into_inner());
            if let Some(cached) = catalog.as_ref() {
                if cached.revision == revision && cached.same_sessions(sessions.clone()) {
                    return (cached.count, cached.text.clone());
                }
            }
        }
        let mut hosts: Vec<&SyncedHost> = state
            .hosts
            .values()
            .filter(|h| include_all || h.supports_ssh_channels())
            .filter(|h| match &q {
                None => true,
                Some(term) => {
                    let protocol_terms = if include_all {
                        if h.mosh_enabled {
                            "ssh mosh"
                        } else {
                            h.service_type.as_ref()
                        }
                    } else {
                        ""
                    };
                    let hay = format!(
                        "{} {} {} {} {}",
                        h.name,
                        h.hostname,
                        h.username,
                        h.tags.join(" "),
                        protocol_terms
                    )
                    .to_ascii_lowercase();
                    hay.contains(term)
                }
            })
            .collect();
        hosts.sort_by(|a, b| a.name.cmp(&b.name));

        let mut connected: HashMap<&str, Vec<&str>> = HashMap::new();
        for (host, id) in sessions.clone() {
            connected.entry(host).or_default().push(id);
        }

        let count = hosts.len();
        let catalog = Catalog {
            hosts: hosts
                .into_iter()
                .map(|h| {
                    let host_key_trusted = match h.service_type.as_ref() {
                        "ssh" => state.find_known_host("ssh", &h.hostname, h.port).is_some(),
                        "rdp" => state.find_known_host("rdp", &h.hostname, h.port).is_some(),
                        _ => false,
                    };
                    let has_saved_credentials = if h.service_type == "telnet" {
                        true
                    } else {
                        h.has_saved_credentials
                            .unwrap_or_else(|| has_credentials_in_state(&state, h))
                    };
                    HostSummary {
                        host_id: &h.id,
                        name: &h.name,
                        hostname: &h.hostname,
                        port: h.port,
                        username: &h.username,
                        protocol: include_all.then_some(h.service_type.as_ref()),
                        mosh_enabled: (include_all && h.mosh_enabled).then_some(true),
                        supports_ops: include_all.then_some(h.supports_ssh_channels()),
                        tags: &h.tags,
                        via_gateway: h.gateway_id.is_some(),
                        has_saved_credentials,
                        host_key_trusted,
                        connected_session_ids: connected
                            .get(h.id.as_str())
                            .map_or(&[], Vec::as_slice),
                    }
                })
                .collect(),
        };
        let text =
            serde_json::to_string(&catalog).expect("host summaries contain only JSON primitives");
        if q.is_none() && !include_all {
            let cached = CachedHostCatalog {
                revision,
                sessions: sessions
                    .map(|(h, s)| (h.to_owned(), s.to_owned()))
                    .collect(),
                count,
                text: text.clone(),
                encoded: None,
            };
            *self.host_catalog.lock().unwrap_or_else(|e| e.into_inner()) = Some(cached);
        }
        (count, text)
    }

    async fn resolve_session_target(
        &self,
        raw_id: Option<&Value>,
    ) -> std::result::Result<ResolvedSessionTarget, String> {
        let daemon_live = self.live_daemon_sessions().await;
        let ui_sessions = if let Some(hub) = self.hub() {
            hub.state.read().await.ui_sessions.clone()
        } else {
            Vec::new()
        };

        if let Some(id_str) = raw_id
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            if let Some(ui) = ui_sessions
                .into_iter()
                .find(|s| s.id == id_str && is_ready_ui_ssh(s))
            {
                let label = format!("{} · {}", ui.title, format_ui_address(&ui));
                return Ok(ResolvedSessionTarget::Ui {
                    session_id: ui.id,
                    label,
                });
            }
            if let Some(d) = daemon_live.into_iter().find(|s| s.session_id == id_str) {
                let label = format!("{} · {}", d.name, format_daemon_address(&d));
                return Ok(ResolvedSessionTarget::Daemon { label, session: d });
            }
            return Err(format!(
                "No ready SSH terminal session with session_id \"{id_str}\". Call list_sessions or connect_host first."
            ));
        }

        let mut candidates: Vec<ResolvedSessionTarget> = Vec::new();
        for ui in ui_sessions.into_iter().filter(is_ready_ui_ssh) {
            let label = format!("{} · {}", ui.title, format_ui_address(&ui));
            candidates.push(ResolvedSessionTarget::Ui {
                session_id: ui.id,
                label,
            });
        }
        for d in daemon_live {
            let label = format!("{} · {}", d.name, format_daemon_address(&d));
            candidates.push(ResolvedSessionTarget::Daemon { label, session: d });
        }

        match candidates.len() {
            0 => Err("No ready SSH session is currently open. Call list_hosts and connect_host, or open an SSH session in PagaShell first.".into()),
            1 => Ok(candidates.into_iter().next().unwrap()),
            _ => {
                let avail: Vec<String> = candidates
                    .into_iter()
                    .map(|c| match c {
                        ResolvedSessionTarget::Ui { session_id, label } => {
                            format!("{session_id} ({label})")
                        }
                        ResolvedSessionTarget::Daemon { session, .. } => {
                            format!("{} ({})", session.session_id, session.name)
                        }
                    })
                    .collect();
                Err(format!(
                    "Multiple ready SSH sessions are open ({}). Specify session_id explicitly.",
                    avail.join(", ")
                ))
            }
        }
    }

    async fn call_tool_inner(
        self: &Arc<Self>,
        name: String,
        arguments: Value,
        client_session: Option<Arc<McpSessionHandle>>,
    ) -> McpToolResult {
        let started = Instant::now();

        let args_map = arguments.as_object().cloned().unwrap_or_default();

        let finish = |mgr: Arc<Self>,
                      tool: String,
                      target: Option<String>,
                      res: McpToolResult,
                      override_status: Option<&'static str>,
                      note: Option<String>| async move {
            mgr.record_audit(
                McpInvocation {
                    scope: "operations",
                    tool,
                    target,
                    arguments,
                    started,
                },
                &res,
                override_status,
                note,
            )
            .await;
            res
        };

        let access_mode = self.runtime.read().await.access_mode.clone();
        let read_only = access_mode == "readOnly";
        let rc_enabled = self.runtime.read().await.remote_code_enabled;

        if is_remote_code_tool(&name) {
            let generation = self.code_generation.load(Ordering::Acquire);
            let allowed = rc_enabled
                && client_session.as_ref().is_none_or(|s| s.is_active())
                && (!remote_code_tool_writes(&name) || !read_only);
            if !allowed {
                let reason = if !rc_enabled {
                    "Remote code development is disabled."
                } else {
                    "MCP server is in read-only mode."
                };
                return finish(
                    self.clone(),
                    name,
                    None,
                    McpToolResult {
                        text: reason.into(),
                        is_error: true,
                        structured_content: None,
                    },
                    Some("denied"),
                    Some(reason.into()),
                )
                .await;
            }

            let target = match self
                .resolve_session_target(args_map.get("session_id"))
                .await
            {
                Ok(t) => t,
                Err(msg) => {
                    return finish(
                        self.clone(),
                        name,
                        None,
                        McpToolResult {
                            text: msg,
                            is_error: true,
                            structured_content: None,
                        },
                        None,
                        Some("SSH session unavailable".into()),
                    )
                    .await;
                }
            };

            let (label, res, ui_denied) = match target {
                ResolvedSessionTarget::Ui { session_id, label } => {
                    let (res, denied) = self
                        .forward_to_ui(
                            &name,
                            Value::Object(args_map),
                            Some(session_id),
                            client_session,
                        )
                        .await;
                    (label, res, denied)
                }
                ResolvedSessionTarget::Daemon { session, label } => {
                    let (exec_id, exec_cancel) = self.register_cancel().await;
                    let (combined_cancel, _watch_guard) =
                        link_client_cancel(&exec_cancel, client_session.as_deref());

                    let data = execute_remote_code_tool(
                        &name,
                        &args_map,
                        &session.session_id,
                        session.ssh_session_id,
                        &self.code_cache,
                        &combined_cancel,
                    )
                    .await;
                    self.unregister_cancel(exec_id).await;

                    let val = if generation != self.code_generation.load(Ordering::Acquire)
                        || !self.runtime.read().await.remote_code_enabled
                        || (remote_code_tool_writes(&name)
                            && self.runtime.read().await.access_mode == "readOnly")
                        || client_session.as_ref().is_some_and(|s| !s.is_active())
                    {
                        json!({
                            "session_id": session.session_id,
                            "error": "disabled_or_disconnected",
                        })
                    } else {
                        Value::Object(data)
                    };

                    let failed = val.get("error").is_some()
                        || val.get("completionKnown") == Some(&Value::Bool(false));
                    let res = McpToolResult {
                        text: val.to_string(),
                        is_error: failed,
                        structured_content: Some(val),
                    };
                    (label, res, false)
                }
            };
            let denied = ui_denied
                || (res.is_error
                    && res
                        .structured_content
                        .as_ref()
                        .is_some_and(remote_code_denied));
            let note = if denied {
                "remote code operation denied"
            } else if res.is_error {
                "remote code operation failed"
            } else {
                "ok"
            };
            return finish(
                self.clone(),
                name,
                Some(label),
                res,
                denied.then_some("denied"),
                Some(note.into()),
            )
            .await;
        }

        // Standard 16 Ops tools
        match name.as_str() {
            "list_sessions" => {
                let list = self.session_summaries().await;
                let count = list.len();
                return finish(
                    self.clone(),
                    name,
                    None,
                    McpToolResult {
                        text: json!({ "sessions": list }).to_string(),
                        is_error: false,
                        structured_content: None,
                    },
                    None,
                    Some(format!("{count} session(s)")),
                )
                .await;
            }
            "list_hosts" => {
                let q = args_map.get("query").and_then(Value::as_str);
                let include_all = args_map.get("include_all") == Some(&Value::Bool(true));
                let (count, text) = self.host_summaries(q, include_all).await;
                return finish(
                    self.clone(),
                    name,
                    None,
                    McpToolResult {
                        text,
                        is_error: false,
                        structured_content: None,
                    },
                    None,
                    Some(if include_all {
                        format!("{count} service(s)")
                    } else {
                        format!("{count} SSH host(s)")
                    }),
                )
                .await;
            }
            "open_service" => {
                let host_id = args_map
                    .get("host_id")
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .unwrap_or("");
                let target_name = args_map
                    .get("name")
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .unwrap_or("");
                let (ui_attached, target_label) = if let Some(hub) = self.hub() {
                    let state = hub.state.read().await;
                    let label = if !host_id.is_empty() {
                        state
                            .hosts
                            .get(host_id)
                            .map(|h| {
                                format!("{} · {}", h.name, h.display_address_with_user(&h.username))
                            })
                            .or_else(|| Some(host_id.to_owned()))
                    } else if !target_name.is_empty() {
                        Some(target_name.to_owned())
                    } else {
                        None
                    };
                    (state.ui_attached, label)
                } else {
                    (false, None)
                };
                if !ui_attached {
                    return finish(
                        self.clone(),
                        name,
                        target_label,
                        McpToolResult {
                            text: "PagaShell desktop UI is not open. Open PagaShell to launch interactive workspace tabs, or use connect_host for a headless SSH session.".into(),
                            is_error: true,
                            structured_content: None,
                        },
                        None,
                        Some("ui unavailable".into()),
                    )
                    .await;
                }
                let (res, denied) = self
                    .forward_to_ui(
                        "open_service",
                        Value::Object(args_map),
                        None,
                        client_session,
                    )
                    .await;
                let note = if denied {
                    "denied"
                } else if res.is_error {
                    "failed"
                } else {
                    "opened"
                };
                return finish(
                    self.clone(),
                    name,
                    target_label,
                    res,
                    denied.then_some("denied"),
                    Some(note.into()),
                )
                .await;
            }
            "connect_host" => {
                let (res, tgt, note, denied) = self.connect_host(&args_map, client_session).await;
                return finish(
                    self.clone(),
                    name,
                    tgt,
                    res,
                    if denied { Some("denied") } else { None },
                    Some(note),
                )
                .await;
            }
            "read_skill" => {
                let id = args_map.get("id").and_then(Value::as_str).unwrap_or("");
                let Some(skill) = find_skill(id) else {
                    return finish(
                        self.clone(),
                        name,
                        None,
                        McpToolResult {
                            text: "Unknown skill.".into(),
                            is_error: true,
                            structured_content: None,
                        },
                        None,
                        None,
                    )
                    .await;
                };
                return finish(
                    self.clone(),
                    name,
                    Some(skill.id.to_owned()),
                    McpToolResult {
                        text: skill.instructions.to_owned(),
                        is_error: false,
                        structured_content: None,
                    },
                    None,
                    Some(skill.title.to_owned()),
                )
                .await;
            }
            "edit_remote_file" | "rollback_remote_file" | "send_terminal_command" => {
                if read_only {
                    return finish(
                        self.clone(),
                        name.clone(),
                        None,
                        McpToolResult {
                            text: format!("MCP server is in read-only mode. {name} is disabled."),
                            is_error: true,
                            structured_content: None,
                        },
                        Some("denied"),
                        Some("blocked by read-only mode".into()),
                    )
                    .await;
                }
            }
            "get_server_status"
            | "inspect_server_profile"
            | "get_processes"
            | "get_network_ports"
            | "get_docker_resources"
            | "list_remote_dir"
            | "read_remote_file"
            | "read_terminal_output"
            | "exec_ssh_command" => {}
            _ => {
                return finish(
                    self.clone(),
                    name.clone(),
                    None,
                    McpToolResult {
                        text: format!("Unknown tool: {name}"),
                        is_error: true,
                        structured_content: None,
                    },
                    None,
                    None,
                )
                .await;
            }
        }

        let target = match self
            .resolve_session_target(args_map.get("session_id"))
            .await
        {
            Ok(t) => t,
            Err(msg) => {
                return finish(
                    self.clone(),
                    name,
                    None,
                    McpToolResult {
                        text: msg,
                        is_error: true,
                        structured_content: None,
                    },
                    None,
                    None,
                )
                .await;
            }
        };

        let is_mutating_invalidate = matches!(
            name.as_str(),
            "exec_ssh_command"
                | "edit_remote_file"
                | "rollback_remote_file"
                | "send_terminal_command"
        );

        let (target_label, res, note, override_st) = match target {
            ResolvedSessionTarget::Ui { session_id, label } => {
                let mut forwarded_args = args_map;
                forwarded_args.insert("session_id".into(), Value::String(session_id.clone()));
                let (r, denied) = self
                    .forward_to_ui(
                        &name,
                        Value::Object(forwarded_args),
                        Some(session_id),
                        client_session,
                    )
                    .await;
                (Some(label), r, None, denied.then_some("denied"))
            }
            ResolvedSessionTarget::Daemon { session, label } => {
                let (exec_id, exec_cancel) = self.register_cancel().await;
                let (combined_cancel, _watch_guard) =
                    link_client_cancel(&exec_cancel, client_session.as_deref());
                let (r, note, st) = self
                    .execute_ops_on_daemon_session(&name, &args_map, &session, &combined_cancel)
                    .await;
                self.unregister_cancel(exec_id).await;
                (Some(label), r, note, st)
            }
        };

        if is_mutating_invalidate {
            self.code_cache.invalidate().await;
        }

        finish(self.clone(), name, target_label, res, override_st, note).await
    }

    async fn connect_host(
        &self,
        args: &Map<String, Value>,
        client_session: Option<Arc<McpSessionHandle>>,
    ) -> (McpToolResult, Option<String>, String, bool) {
        let host_id = args
            .get("host_id")
            .and_then(Value::as_str)
            .map(str::trim)
            .unwrap_or("");
        let name = args
            .get("name")
            .and_then(Value::as_str)
            .map(str::trim)
            .unwrap_or("");
        let reuse_existing = args.get("reuse_existing") != Some(&Value::Bool(false));

        if host_id.is_empty() && name.is_empty() {
            return (
                McpToolResult {
                    text: "Provide host_id or name from list_hosts.".into(),
                    is_error: true,
                    structured_content: None,
                },
                None,
                "missing host_id/name".into(),
                false,
            );
        }

        let Some(hub) = self.hub() else {
            return (
                McpToolResult {
                    text: "Daemon unavailable.".into(),
                    is_error: true,
                    structured_content: None,
                },
                None,
                "daemon unavailable".into(),
                false,
            );
        };

        let host_opt = {
            let state = hub.state.read().await;
            if !host_id.is_empty() {
                state.hosts.get(host_id).cloned()
            } else {
                let matches: Vec<SyncedHost> = state
                    .hosts
                    .values()
                    .filter(|h| h.supports_ssh_channels() && h.name == name)
                    .cloned()
                    .collect();
                if matches.len() > 1 {
                    let ids: Vec<&str> = matches.iter().map(|h| h.id.as_str()).collect();
                    return (
                        McpToolResult {
                            text: format!(
                                "Multiple saved SSH hosts share the name \"{name}\" (host_ids: {}). Specify host_id explicitly.",
                                ids.join(", ")
                            ),
                            is_error: true,
                            structured_content: None,
                        },
                        Some(name.to_owned()),
                        "ambiguous host name".into(),
                        false,
                    );
                }
                matches.into_iter().next()
            }
        };

        let Some(host) = host_opt else {
            return (
                McpToolResult {
                    text: "Saved host not found. Call list_hosts first.".into(),
                    is_error: true,
                    structured_content: None,
                },
                Some(if !host_id.is_empty() {
                    host_id.to_owned()
                } else {
                    name.to_owned()
                }),
                "host not found".into(),
                false,
            );
        };

        let target = format!(
            "{} · {}",
            host.name,
            host.display_address_with_user(&host.username)
        );
        if !host.supports_ssh_channels() {
            let msg = if host.mosh_enabled {
                "MCP SSH tools require a regular SSH connection. Mosh is enabled for this service."
            } else {
                "RDP and VNC desktop services are not supported by MCP SSH tools."
            };
            return (
                McpToolResult {
                    text: msg.into(),
                    is_error: true,
                    structured_content: None,
                },
                Some(target),
                if host.mosh_enabled {
                    "Mosh enabled".into()
                } else {
                    "unsupported desktop protocol".into()
                },
                true,
            );
        }

        if reuse_existing {
            // Check ready UI sessions first
            let existing_ui = {
                let state = hub.state.read().await;
                state
                    .ui_sessions
                    .iter()
                    .find(|s| s.host_id.as_deref() == Some(host.id.as_str()) && is_ready_ui_ssh(s))
                    .cloned()
            };
            if let Some(ui) = existing_ui {
                let sid = ui.id.clone();
                return (
                    McpToolResult {
                        text: json!({
                            "session_id": sid,
                            "host_id": host.id,
                            "name": host.name,
                            "hostname": host.hostname,
                            "port": host.port,
                            "username": if ui.username.is_empty() { host.username } else { ui.username },
                            "reused": true,
                            "phase": "ready",
                        })
                        .to_string(),
                        is_error: false,
                        structured_content: None,
                    },
                    Some(target),
                    format!("reused {sid}"),
                    false,
                );
            }
            // Check ready daemon headless SSH sessions
            let live_daemon = self.live_daemon_sessions().await;
            if let Some(d) = live_daemon.into_iter().find(|s| s.host_id == host.id) {
                let sid = d.session_id.clone();
                return (
                    McpToolResult {
                        text: json!({
                            "session_id": sid,
                            "host_id": d.host_id,
                            "name": d.name,
                            "hostname": d.hostname,
                            "port": d.port,
                            "username": d.username,
                            "reused": true,
                            "phase": "ready",
                        })
                        .to_string(),
                        is_error: false,
                        structured_content: None,
                    },
                    Some(target),
                    format!("reused {sid}"),
                    false,
                );
            }
        }

        // Resolve chain + credentials, refreshing from UI if attached & not yet cached in daemon RAM
        let mut chain_res = {
            let state = hub.state.read().await;
            build_connect_chain_from_state(&state, &host.id, false)
        };
        if let Err(ConnectError::Other {
            code: "ssh_credentials_unavailable" | "ssh_gateway_unavailable",
            ..
        }) = &chain_res
        {
            let ui_attached = hub.state.read().await.ui_attached;
            if ui_attached {
                let _ = hub
                    .call_ui_callback(
                        "ui.resolve_host_secrets",
                        json!({ "hostId": host.id }),
                        false,
                        Duration::from_secs(10),
                    )
                    .await;
                let state = hub.state.read().await;
                chain_res = build_connect_chain_from_state(&state, &host.id, false);
            }
        }

        let (chain, _addr) = match chain_res {
            Ok(pair) => pair,
            Err(err) => {
                return (
                    McpToolResult {
                        text: format!("{}: {}", err.code(), err.message()),
                        is_error: true,
                        structured_content: None,
                    },
                    Some(target),
                    "missing saved credentials".into(),
                    true,
                );
            }
        };

        let effective_username = chain.target.username.clone();
        let via_gateway = !chain.gateway_chain.is_empty();
        let cancel = client_session
            .as_ref()
            .map(|session| session.cancellation_token().child_token())
            .unwrap_or_default();
        let connect = connect_chain(chain, HostKeyPolicy::StrictTrustedOnly, &cancel);
        tokio::pin!(connect);
        let connect_res = tokio::time::timeout(Duration::from_secs(30), &mut connect).await;

        let connected = match connect_res {
            Err(_) => {
                cancel.cancel();
                // Let the connector release any intermediate gateway sessions.
                if let Ok(late) = connect.await {
                    let _ = ssh_disconnect(late.session_id).await;
                }
                return (
                    McpToolResult {
                        text: "SSH connection timed out after 30 seconds.".into(),
                        is_error: true,
                        structured_content: None,
                    },
                    Some(target),
                    "connection timeout".into(),
                    false,
                );
            }
            Ok(Err(err)) => {
                let host_key_rejected = matches!(
                    err,
                    ConnectError::HostKeyUntrusted(_) | ConnectError::HostKeyChanged { .. }
                );
                let msg = err.message();
                let mut body = json!({
                    "connected": false,
                    "host_id": host.id,
                    "error": msg,
                });
                if host_key_rejected {
                    body["code"] = json!("host_key_verification_failed");
                }
                return (
                    McpToolResult {
                        text: body.to_string(),
                        is_error: true,
                        structured_content: None,
                    },
                    Some(target),
                    if host_key_rejected {
                        "host key rejected".into()
                    } else {
                        "connection failed".into()
                    },
                    host_key_rejected,
                );
            }
            Ok(Ok(c)) => c,
        };

        let seq = self.next_session_seq.fetch_add(1, Ordering::Relaxed);
        let session_id = format!("daemon-ssh-{seq}");
        let entry = DaemonSshSession {
            session_id: session_id.clone(),
            ssh_session_id: connected.session_id,
            host_id: host.id.clone(),
            name: host.name.clone(),
            hostname: host.hostname.clone(),
            port: host.port,
            username: effective_username.clone(),
            via_gateway,
        };
        let mut sessions = self.daemon_sessions.lock().await;
        if cancel.is_cancelled() {
            drop(sessions);
            let _ = ssh_disconnect(connected.session_id).await;
            return (
                McpToolResult {
                    text: "MCP request cancelled.".into(),
                    is_error: true,
                    structured_content: None,
                },
                Some(target),
                "cancelled".into(),
                false,
            );
        }
        sessions.insert(session_id.clone(), entry);
        drop(sessions);

        (
            McpToolResult {
                text: json!({
                    "session_id": session_id,
                    "host_id": host.id,
                    "name": host.name,
                    "hostname": host.hostname,
                    "port": host.port,
                    "username": effective_username,
                    "reused": false,
                    "phase": "ready",
                })
                .to_string(),
                is_error: false,
                structured_content: None,
            },
            Some(target),
            format!("connected {session_id}"),
            false,
        )
    }

    async fn forward_to_ui(
        &self,
        tool: &str,
        mut arguments: Value,
        session_id: Option<String>,
        client_session: Option<Arc<McpSessionHandle>>,
    ) -> (McpToolResult, bool) {
        let failed = |text: &str| {
            (
                McpToolResult {
                    text: text.into(),
                    is_error: true,
                    structured_content: None,
                },
                false,
            )
        };
        if client_session.as_ref().is_some_and(|s| !s.is_active()) {
            return failed("MCP session closed.");
        }
        if let (Some(sid), Some(obj)) = (session_id, arguments.as_object_mut()) {
            let has_sid = obj
                .get("session_id")
                .and_then(Value::as_str)
                .is_some_and(|s| !s.trim().is_empty());
            if !has_sid {
                obj.insert("session_id".into(), Value::String(sid));
            }
        }
        let Some(hub) = self.hub() else {
            return failed("Daemon unavailable.");
        };
        let timeout_secs = arguments
            .get("timeout_secs")
            .and_then(Value::as_u64)
            .map_or(35, |t| t.saturating_add(15).clamp(20, 620));
        let call_fut = hub.call_ui_callback(
            "ui.mcp_ops_call",
            json!({
                "tool": tool,
                "arguments": arguments,
            }),
            false,
            Duration::from_secs(timeout_secs),
        );
        let outcome = if let Some(cs) = client_session {
            let cs_tok = cs.cancellation_token();
            tokio::select! {
                biased;
                _ = cs_tok.cancelled() => {
                    return failed("MCP session closed.");
                }
                res = call_fut => res,
            }
        } else {
            call_fut.await
        };
        let Ok(val) = outcome else {
            return failed("Interactive UI session is unavailable. Call connect_host to open a daemon SSH session instead.");
        };
        // Only the private UI callback distinguishes policy denials from other MCP errors.
        // Older UIs omit auditStatus. Never infer it from untrusted tool output.
        let is_error = val.get("isError") == Some(&Value::Bool(true));
        let denied = is_error && val.get("auditStatus").and_then(Value::as_str) == Some("denied");
        let result = McpToolResult {
            text: val
                .get("text")
                .and_then(Value::as_str)
                .unwrap_or("")
                .to_owned(),
            is_error,
            structured_content: val.get("structuredContent").cloned(),
        };
        (result, denied)
    }

    async fn execute_ops_on_daemon_session(
        &self,
        name: &str,
        args: &Map<String, Value>,
        session: &DaemonSshSession,
        cancel: &CancellationToken,
    ) -> (McpToolResult, Option<String>, Option<&'static str>) {
        let sid = &session.session_id;
        let ssh_id = session.ssh_session_id;
        match name {
            "read_terminal_output" | "send_terminal_command" => (
                McpToolResult {
                    text: "Daemon background SSH sessions do not have an interactive terminal PTY. Use exec_ssh_command instead.".into(),
                    is_error: true,
                    structured_content: None,
                },
                Some("terminal unavailable".into()),
                None,
            ),
            "get_server_status" => {
                match tokio::time::timeout(Duration::from_secs(20), ssh_read_server_status(ssh_id))
                    .await
                {
                    Ok(Ok(raw)) => match parse_server_status_snapshot(sid, &raw) {
                        Ok(snap) => {
                            let note = snap
                                .get("system")
                                .and_then(Value::as_str)
                                .unwrap_or("ok")
                                .to_owned();
                            (
                                McpToolResult {
                                    text: snap.to_string(),
                                    is_error: false,
                                    structured_content: None,
                                },
                                Some(note),
                                None,
                            )
                        }
                        Err(e) => tool_err(e),
                    },
                    Ok(Err(_)) => tool_err("Failed to read server status.".into()),
                    Err(_) => tool_timeout(),
                }
            }
            "inspect_server_profile" => {
                match tokio::time::timeout(Duration::from_secs(20), ssh_read_server_profile(ssh_id))
                    .await
                {
                    Ok(Ok(raw)) => {
                        let profile = parse_server_profile(&raw);
                        (
                            McpToolResult {
                                text: json!({ "session_id": sid, "result": profile }).to_string(),
                                is_error: false,
                                structured_content: None,
                            },
                            Some("ok".into()),
                            None,
                        )
                    }
                    Ok(Err(_)) => tool_err("Failed to inspect server profile.".into()),
                    Err(_) => tool_timeout(),
                }
            }
            "get_processes" => {
                let by_mem = args.get("sort").and_then(Value::as_str) == Some("memory");
                let limit = bounded_usize(args.get("limit"), 20, 1, 100);
                match tokio::time::timeout(Duration::from_secs(20), ssh_read_processes(ssh_id, None))
                    .await
                {
                    Ok(Ok(sample)) => (
                            McpToolResult {
                                text: json!({ "session_id": sid, "result": process_summary(&sample, by_mem, limit) }).to_string(),
                                is_error: false,
                                structured_content: None,
                            },
                            Some("ok".into()),
                            None,
                        ),
                    Ok(Err(_)) => tool_err("Failed to read processes.".into()),
                    Err(_) => tool_timeout(),
                }
            }
            "get_network_ports" => {
                match tokio::time::timeout(Duration::from_secs(20), ssh_read_network_ports(ssh_id))
                    .await
                {
                    Ok(Ok(sample)) => (
                            McpToolResult {
                                text: json!({ "session_id": sid, "result": port_summary(&sample) }).to_string(),
                                is_error: false,
                                structured_content: None,
                            },
                            Some("ok".into()),
                            None,
                        ),
                    Ok(Err(_)) => tool_err("Failed to read network ports.".into()),
                    Err(_) => tool_timeout(),
                }
            }
            "get_docker_resources" => {
                let kind_str = args
                    .get("kind")
                    .and_then(Value::as_str)
                    .unwrap_or("container");
                let Some(kind) = parse_docker_kind(kind_str) else {
                    return tool_err("Unknown Docker resource kind.".into());
                };
                match tokio::time::timeout(
                    Duration::from_secs(20),
                    ssh_read_docker_resources(ssh_id, kind),
                )
                .await
                {
                    Ok(Ok(raw)) => match parse_docker_resources(&raw, kind) {
                        Ok(resources) => {
                            if let Some(id_val) = args.get("resource_id") {
                                let Some(rid) = id_val.as_str() else {
                                    return tool_err("No such resource in the selected session. Get its exact ID first.".into());
                                };
                                let Some(found) = resources.iter().find(|r| r.id == rid) else {
                                    return tool_err("No such resource in the selected session. Get its exact ID first.".into());
                                };
                                match tokio::time::timeout(
                                    Duration::from_secs(20),
                                    ssh_read_docker_details(ssh_id, kind, rid.to_owned()),
                                )
                                .await
                                {
                                    Ok(Ok(det_raw)) => match parse_docker_details(&det_raw, found, kind) {
                                        Ok(detail) => (
                                            McpToolResult {
                                                text: json!({ "session_id": sid, "result": docker_resource_summary(&detail) }).to_string(),
                                                is_error: false,
                                                structured_content: None,
                                            },
                                            Some("ok".into()),
                                            None,
                                        ),
                                        Err(e) => tool_err(e),
                                    },
                                    Ok(Err(_)) => tool_err("Failed to inspect Docker resource.".into()),
                                    Err(_) => tool_timeout(),
                                }
                            } else {
                                let total = resources.len();
                                let list: Vec<Value> = resources
                                    .iter()
                                    .take(50)
                                    .map(docker_resource_summary)
                                    .collect();
                                (
                                    McpToolResult {
                                        text: json!({
                                            "session_id": sid,
                                            "result": { "total": total, "resources": list }
                                        })
                                        .to_string(),
                                        is_error: false,
                                        structured_content: None,
                                    },
                                    Some("ok".into()),
                                    None,
                                )
                            }
                        }
                        Err(e) => tool_err(e),
                    },
                    Ok(Err(_)) => tool_err("Failed to read Docker resources.".into()),
                    Err(_) => tool_timeout(),
                }
            }
            "list_remote_dir" => {
                let path_opt = args.get("path").and_then(Value::as_str);
                let Some(path) = path_opt.filter(|p| is_valid_agent_path(p, true)) else {
                    return tool_err("An absolute directory path is required.".into());
                };
                match tokio::time::timeout(
                    Duration::from_secs(20),
                    sftp_list_dir(ssh_id, path.to_owned()),
                )
                .await
                {
                    Ok(Ok(entries)) => {
                        let filtered: Vec<_> = entries
                            .into_iter()
                            .filter(|e| e.name != "." && e.name != "..")
                            .collect();
                        let total = filtered.len();
                        let rows: Vec<Value> = filtered
                            .into_iter()
                            .take(120)
                            .map(|e| {
                                let modified = if e.modified_unix == 0 {
                                    Value::Null
                                } else {
                                    Value::String(format_unix_iso8601(e.modified_unix))
                                };
                                json!({
                                    "name": e.name,
                                    "directory": e.is_dir,
                                    "sizeBytes": e.size,
                                    "modified": modified,
                                })
                            })
                            .collect();
                        (
                            McpToolResult {
                                text: json!({
                                    "session_id": sid,
                                    "result": {
                                        "path": path,
                                        "total": total,
                                        "entries": rows,
                                    }
                                })
                                .to_string(),
                                is_error: false,
                                structured_content: None,
                            },
                            Some(path.to_owned()),
                            None,
                        )
                    }
                    Ok(Err(_)) => tool_err("Failed to list remote directory.".into()),
                    Err(_) => tool_timeout(),
                }
            }
            "read_remote_file" => self.daemon_read_remote_file(args, sid, ssh_id).await,
            "exec_ssh_command" => self.daemon_exec_ssh_command(args, sid, ssh_id, cancel).await,
            "edit_remote_file" => self.daemon_edit_remote_file(args, sid, ssh_id, cancel).await,
            "rollback_remote_file" => self.daemon_rollback_remote_file(args, sid, ssh_id).await,
            _ => tool_err(format!("Unknown tool: {name}")),
        }
    }

    async fn daemon_read_remote_file(
        &self,
        args: &Map<String, Value>,
        sid: &str,
        ssh_id: u32,
    ) -> (McpToolResult, Option<String>, Option<&'static str>) {
        let Some(path) = args
            .get("path")
            .and_then(Value::as_str)
            .filter(|p| is_valid_agent_path(p, false))
        else {
            return (
                McpToolResult {
                    text: "An absolute file path is required.".into(),
                    is_error: true,
                    structured_content: None,
                },
                Some("invalid path".into()),
                None,
            );
        };
        let use_sudo = args.get("use_sudo") == Some(&Value::Bool(true));
        match tokio::time::timeout(
            Duration::from_secs(20),
            ssh_read_remote_text(ssh_id, path.to_owned(), use_sudo, None, None),
        )
        .await
        {
            Ok(Ok(file)) => {
                let page = format_remote_file_page(
                    sid,
                    path,
                    &file,
                    args.get("start_line"),
                    args.get("max_lines"),
                );
                (
                    McpToolResult {
                        text: page.to_string(),
                        is_error: false,
                        structured_content: None,
                    },
                    Some(path.to_owned()),
                    None,
                )
            }
            Ok(Err(e)) => file_error_result(&e, path),
            Err(_) => tool_timeout(),
        }
    }

    async fn daemon_exec_ssh_command(
        &self,
        args: &Map<String, Value>,
        sid: &str,
        ssh_id: u32,
        cancel: &CancellationToken,
    ) -> (McpToolResult, Option<String>, Option<&'static str>) {
        let command_val = args.get("command").and_then(Value::as_str);
        let purpose_ok = match args.get("purpose") {
            None | Some(Value::Null) => true,
            Some(Value::String(p)) => utf16_len(p) <= 2000,
            _ => false,
        };
        let Some(command) = command_val.filter(|c| is_valid_agent_command(c) && purpose_ok) else {
            return (
                McpToolResult {
                    text: "Invalid command or purpose (empty, too long, control characters, or embedded credentials/secrets are rejected). Nothing executed.".into(),
                    is_error: true,
                    structured_content: None,
                },
                Some("invalid command".into()),
                Some("denied"),
            );
        };
        let risk = classify_shell_command(command);
        let read_only = self.runtime.read().await.access_mode == "readOnly";
        if read_only && risk != AgentCommandRisk::ReadOnly {
            return (
                McpToolResult {
                    text: "MCP server is in read-only mode; only allowlisted read-only commands are permitted. Nothing executed.".into(),
                    is_error: true,
                    structured_content: None,
                },
                Some(format!(
                    "blocked ({}): {}",
                    risk.as_str(),
                    truncate_tool_output(command, 80)
                )),
                Some("denied"),
            );
        }

        let timeout_secs = bounded_usize(args.get("timeout_secs"), 60, 1, 600) as u32;
        let started = Instant::now();
        let res = run_exec_capture(ssh_id, command.to_owned(), timeout_secs, cancel).await;
        let duration_ms = started.elapsed().as_millis() as u64;

        let err_lower = res.stderr.to_ascii_lowercase();
        let sudo_req = (command.contains("sudo") && command.contains("-n"))
            && (res.exit_code == Some(77)
                || (res.exit_code.is_some_and(|c| c != 0)
                    && err_lower.contains("sudo:")
                    && (err_lower.contains("password is required")
                        || err_lower.contains("a terminal is required")
                        || err_lower.contains("需要密码")
                        || err_lower.contains("需要终端"))));
        let stdout = clean_ssh_output_text(&res.stdout);
        let stderr = clean_ssh_output_text(&res.stderr);
        let truncated = res.truncated || utf16_len(&stdout) > 12000 || utf16_len(&stderr) > 12000;
        let mut payload = Map::new();
        payload.insert("session_id".into(), Value::String(sid.to_owned()));
        payload.insert("risk".into(), Value::String(risk.as_str().into()));
        payload.insert(
            "exitCode".into(),
            res.exit_code.map_or(Value::Null, |c| json!(c)),
        );
        payload.insert(
            "stdout".into(),
            Value::String(truncate_tool_output(&stdout, 12000)),
        );
        payload.insert(
            "stderr".into(),
            Value::String(truncate_tool_output(&stderr, 12000)),
        );
        payload.insert("durationMs".into(), json!(duration_ms));
        payload.insert("timedOut".into(), json!(res.timed_out));
        payload.insert("cancelled".into(), json!(res.cancelled));
        payload.insert("truncated".into(), json!(truncated));
        payload.insert("sudoPasswordRequired".into(), json!(sudo_req));
        payload.insert(
            "completionKnown".into(),
            json!(res.exit_code.is_some() && !res.timed_out && !res.cancelled),
        );
        if sudo_req {
            payload.insert(
                "note".into(),
                Value::String("Noninteractive sudo requires a password. Ask the user to run this step directly in PagaShell terminal.".into()),
            );
        } else if res.timed_out || res.cancelled {
            payload.insert(
                "note".into(),
                Value::String("The exec channel was interrupted. A remote service or child process may still have changed state; verify before retrying.".into()),
            );
        }
        let exit_label = res
            .exit_code
            .map_or_else(|| "unknown".into(), |c| c.to_string());
        (
            McpToolResult {
                text: Value::Object(payload).to_string(),
                is_error: res.exit_code.is_none(),
                structured_content: None,
            },
            Some(format!(
                "exit={exit_label} · {}",
                truncate_tool_output(command, 80)
            )),
            None,
        )
    }

    async fn daemon_edit_remote_file(
        &self,
        args: &Map<String, Value>,
        sid: &str,
        ssh_id: u32,
        cancel: &CancellationToken,
    ) -> (McpToolResult, Option<String>, Option<&'static str>) {
        let Some(path) = args
            .get("path")
            .and_then(Value::as_str)
            .filter(|p| is_valid_agent_path(p, false))
        else {
            return invalid_edit_params();
        };
        let Some(purpose) = args
            .get("purpose")
            .and_then(Value::as_str)
            .filter(|p| !p.trim().is_empty() && utf16_len(p) <= 2000)
        else {
            return invalid_edit_params();
        };
        let _ = purpose;
        let content_str = args.get("content").and_then(Value::as_str);
        let edits_arr = args.get("edits").and_then(Value::as_array);
        if content_str.is_some() == edits_arr.is_some() {
            return invalid_edit_params();
        }
        let validation = match args.get("validation_command") {
            None | Some(Value::Null) => None,
            Some(Value::String(v)) if is_agent_validation_command(v) => Some(v.as_str()),
            _ => return invalid_edit_params(),
        };
        let expected_sha = match args.get("expected_sha256") {
            None | Some(Value::Null) => None,
            Some(Value::String(s)) => Some(s.as_str()),
            Some(_) => return invalid_edit_params(),
        };
        let create = args.get("create_if_missing") == Some(&Value::Bool(true));
        let parents = args.get("create_parent_dirs") == Some(&Value::Bool(true));
        let explicit_sudo = args.get("use_sudo") == Some(&Value::Bool(true));
        let sudo = explicit_sudo || is_protected_config(path);
        if parents && !create {
            return (
                McpToolResult {
                    text: "create_parent_dirs can only be used with create_if_missing.".into(),
                    is_error: true,
                    structured_content: None,
                },
                Some("invalid parent dir flag".into()),
                None,
            );
        }

        // Read original with fallback sudo elevation for protected configs
        let mut elevated = explicit_sudo;
        let original = loop {
            match tokio::time::timeout(
                Duration::from_secs(20),
                ssh_read_remote_text(ssh_id, path.to_owned(), elevated, None, None),
            )
            .await
            {
                Ok(Ok(snap)) => break Some(snap),
                Ok(Err(e)) => {
                    let code = map_remote_file_err(&e);
                    if !elevated && sudo && (code == "failed" || code == "notFound") {
                        elevated = true;
                        continue;
                    }
                    if create && code == "notFound" {
                        break None;
                    }
                    return file_error_result(&e, path);
                }
                Err(_) => return tool_timeout(),
            }
        };

        let orig_sha = original.as_ref().map(|o| o.sha256.clone());
        if let Some(exp) = expected_sha {
            if !exp.is_empty() && orig_sha.as_deref() != Some(exp) {
                return (
                    McpToolResult {
                        text: json!({
                            "error": "conflict",
                            "path": path,
                            "note": "Read the current file and inspect any backups before proposing another change."
                        })
                        .to_string(),
                        is_error: true,
                        structured_content: None,
                    },
                    Some(format!("sha256 conflict: {path}")),
                    None,
                );
            }
        }

        let orig_text = original.as_ref().map(|o| o.text.as_str());
        let updated = if let Some(c) = content_str {
            c.to_owned()
        } else {
            let edits_list = edits_arr.unwrap();
            if edits_list.is_empty() || edits_list.len() > 32 || orig_text.is_none() {
                return (
                    McpToolResult {
                        text:
                            "Use 1–32 exact edits for an existing file, or content for a new file."
                                .into(),
                        is_error: true,
                        structured_content: None,
                    },
                    Some("invalid edits".into()),
                    None,
                );
            }
            let mut pairs = Vec::with_capacity(edits_list.len());
            for item in edits_list {
                let Some(obj) = item.as_object() else {
                    return invalid_edit_entry();
                };
                let (Some(old_t), Some(new_t)) = (
                    obj.get("oldText").and_then(Value::as_str),
                    obj.get("newText").and_then(Value::as_str),
                ) else {
                    return invalid_edit_entry();
                };
                if obj.keys().any(|k| k != "oldText" && k != "newText") {
                    return invalid_edit_entry();
                }
                pairs.push((old_t.to_owned(), new_t.to_owned()));
            }
            match apply_text_file_edits(orig_text.unwrap(), &pairs) {
                Ok(u) => u,
                Err(msg) => {
                    return (
                        McpToolResult {
                            text: msg,
                            is_error: true,
                            structured_content: None,
                        },
                        Some("edit match failed".into()),
                        None,
                    );
                }
            }
        };

        if updated.len() > 2 * 1024 * 1024 {
            return (
                McpToolResult {
                    text: "Configuration exceeds the 2 MiB limit. Nothing written.".into(),
                    is_error: true,
                    structured_content: None,
                },
                Some("too large".into()),
                None,
            );
        }

        if orig_text == Some(updated.as_str()) {
            return (
                McpToolResult {
                    text: json!({
                        "session_id": sid,
                        "path": path,
                        "applied": false,
                        "unchanged": true,
                        "sha256": orig_sha,
                    })
                    .to_string(),
                    is_error: false,
                    structured_content: None,
                },
                Some(format!("unchanged: {path}")),
                None,
            );
        }

        if contains_sensitive_output(&updated)
            || orig_text.is_some_and(contains_sensitive_output)
            || has_ssh_control_characters(&updated)
        {
            return (
                McpToolResult {
                    text: "Possible credentials, private key, or nontext content detected. Nothing written.".into(),
                    is_error: true,
                    structured_content: None,
                },
                Some("sensitive content blocked".into()),
                Some("denied"),
            );
        }

        let (diff_text, added, removed) =
            unified_diff_between(orig_text.unwrap_or(""), &updated, path, 12000);
        let written = match tokio::time::timeout(
            Duration::from_secs(30),
            ssh_write_remote_text(
                ssh_id,
                RemoteWriteRequest {
                    path: path.to_owned(),
                    content: updated,
                    expected_sha256: orig_sha.clone(),
                    create_if_missing: create,
                    create_parent_dirs: parents,
                    backup_suffix: generate_remote_backup_suffix(),
                    use_sudo: sudo,
                    encoding: None,
                },
            ),
        )
        .await
        {
            Ok(Ok(w)) => w,
            Ok(Err(e)) => return file_error_result(&e, path),
            Err(_) => return tool_timeout(),
        };

        let mut validation_passed: Option<bool> = None;
        let mut validation_output: Option<String> = None;
        if let Some(val_cmd) = validation {
            let vres = run_exec_capture(ssh_id, val_cmd.to_owned(), 30, cancel).await;
            validation_passed =
                Some(vres.exit_code == Some(0) && !vres.timed_out && !vres.cancelled);
            let combined = [
                clean_ssh_output_text(&vres.stdout),
                clean_ssh_output_text(&vres.stderr),
                vres.error_message.unwrap_or_default(),
            ]
            .into_iter()
            .filter(|s| !s.is_empty())
            .collect::<Vec<_>>()
            .join("\n");
            validation_output = Some(truncate_tool_output(&combined, 8000));
        }

        let mut out = Map::new();
        out.insert("session_id".into(), Value::String(sid.to_owned()));
        out.insert("path".into(), Value::String(path.to_owned()));
        out.insert("applied".into(), Value::Bool(true));
        out.insert(
            "backupPath".into(),
            written.backup_path.map_or(Value::Null, Value::String),
        );
        out.insert("sha256".into(), Value::String(written.new_sha256));
        out.insert(
            "previousSha256".into(),
            orig_sha.map_or(Value::Null, Value::String),
        );
        out.insert("createdNew".into(), Value::Bool(written.created_new));
        out.insert("usedSudo".into(), Value::Bool(sudo));
        out.insert("addedLines".into(), json!(added));
        out.insert("removedLines".into(), json!(removed));
        out.insert("diff".into(), Value::String(scrub_agent_output(&diff_text)));
        out.insert(
            "validationPassed".into(),
            validation_passed.map_or(Value::Null, Value::Bool),
        );
        out.insert(
            "validationOutput".into(),
            validation_output.map_or(Value::Null, Value::String),
        );
        if validation_passed == Some(false) {
            out.insert(
                "note".into(),
                Value::String("Validation did not pass. Do not reload the service; call rollback_remote_file with backupPath and sha256 to revert.".into()),
            );
        }

        (
            McpToolResult {
                text: Value::Object(out).to_string(),
                is_error: false,
                structured_content: None,
            },
            Some(format!("{path} (+{added}/-{removed})")),
            None,
        )
    }

    async fn daemon_rollback_remote_file(
        &self,
        args: &Map<String, Value>,
        sid: &str,
        ssh_id: u32,
    ) -> (McpToolResult, Option<String>, Option<&'static str>) {
        let Some(path) = args
            .get("path")
            .and_then(Value::as_str)
            .filter(|p| is_valid_agent_path(p, false))
        else {
            return invalid_rollback_params();
        };
        let Some(current_sha) = args
            .get("current_sha256")
            .and_then(Value::as_str)
            .filter(|s| !s.trim().is_empty())
        else {
            return invalid_rollback_params();
        };
        let backup_path = match args.get("backup_path") {
            None | Some(Value::Null) => None,
            Some(Value::String(s)) if is_valid_agent_path(s, false) => Some(s.to_owned()),
            Some(_) => return invalid_rollback_params(),
        };
        let backup_sha = match args.get("backup_sha256") {
            None | Some(Value::Null) => None,
            Some(Value::String(s)) => Some(s.to_owned()),
            Some(_) => return invalid_rollback_params(),
        };
        let sudo = args.get("use_sudo") == Some(&Value::Bool(true)) || is_protected_config(path);

        match tokio::time::timeout(
            Duration::from_secs(30),
            ssh_restore_remote_backup(
                ssh_id,
                path.to_owned(),
                backup_path.clone(),
                current_sha.to_owned(),
                backup_sha,
                sudo,
            ),
        )
        .await
        {
            Ok(Ok(())) => (
                McpToolResult {
                    text: json!({
                        "session_id": sid,
                        "path": path,
                        "rolledBack": true,
                        "backupPath": backup_path,
                    })
                    .to_string(),
                    is_error: false,
                    structured_content: None,
                },
                Some(format!("rolled back {path}")),
                None,
            ),
            Ok(Err(e)) => file_error_result(&e, path),
            Err(_) => tool_timeout(),
        }
    }
}

enum ResolvedSessionTarget {
    Ui {
        session_id: String,
        label: String,
    },
    Daemon {
        session: DaemonSshSession,
        label: String,
    },
}

struct OpsMcpDelegate {
    manager: Arc<OpsMcpManager>,
}

impl McpDelegate for OpsMcpDelegate {
    fn encoded_result(&self, result: &Value) -> Option<Arc<RawValue>> {
        // Only retain the current unfiltered public host catalog. Compare the
        // entire result so tools, resources and protocol versions never mix.
        if result.get("isError").is_some() || result.get("structuredContent").is_some() {
            return None;
        }
        let text = result
            .get("content")
            .or_else(|| result.get("contents"))?
            .get(0)?
            .get("text")?
            .as_str()?;
        if text.len() < 64 * 1024 {
            return None;
        }
        let mut cache = self
            .manager
            .host_catalog
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        let catalog = cache.as_mut()?;
        if catalog.text != text {
            return None;
        }
        if let Some((previous, encoded)) = &catalog.encoded {
            if previous.matches(result) {
                return Some(encoded.clone());
            }
        }
        let shell = CatalogEnvelopeShell::from_result(result)?;
        let encoded = Arc::<RawValue>::from(to_raw_value(result).ok()?);
        catalog.encoded = Some((shell, encoded.clone()));
        Some(encoded)
    }

    fn server_name(&self) -> String {
        "pagashell".into()
    }

    fn server_version(&self) -> String {
        "1.0.0".into()
    }

    fn instructions(&self) -> String {
        let rc = self
            .manager
            .runtime
            .try_read()
            .is_ok_and(|r| r.remote_code_enabled);
        ops_instructions(rc)
    }

    fn list_tools(&self) -> Vec<McpToolDefinition> {
        let (read_only, rc) = self
            .manager
            .runtime
            .try_read()
            .map(|r| (r.access_mode == "readOnly", r.remote_code_enabled))
            .unwrap_or((true, false));
        ops_list_tools(read_only, rc)
    }

    fn call_tool(
        &self,
        name: String,
        arguments: Value,
        client_session: Option<Arc<McpSessionHandle>>,
    ) -> BoxFuture<'static, McpToolResult> {
        let mgr = self.manager.clone();
        Box::pin(async move { mgr.call_tool_inner(name, arguments, client_session).await })
    }

    fn list_resources(&self) -> Vec<McpResourceDefinition> {
        ops_list_resources()
    }

    fn read_resource(&self, uri: String) -> BoxFuture<'static, Option<McpResourceContent>> {
        let mgr = self.manager.clone();
        Box::pin(async move {
            if uri == "pagashell://sessions" {
                let sessions = mgr.session_summaries().await;
                return Some(McpResourceContent {
                    uri,
                    mime_type: "application/json".into(),
                    text: json!({ "sessions": sessions }).to_string(),
                });
            }
            if uri == "pagashell://hosts" {
                let (_, text) = mgr.host_summaries(None, false).await;
                return Some(McpResourceContent {
                    uri,
                    mime_type: "application/json".into(),
                    text,
                });
            }
            if let Some(id) = uri.strip_prefix("pagashell://skills/") {
                let skill = find_skill(id)?;
                return Some(McpResourceContent {
                    uri,
                    mime_type: "text/markdown".into(),
                    text: skill.instructions.to_owned(),
                });
            }
            None
        })
    }

    fn list_prompts(&self) -> Vec<McpPromptDefinition> {
        ops_list_prompts()
    }

    fn get_prompt(
        &self,
        name: String,
        arguments: HashMap<String, String>,
    ) -> BoxFuture<'static, Option<McpPromptResult>> {
        Box::pin(async move {
            let id = name.strip_prefix("ops_")?;
            let skill = find_skill(id)?;
            let target = arguments
                .get("target")
                .map(|s| s.trim())
                .filter(|s| !s.is_empty());
            let target_line = match target {
                Some(t) => format!("\n\nTarget host or session: {}", scrub_agent_output(t)),
                None => String::new(),
            };
            Some(McpPromptResult {
                description: skill.description.to_owned(),
                messages: vec![McpPromptMessage {
                    role: "user".into(),
                    text: format!(
                        "Follow this PagaShell operations playbook using the available PagaShell MCP tools.\n\n{}{target_line}",
                        skill.instructions
                    ),
                }],
            })
        })
    }
}

fn normalize_access_mode(mode: &str) -> String {
    if mode == "fullAccess" {
        "fullAccess".into()
    } else {
        "readOnly".into()
    }
}

fn is_ready_ui_ssh(s: &SyncedUiSession) -> bool {
    s.kind == "terminal"
        && s.phase == "ready"
        && !s.mosh_enabled
        && (s.protocol.is_empty() || s.protocol == "ssh")
        && s.supports_ops
}

fn format_ui_address(s: &SyncedUiSession) -> String {
    let user = if s.username.is_empty() {
        String::new()
    } else {
        format!("{}@", s.username)
    };
    if s.port == 22 || s.port == 0 {
        format!("{user}{}", s.hostname)
    } else {
        format!("{user}{}:{}", s.hostname, s.port)
    }
}

fn format_daemon_address(d: &DaemonSshSession) -> String {
    let user = if d.username.is_empty() {
        String::new()
    } else {
        format!("{}@", d.username)
    };
    if d.port == 22 {
        format!("{user}{}", d.hostname)
    } else {
        format!("{user}{}:{}", d.hostname, d.port)
    }
}

fn has_credentials_in_state(state: &DaemonState, host: &SyncedHost) -> bool {
    if let Some(id) = &host.identity_id {
        if let Some(ident) = state.identities.get(id) {
            if ident.auth_type == 3 {
                return true;
            }
            if let Some(r) = &ident.secret_ref {
                if state.secrets.contains(r) {
                    return true;
                }
            }
        }
    }
    match host.ssh_auth.as_deref() {
        Some("agent") => true,
        Some("privateKey") => state
            .secrets
            .contains(&format!("sec-service-key-{}", host.id)),
        None => state.secrets.contains(&format!("sec-host-{}", host.id)),
        Some(_) => false,
    }
}

fn parse_docker_kind(kind: &str) -> Option<DockerResourceKind> {
    match kind {
        "container" => Some(DockerResourceKind::Container),
        "image" => Some(DockerResourceKind::Image),
        "network" => Some(DockerResourceKind::Network),
        "volume" => Some(DockerResourceKind::Volume),
        "compose" => Some(DockerResourceKind::Compose),
        _ => None,
    }
}

fn bounded_usize(val: Option<&Value>, fallback: usize, min: usize, max: usize) -> usize {
    val.and_then(Value::as_i64).map_or(fallback, |n| {
        (n as isize).clamp(min as isize, max as isize) as usize
    })
}

fn format_remote_file_page(
    sid: &str,
    path: &str,
    file: &crate::api::agent_ops::RemoteTextFile,
    start_line_arg: Option<&Value>,
    max_lines_arg: Option<&Value>,
) -> Value {
    let normalized = file.text.replace("\r\n", "\n").replace('\r', "\n");
    let mut lines: Vec<&str> = normalized.split('\n').collect();
    if lines.last() == Some(&"") {
        lines.pop();
    }
    let total = lines.len();
    let start = bounded_usize(start_line_arg, 1, 1, total + 1);
    let limit = bounded_usize(max_lines_arg, 150, 1, 500);
    let mut result = String::new();
    let mut end = start - 1;
    let mut long_line = false;
    for line in lines.iter().skip(start - 1).take(limit) {
        let numbered = format!("{}: {line}", end + 1);
        if !result.is_empty() && utf16_len(&result) + utf16_len(&numbered) > 14000 {
            break;
        }
        result.push_str(&truncate_tool_output(&numbered, 14000));
        result.push('\n');
        long_line |= utf16_len(&numbered) > 14000;
        end += 1;
    }

    let mut map = Map::new();
    map.insert("session_id".into(), Value::String(sid.to_owned()));
    map.insert("path".into(), Value::String(path.to_owned()));
    map.insert("sha256".into(), Value::String(file.sha256.clone()));
    map.insert("sizeBytes".into(), json!(file.size_bytes));
    map.insert(
        "modifiedUnix".into(),
        file.modified_unix.map_or(Value::Null, |m| json!(m)),
    );
    map.insert("usedSudo".into(), json!(file.used_sudo));
    map.insert("totalLines".into(), json!(total));
    map.insert("startLine".into(), json!(start));
    map.insert("endLine".into(), json!(end));
    if end < total {
        map.insert("nextStartLine".into(), json!(end + 1));
    }
    map.insert("lineTruncated".into(), json!(long_line));
    map.insert("content".into(), Value::String(scrub_agent_output(&result)));
    Value::Object(map)
}

fn remote_code_denied(data: &Value) -> bool {
    let blocked = |code: &Value| {
        matches!(
            code.as_str(),
            Some(
                "disabled_or_disconnected"
                    | "invalid_or_protected_path"
                    | "invalid_or_protected_root"
                    | "invalid_command_or_credentials"
                    | "sensitive"
            )
        )
    };
    if data["error"] != "some_files_unavailable" {
        return blocked(&data["error"]);
    }
    let Some(files) = data["files"].as_array() else {
        return false;
    };
    // A genuine error in any item takes precedence over a policy denial.
    let mut denied = false;
    for file in files {
        if !file.is_object() {
            return false;
        }
        if let Some(code) = file.get("error") {
            if !blocked(code) {
                return false;
            }
            denied = true;
        }
    }
    denied
}

fn map_remote_file_err(err: &anyhow::Error) -> &'static str {
    match err.to_string().lines().next().unwrap_or("") {
        "FILE_CONFLICT" => "conflict",
        "FILE_NOT_FOUND" => "notFound",
        "SUDO_PASSWORD_REQUIRED" => "sudoPasswordRequired",
        "INVALID_TARGET" => "invalidTarget",
        "INVALID_ENCODING" => "invalidEncoding",
        "SENSITIVE_FILE" => "sensitive",
        "FILE_TOO_LARGE" => "tooLarge",
        "REMOTE_FILE_OUTCOME_UNKNOWN" => "outcomeUnknown",
        _ => "failed",
    }
}

fn file_error_result(
    err: &anyhow::Error,
    path: &str,
) -> (McpToolResult, Option<String>, Option<&'static str>) {
    let code = map_remote_file_err(err);
    let mut map = Map::new();
    map.insert("error".into(), Value::String(code.into()));
    map.insert("path".into(), Value::String(path.to_owned()));
    if code == "sudoPasswordRequired" {
        map.insert(
            "note".into(),
            Value::String("This account needs interactive sudo. Ask the user to perform the step in their SSH terminal; never ask them to send a password.".into()),
        );
    } else if code == "conflict" || code == "outcomeUnknown" {
        map.insert(
            "note".into(),
            Value::String(
                "Read the current file and inspect any backups before proposing another change."
                    .into(),
            ),
        );
    }
    (
        McpToolResult {
            text: Value::Object(map).to_string(),
            is_error: true,
            structured_content: None,
        },
        Some(format!("{code}: {path}")),
        (code == "sensitive").then_some("denied"),
    )
}

fn tool_err(msg: String) -> (McpToolResult, Option<String>, Option<&'static str>) {
    (
        McpToolResult {
            text: msg,
            is_error: true,
            structured_content: None,
        },
        None,
        None,
    )
}

fn tool_timeout() -> (McpToolResult, Option<String>, Option<&'static str>) {
    (
        McpToolResult {
            text: "Operation timed out. Check connection and remote state before retrying.".into(),
            is_error: true,
            structured_content: None,
        },
        Some("timeout".into()),
        None,
    )
}

fn invalid_edit_params() -> (McpToolResult, Option<String>, Option<&'static str>) {
    (
        McpToolResult {
            text: "Invalid edit parameters. Supply an absolute path, purpose, either content or exact edits, and only a supported validation_command. Nothing written.".into(),
            is_error: true,
            structured_content: None,
        },
        Some("invalid edit params".into()),
        None,
    )
}

fn invalid_edit_entry() -> (McpToolResult, Option<String>, Option<&'static str>) {
    (
        McpToolResult {
            text: "Every edit needs exact oldText and newText strings. Nothing written.".into(),
            is_error: true,
            structured_content: None,
        },
        Some("invalid edit entry".into()),
        None,
    )
}

fn invalid_rollback_params() -> (McpToolResult, Option<String>, Option<&'static str>) {
    (
        McpToolResult {
            text: "Invalid rollback parameters. Supply absolute path, current_sha256, and optional absolute backup_path/backup_sha256.".into(),
            is_error: true,
            structured_content: None,
        },
        Some("invalid rollback params".into()),
        None,
    )
}

fn format_unix_iso8601(secs: u64) -> String {
    let days = (secs / 86400) as i64;
    let rem = secs % 86400;
    let hour = rem / 3600;
    let min = (rem % 3600) / 60;
    let sec = rem % 60;

    // Howard Hinnant's civil_from_days
    let z = days + 719_468;
    let era = if z >= 0 { z } else { z - 146_096 } / 146_097;
    let doe = (z - era * 146_097) as u64;
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146_096) / 365;
    let y = (yoe as i64) + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let day = doy - (153 * mp + 2) / 5 + 1;
    let month = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = y + if month <= 2 { 1 } else { 0 };
    format!("{year:04}-{month:02}-{day:02}T{hour:02}:{min:02}:{sec:02}.000Z")
}

#[cfg(test)]
mod catalog_bench;

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::HashSet;
    use tokio::sync::oneshot;

    #[tokio::test]
    async fn cached_host_catalog_tracks_snapshots_trust_sessions_and_credential_presence() {
        use crate::daemon::state::{DaemonSnapshot, SyncedKnownHost};
        let (tx, _rx) = oneshot::channel();
        let hub = DaemonHub::new(tx);
        let manager = &hub.ops_mcp;
        let snapshot = |name: &str| DaemonSnapshot {
            hosts: vec![SyncedHost {
                id: "h".into(),
                name: name.into(),
                hostname: "host.test".into(),
                port: 22,
                service_type: "ssh".into(),
                gateway_type: "ssh".into(),
                ..Default::default()
            }],
            ..Default::default()
        };
        hub.state.write().await.apply_snapshot(snapshot("old"));
        let first = manager.host_summaries(None, false).await;
        assert_eq!(first.0, 1);
        assert_eq!(manager.host_summaries(Some("  "), false).await, first);
        assert_eq!(manager.host_summaries(Some("no-match"), false).await.0, 0);
        assert_eq!(manager.host_summaries(None, false).await, first);
        {
            let mut state = hub.state.write().await;
            state.record_known_host(SyncedKnownHost {
                protocol: "ssh".into(),
                hostname: "host.test".into(),
                port: 22,
                key_type: "ssh-ed25519".into(),
                fingerprint: "private-fp".into(),
            });
        }
        let read = async || {
            let (_, text) = manager.host_summaries(None, false).await;
            assert!(!text.contains("private-"));
            serde_json::from_str::<Value>(&text).unwrap()["hosts"][0].clone()
        };
        assert_eq!(read().await["hostKeyTrusted"], true);
        hub.state
            .write()
            .await
            .secrets
            .apply_updates(HashMap::from([(
                "sec-host-h".into(),
                Some("private-secret".into()),
            )]));
        assert_eq!(read().await["hasSavedCredentials"], true);
        hub.state.write().await.ui_sessions.push(SyncedUiSession {
            id: "s".into(),
            host_id: Some("h".into()),
            kind: "terminal".into(),
            phase: "ready".into(),
            supports_ops: true,
            ..Default::default()
        });
        assert_eq!(read().await["connectedSessionIds"], json!(["s"]));
        hub.state.write().await.ui_sessions[0].phase = "closed".into();
        assert_eq!(read().await["connectedSessionIds"], json!([]));
        hub.state
            .write()
            .await
            .secrets
            .apply_updates(HashMap::from([("sec-host-h".into(), None)]));
        assert_eq!(read().await["hasSavedCredentials"], false);
        assert!(hub.state.write().await.remove_known_host_if_matches(
            "ssh",
            "host.test",
            22,
            "ssh-ed25519",
            "private-fp",
        ));
        assert_eq!(read().await["hostKeyTrusted"], false);
        hub.state.write().await.apply_snapshot(snapshot("new"));
        assert_eq!(read().await["name"], "new");
    }

    #[tokio::test]
    async fn encoded_catalog_reuses_only_identical_public_results() {
        use crate::daemon::state::DaemonSnapshot;
        let (tx, _rx) = oneshot::channel();
        let hub = DaemonHub::new(tx);
        let manager = &hub.ops_mcp;
        let client = manager.connect_mcp().unwrap();
        let hosts = (0..512)
            .map(|i| SyncedHost {
                id: format!("host-{i}"),
                name: format!("测试 \"{i}\""),
                hostname: "host.test".into(),
                service_type: "ssh".into(),
                gateway_type: "ssh".into(),
                note: "private-note".into(),
                ..Default::default()
            })
            .collect();
        hub.state.write().await.apply_snapshot(DaemonSnapshot {
            hosts,
            ..Default::default()
        });
        let (_, text) = manager.host_summaries(None, false).await;
        let result = json!({"content":[{"type":"text","text":text}]});
        let encode = |r: &Value| client.delegate.encoded_result(r);
        let first = encode(&result).unwrap();
        assert!(!first.get().contains("private-note"));
        assert_eq!(serde_json::from_str::<Value>(first.get()).unwrap(), result);
        assert!(Arc::ptr_eq(&first, &encode(&result).unwrap()));
        let mut other_tool = result.clone();
        other_tool["structuredContent"] = json!({"path": "unrelated"});
        assert!(encode(&other_tool).is_none());
        let resource = json!({"contents":[{"uri":"pagashell://hosts","mimeType":"application/json","text":text}]});
        let other = encode(&resource).unwrap();
        assert_eq!(
            serde_json::from_str::<Value>(other.get()).unwrap(),
            resource
        );
        assert!(!Arc::ptr_eq(&first, &other));
        hub.state
            .write()
            .await
            .apply_snapshot(DaemonSnapshot::default());
        assert_eq!(manager.host_summaries(None, false).await.0, 0);
        assert!(encode(&result).is_none());
    }

    #[tokio::test]
    async fn lists_tools_respects_read_only_and_remote_code_and_records_audits() {
        let (tx, _rx) = oneshot::channel();
        let hub = DaemonHub::new(tx);
        {
            let mut state = hub.state.write().await;
            state.hosts.insert(
                "h1".into(),
                SyncedHost {
                    id: "h1".into(),
                    name: "prod-api".into(),
                    hostname: "10.0.0.5".into(),
                    port: 22,
                    username: "deploy".into(),
                    service_type: "ssh".into(),
                    gateway_type: "ssh".into(),
                    note: "secret note must never leak".into(),
                    tags: vec!["api".into()],
                    has_saved_credentials: Some(true),
                    ..SyncedHost::default()
                },
            );
            state.record_known_host(crate::daemon::state::SyncedKnownHost {
                protocol: "ssh".into(),
                hostname: " 10.0.0.5 ".into(),
                port: 22,
                key_type: "ssh-ed25519".into(),
                fingerprint: "private-fingerprint".into(),
            });
            state.ui_sessions.push(SyncedUiSession {
                id: "s1".into(),
                title: "prod-api".into(),
                kind: "terminal".into(),
                phase: "ready".into(),
                host_id: Some("h1".into()),
                hostname: "10.0.0.5".into(),
                port: 22,
                username: "deploy".into(),
                protocol: "ssh".into(),
                supports_ops: true,
                supports_exec: true,
                supports_file_ops: true,
                ..SyncedUiSession::default()
            });
        }

        let mgr = hub.ops_mcp.clone();
        let snap = mgr.set_access_mode("readOnly".into()).await;
        assert_eq!(snap["transport"], "stdio");

        let delegate = OpsMcpDelegate {
            manager: mgr.clone(),
        };
        let ro_names: HashSet<String> = delegate.list_tools().into_iter().map(|t| t.name).collect();
        assert_eq!(ro_names.len(), 14);
        assert!(ro_names.contains("open_service"));
        assert!(!ro_names.contains("edit_remote_file"));
        assert!(!ro_names.contains("read_remote_code"));

        mgr.set_remote_code_enabled(true).await;
        let ro_rc_names: HashSet<String> =
            delegate.list_tools().into_iter().map(|t| t.name).collect();
        assert!(ro_rc_names.contains("read_remote_code"));
        assert!(!ro_rc_names.contains("replace_remote_code"));

        mgr.set_access_mode("fullAccess".into()).await;
        let full_names: HashSet<String> =
            delegate.list_tools().into_iter().map(|t| t.name).collect();
        assert_eq!(full_names.len(), 22);

        // Verify list_hosts never leaks note/secrets
        let res = delegate
            .call_tool("list_hosts".into(), json!({}), None)
            .await;
        assert!(!res.is_error);
        assert!(!res.text.contains("secret note"));
        assert!(res.text.contains("prod-api"));
        assert!(!res.text.contains("private-fingerprint"));
        let (_, filtered) = mgr.host_summaries(Some("  DEPLOY  "), false).await;
        assert_eq!(filtered, res.text);
        let catalog: Value = serde_json::from_str(&filtered).unwrap();
        assert_eq!(catalog["hosts"][0]["host_id"], "h1");
        assert_eq!(catalog["hosts"][0]["connectedSessionIds"], json!(["s1"]));
        assert_eq!(catalog["hosts"][0]["hostKeyTrusted"], true);
        assert_eq!(catalog["hosts"][0]["hasSavedCredentials"], true);
        assert_eq!(
            mgr.host_summaries(Some("unknown"), false).await,
            (0, r#"{"hosts":[]}"#.into())
        );

        // Verify list_sessions returns UI session
        let res = delegate
            .call_tool("list_sessions".into(), json!({}), None)
            .await;
        assert!(!res.is_error);
        assert!(res.text.contains("\"session_id\":\"s1\""));

        // Verify read_skill + resource + prompt
        let skill = delegate
            .call_tool("read_skill".into(), json!({ "id": "ssh" }), None)
            .await;
        assert!(!skill.is_error);
        assert!(delegate
            .read_resource("pagashell://hosts".into())
            .await
            .is_some());
        assert!(delegate
            .get_prompt("ops_ssh".into(), HashMap::new())
            .await
            .is_some());

        // ReadOnly blocks edit_remote_file
        mgr.set_access_mode("readOnly".into()).await;
        let denied = delegate
            .call_tool(
                "edit_remote_file".into(),
                json!({ "path": "/etc/test", "purpose": "p", "content": "a" }),
                None,
            )
            .await;
        assert!(denied.is_error);

        let snap2 = mgr.status_snapshot().await;
        assert_eq!(snap2["auditLogs"].as_array().unwrap().len(), 4);
        assert_eq!(snap2["auditLogs"][0]["status"], "denied");

        // forward_to_ui injects resolved UI session_id even when caller omits it on remote code tools.
        let (fwd, denied) = mgr
            .forward_to_ui(
                "read_remote_code",
                json!({ "path": "Cargo.toml" }),
                Some("s1".into()),
                None,
            )
            .await;
        assert!(fwd.is_error);
        assert!(!denied);

        mgr.shutdown().await;
    }

    #[tokio::test]
    async fn headless_policy_blocks_are_distinct_from_tool_failures() {
        let (tx, _rx) = oneshot::channel();
        let hub = DaemonHub::new(tx);
        let mgr = &hub.ops_mcp;
        let cancel = CancellationToken::new();
        let args = json!({"command": "systemctl restart mysql"});
        let (res, _, status) = mgr
            .daemon_exec_ssh_command(args.as_object().unwrap(), "test", u32::MAX, &cancel)
            .await;
        assert!(res.is_error);
        assert_eq!(status, Some("denied"));

        let args = json!({"path": "/repo/.env"});
        let data = execute_remote_code_tool(
            "read_remote_code",
            args.as_object().unwrap(),
            "test",
            u32::MAX,
            &mgr.code_cache,
            &cancel,
        )
        .await;
        assert_eq!(data["error"], "invalid_or_protected_path");
        assert!(remote_code_denied(&Value::Object(data)));
        for (err, expected) in [
            ("SENSITIVE_FILE", Some("denied")),
            ("FILE_CONFLICT", None),
            ("FILE_NOT_FOUND", None),
        ] {
            let (res, _, status) = file_error_result(&anyhow::anyhow!(err), "/repo/test");
            assert!(res.is_error);
            assert_eq!(status, expected);
        }
    }

    #[test]
    fn remote_code_denials_require_explicit_codes_without_other_failures() {
        for code in [
            "disabled_or_disconnected",
            "invalid_or_protected_root",
            "invalid_command_or_credentials",
            "sensitive",
        ] {
            assert!(remote_code_denied(&json!({"error": code})));
        }
        for code in [
            "timeout",
            "invalid_arguments",
            "conflict",
            "operation_failed",
            "some_files_unavailable",
        ] {
            assert!(!remote_code_denied(&json!({"error": code})));
        }
        let mut batch = json!({"error":"some_files_unavailable", "files":[{"error":"sensitive"}, {"path":"/repo/test"}]});
        assert!(remote_code_denied(&batch));
        batch["files"][1]["error"] = json!("notFound");
        assert!(!remote_code_denied(&batch));
    }

    #[tokio::test]
    async fn forward_to_ui_preserves_session_id_and_audits_each_outcome_once() {
        use crate::daemon::ipc_client::IpcClient;
        use crate::daemon::protocol::{ClientRole, IpcMessage};

        let (tx, _shutdown) = oneshot::channel();
        let hub = DaemonHub::new(tx);

        let (ui, mut rx_ui) = IpcClient::connect_local(&hub, ClientRole::Ui)
            .await
            .unwrap();
        ui.request("ui.attach", json!({})).await.unwrap();

        let mgr = hub.ops_mcp.clone();
        mgr.set_remote_code_enabled(true).await;
        hub.state.write().await.ui_sessions.push(SyncedUiSession {
            id: "s-ui-1".into(),
            kind: "terminal".into(),
            phase: "ready".into(),
            supports_ops: true,
            ..Default::default()
        });
        for (index, (tool, reply, expected)) in [
            ("read_remote_code", json!({"text":"ok","isError":false}), "success"),
            ("exec_ssh_command", json!({"text":"blocked","isError":true,"auditStatus":"denied"}), "denied"),
            ("read_remote_code", json!({"text":"blocked","isError":true,"auditStatus":"denied","structuredContent":{"error":"sensitive"}}), "denied"),
            ("exec_ssh_command", json!({"text":"permission denied","isError":true}), "error"),
            ("read_remote_code", json!({"text":"timeout","isError":true,"auditStatus":"success"}), "error"),
        ].into_iter().enumerate() {
            let call_task = tokio::spawn({
                let mgr = mgr.clone();
                async move {
                    let args = if tool == "exec_ssh_command" {
                        json!({"command":"systemctl restart mysql"})
                    } else {
                        json!({"path":"/repo/Cargo.toml"})
                    };
                    mgr.call_tool_inner(tool.into(), args, None).await
                }
            });
            let (cb_id, cb_params) = tokio::time::timeout(Duration::from_secs(2), async {
                loop {
                    match rx_ui.recv().await {
                        Some(IpcMessage::Callback { id, params, .. }) => break (id, params),
                        Some(_) => continue,
                        None => panic!("ui disconnected"),
                    }
                }
            })
            .await
            .unwrap();
            assert_eq!(cb_params["tool"], tool);
            assert_eq!(cb_params["arguments"]["session_id"], "s-ui-1");
            ui.reply_callback(cb_id, Some(reply.clone()), None).await.unwrap();
            let res = call_task.await.unwrap();
            assert_eq!(res.text, reply["text"]);
            assert_eq!(res.is_error, reply["isError"]);
            assert_eq!(res.structured_content.as_ref(), reply.get("structuredContent"));
            let snapshot = mgr.status_snapshot().await;
            assert_eq!(snapshot["auditLogs"].as_array().unwrap().len(), index + 1);
            assert_eq!(snapshot["auditLogs"][0]["status"], expected);
        }

        let _ = ui.request("daemon.shutdown", json!({})).await;
    }

    #[tokio::test]
    async fn list_hosts_include_all_and_open_service_ui_forwarding() {
        use crate::daemon::ipc_client::IpcClient;
        use crate::daemon::protocol::{ClientRole, IpcMessage};

        let (tx, _shutdown) = oneshot::channel();
        let hub = DaemonHub::new(tx);
        {
            let mut state = hub.state.write().await;
            state.hosts.insert(
                "ssh-1".into(),
                SyncedHost {
                    id: "ssh-1".into(),
                    name: "api-ssh".into(),
                    hostname: "10.0.0.1".into(),
                    port: 22,
                    username: "root".into(),
                    service_type: "ssh".into(),
                    gateway_type: "ssh".into(),
                    note: "secret-note".into(),
                    ..Default::default()
                },
            );
            state.hosts.insert(
                "rdp-1".into(),
                SyncedHost {
                    id: "rdp-1".into(),
                    name: "win-rdp".into(),
                    hostname: "10.0.0.2".into(),
                    port: 3389,
                    username: "admin".into(),
                    service_type: "rdp".into(),
                    gateway_type: "ssh".into(),
                    ..Default::default()
                },
            );
            state.hosts.insert(
                "telnet-1".into(),
                SyncedHost {
                    id: "telnet-1".into(),
                    name: "switch-telnet".into(),
                    hostname: "10.0.0.3".into(),
                    port: 23,
                    service_type: "telnet".into(),
                    gateway_type: "ssh".into(),
                    ..Default::default()
                },
            );
            state.record_known_host(crate::daemon::state::SyncedKnownHost {
                protocol: "rdp".into(),
                hostname: "10.0.0.2".into(),
                port: 3389,
                key_type: "x509".into(),
                fingerprint: "rdp-fp".into(),
            });
            state.ui_sessions.push(SyncedUiSession {
                id: "s-rdp".into(),
                title: "win-rdp".into(),
                kind: "remoteDesktop".into(),
                phase: "ready".into(),
                host_id: Some("rdp-1".into()),
                ..Default::default()
            });
        }

        let mgr = hub.ops_mcp.clone();
        let (ssh_count, ssh_text) = mgr.host_summaries(None, false).await;
        assert_eq!(ssh_count, 1);
        assert!(!ssh_text.contains("win-rdp"));

        let (all_count, all_text) = mgr.host_summaries(None, true).await;
        assert_eq!(all_count, 3);
        assert!(!all_text.contains("secret-note"));
        assert!(!all_text.contains("rdp-fp"));
        let all_json: Value = serde_json::from_str(&all_text).unwrap();
        let hosts = all_json["hosts"].as_array().unwrap();
        let rdp = hosts.iter().find(|h| h["host_id"] == "rdp-1").unwrap();
        assert_eq!(rdp["protocol"], "rdp");
        assert_eq!(rdp["supportsOps"], false);
        assert_eq!(rdp["hostKeyTrusted"], true);
        assert_eq!(rdp["connectedSessionIds"], json!(["s-rdp"]));
        let telnet = hosts.iter().find(|h| h["host_id"] == "telnet-1").unwrap();
        assert_eq!(telnet["protocol"], "telnet");
        assert_eq!(telnet["hasSavedCredentials"], true);

        let detached = mgr
            .call_tool_inner("open_service".into(), json!({"host_id": "rdp-1"}), None)
            .await;
        assert!(detached.is_error);
        assert!(detached.text.contains("desktop UI is not open"));

        let (ui, mut rx_ui) = IpcClient::connect_local(&hub, ClientRole::Ui)
            .await
            .unwrap();
        ui.request("ui.attach", json!({})).await.unwrap();
        let call_task = tokio::spawn({
            let mgr = mgr.clone();
            async move {
                mgr.call_tool_inner("open_service".into(), json!({"host_id": "rdp-1"}), None)
                    .await
            }
        });
        let (cb_id, cb_params) = tokio::time::timeout(Duration::from_secs(2), async {
            loop {
                match rx_ui.recv().await {
                    Some(IpcMessage::Callback { id, params, .. }) => break (id, params),
                    Some(_) => continue,
                    None => panic!("ui disconnected"),
                }
            }
        })
        .await
        .unwrap();
        assert_eq!(cb_params["tool"], "open_service");
        assert_eq!(cb_params["arguments"]["host_id"], "rdp-1");
        let reply = json!({"text": r#"{"opened":true,"ready":true,"session_id":"s-rdp"}"#, "isError": false});
        ui.reply_callback(cb_id, Some(reply), None).await.unwrap();
        let res = call_task.await.unwrap();
        assert!(!res.is_error);
        assert!(res.text.contains("s-rdp"));
        let _ = ui.request("daemon.shutdown", json!({})).await;
    }
}
