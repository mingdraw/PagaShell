//! Multi-hop SSH and Page connector shared by daemon background services.
use std::{collections::HashSet, sync::Arc};

use anyhow::Result;
use futures_util::future::BoxFuture;
use serde::Deserialize;
use tokio_util::sync::CancellationToken;
use zeroize::Zeroizing;

use super::state::{DaemonState, SyncedHost, SyncedKnownHost};
use crate::api::page::PageGateway;
use crate::api::ssh::{
    ssh_authenticate, ssh_authenticate_agent, ssh_authenticate_private_key, ssh_disconnect,
    ssh_handshake, ssh_handshake_addresses, ssh_handshake_via_gateway, ssh_handshake_via_page,
    SshHandshake,
};

const MAX_GATEWAY_HOPS: usize = 5;

#[derive(Clone)]
pub(crate) enum ConnectAuth {
    Password {
        password: Zeroizing<String>,
    },
    PrivateKey {
        private_key: Zeroizing<String>,
        passphrase: Option<Zeroizing<String>>,
    },
    Agent {
        endpoint: Option<String>,
        key_fingerprint: Option<String>,
    },
}

#[derive(Clone)]
pub(crate) struct ConnectEndpointSpec {
    pub host_id: String,
    pub hostname: String,
    pub port: u16,
    pub username: String,
    pub gateway_type: String,
    pub auth: Option<ConnectAuth>,
    pub page_gateway: Option<PageGateway>,
}

#[derive(Clone)]
pub(crate) struct ConnectChainRequest {
    pub target: ConnectEndpointSpec,
    pub gateway_chain: Vec<ConnectEndpointSpec>,
    pub direct_addresses: Vec<String>,
    pub trusted_hosts: Vec<SyncedKnownHost>,
}

impl ConnectChainRequest {
    fn from_endpoints(
        state: &DaemonState,
        target: ConnectEndpointSpec,
        gateway_chain: Vec<ConnectEndpointSpec>,
    ) -> Self {
        // Pin the keys used by this attempt before releasing the state lock.
        // Unrelated endpoints need not follow every connection through retries.
        let trusted_hosts = gateway_chain
            .iter()
            .chain(std::iter::once(&target))
            .filter_map(|ep| state.find_known_host("ssh", &ep.hostname, ep.port))
            .cloned()
            .collect();
        Self {
            target,
            gateway_chain,
            direct_addresses: Vec::new(),
            trusted_hosts,
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct HostKeyReviewPrompt {
    pub host_id: String,
    pub hostname: String,
    pub port: u16,
    pub key_type: String,
    pub fingerprint: String,
}

pub(crate) type HostKeyConfirmFn =
    Arc<dyn Fn(HostKeyReviewPrompt) -> BoxFuture<'static, Result<bool>> + Send + Sync>;

pub(crate) enum HostKeyPolicy {
    StrictTrustedOnly,
    Interactive(HostKeyConfirmFn),
}

#[derive(Clone, Debug)]
pub(crate) enum ConnectError {
    HostKeyUntrusted(Box<HostKeyReviewPrompt>),
    HostKeyChanged {
        prompt: Box<HostKeyReviewPrompt>,
        expected_key_type: String,
        expected_fingerprint: String,
    },
    Other {
        code: &'static str,
        message: String,
    },
}

impl ConnectError {
    pub(crate) fn other(code: &'static str, message: impl Into<String>) -> Self {
        Self::Other {
            code,
            message: message.into(),
        }
    }

    pub(crate) fn code(&self) -> &'static str {
        match self {
            Self::HostKeyUntrusted(_) => "ssh_host_key_untrusted",
            Self::HostKeyChanged { .. } => "ssh_host_key_changed",
            Self::Other { code, .. } => code,
        }
    }

    pub(crate) fn message(&self) -> String {
        match self {
            Self::HostKeyUntrusted(p) => {
                format!(
                    "主机 {}:{} 指纹未受信任 ({})",
                    p.hostname, p.port, p.fingerprint
                )
            }
            Self::HostKeyChanged { prompt, .. } => {
                format!("主机 {}:{} 指纹已变更", prompt.hostname, prompt.port)
            }
            Self::Other { message, .. } => message.clone(),
        }
    }
}

#[derive(Debug)]
pub(crate) struct ConnectedChain {
    pub session_id: u32,
    pub newly_trusted: Vec<SyncedKnownHost>,
}

// The caller may drop the connect future while waiting for an agent or a
// host-key decision. Disconnect any hops not yet handed off to the target.
#[derive(Default)]
struct PendingSessions(Vec<u32>);

impl Drop for PendingSessions {
    fn drop(&mut self) {
        if !self.0.is_empty() {
            tokio::spawn(cleanup_sessions(std::mem::take(&mut self.0)));
        }
    }
}

pub(crate) async fn connect_chain(
    request: ConnectChainRequest,
    policy: HostKeyPolicy,
    cancel: &CancellationToken,
) -> std::result::Result<ConnectedChain, ConnectError> {
    validate_chain(&request)?;

    let mut pending = PendingSessions::default();
    let mut newly_trusted: Vec<SyncedKnownHost> = Vec::new();

    let result = connect_chain_inner(
        &request,
        &policy,
        cancel,
        &mut pending.0,
        &mut newly_trusted,
    )
    .await;

    if let Err(err) = result {
        // Cleanup continues even if this request is cancelled in the meantime.
        let _ = tokio::spawn(cleanup_sessions(std::mem::take(&mut pending.0))).await;
        return Err(err);
    }
    let session_id = result.unwrap();
    if cancel.is_cancelled() {
        let _ = ssh_disconnect(session_id).await;
        return Err(ConnectError::other("cancelled", "连接已取消"));
    }
    Ok(ConnectedChain {
        session_id,
        newly_trusted,
    })
}

fn validate_chain(request: &ConnectChainRequest) -> std::result::Result<(), ConnectError> {
    if request.gateway_chain.len() > MAX_GATEWAY_HOPS {
        return Err(ConnectError::other(
            "ssh_gateway_unavailable",
            "网关跳数不能超过 5 级",
        ));
    }
    let mut seen = HashSet::new();
    seen.insert(request.target.host_id.as_str());
    for (idx, hop) in request.gateway_chain.iter().enumerate() {
        if !seen.insert(hop.host_id.as_str()) {
            return Err(ConnectError::other(
                "ssh_gateway_unavailable",
                "网关链路存在循环依赖",
            ));
        }
        if hop.gateway_type == "page" {
            if idx != 0 || hop.page_gateway.is_none() {
                return Err(ConnectError::other(
                    "ssh_gateway_unavailable",
                    "Page 网关只能作为最外层跳板",
                ));
            }
        } else if hop.auth.is_none() {
            return Err(ConnectError::other(
                "ssh_credentials_unavailable",
                "缺少网关认证凭据",
            ));
        }
    }
    if request.target.auth.is_none() {
        return Err(ConnectError::other(
            "ssh_credentials_unavailable",
            "缺少目标主机认证凭据",
        ));
    }
    Ok(())
}

async fn connect_chain_inner(
    request: &ConnectChainRequest,
    policy: &HostKeyPolicy,
    cancel: &CancellationToken,
    owned_ids: &mut Vec<u32>,
    newly_trusted: &mut Vec<SyncedKnownHost>,
) -> std::result::Result<u32, ConnectError> {
    let mut prev_ssh_id: Option<u32> = None;
    let mut pending_page: Option<PageGateway> = None;

    for hop in &request.gateway_chain {
        if hop.gateway_type == "page" {
            pending_page = hop.page_gateway.clone();
            continue;
        }
        let session_id = connect_single_endpoint(
            hop,
            prev_ssh_id,
            pending_page.take(),
            if prev_ssh_id.is_none() {
                &request.direct_addresses
            } else {
                &[]
            },
            &request.trusted_hosts,
            policy,
            cancel,
            owned_ids,
            newly_trusted,
        )
        .await?;
        prev_ssh_id = Some(session_id);
    }

    let direct_for_target = if prev_ssh_id.is_none() && pending_page.is_none() {
        request.direct_addresses.as_slice()
    } else {
        &[]
    };
    let final_id = connect_single_endpoint(
        &request.target,
        prev_ssh_id,
        pending_page,
        direct_for_target,
        &request.trusted_hosts,
        policy,
        cancel,
        owned_ids,
        newly_trusted,
    )
    .await?;

    // Target SSH session now owns all upstream gateway sessions in SESSIONS.
    owned_ids.clear();
    Ok(final_id)
}

#[allow(clippy::too_many_arguments)]
async fn connect_single_endpoint(
    endpoint: &ConnectEndpointSpec,
    gateway_id: Option<u32>,
    page_gateway: Option<PageGateway>,
    direct_addresses: &[String],
    trusted_hosts: &[SyncedKnownHost],
    policy: &HostKeyPolicy,
    cancel: &CancellationToken,
    owned_ids: &mut Vec<u32>,
    newly_trusted: &mut Vec<SyncedKnownHost>,
) -> std::result::Result<u32, ConnectError> {
    if cancel.is_cancelled() {
        return Err(ConnectError::other("cancelled", "连接已取消"));
    }

    let handshake = tokio::select! {
        _ = cancel.cancelled() => {
            return Err(ConnectError::other("cancelled", "连接已取消"));
        }
        res = perform_handshake(endpoint, gateway_id, page_gateway, direct_addresses) => res?,
    };
    owned_ids.push(handshake.session_id);

    verify_endpoint_key(
        endpoint,
        &handshake,
        trusted_hosts,
        policy,
        cancel,
        newly_trusted,
    )
    .await?;

    let auth = endpoint
        .auth
        .as_ref()
        .ok_or_else(|| ConnectError::other("ssh_credentials_unavailable", "缺少认证凭据"))?;

    let session_id = tokio::select! {
        _ = cancel.cancelled() => {
            return Err(ConnectError::other("cancelled", "连接已取消"));
        }
        res = perform_auth(handshake.session_id, &handshake.fingerprint, &endpoint.username, auth) => {
            res.map_err(|e| ConnectError::other("ssh_connect_failed", first_line(&e)))?
        }
    };

    Ok(session_id)
}

async fn perform_handshake(
    endpoint: &ConnectEndpointSpec,
    gateway_id: Option<u32>,
    page_gateway: Option<PageGateway>,
    direct_addresses: &[String],
) -> std::result::Result<SshHandshake, ConnectError> {
    if let Some(page) = page_gateway {
        return ssh_handshake_via_page(endpoint.hostname.clone(), endpoint.port, page)
            .await
            .map_err(|e| ConnectError::other("ssh_connect_failed", first_line(&e)));
    }
    if let Some(id) = gateway_id {
        return ssh_handshake_via_gateway(endpoint.hostname.clone(), endpoint.port, id)
            .await
            .map_err(|e| ConnectError::other("ssh_connect_failed", first_line(&e)));
    }
    if direct_addresses.is_empty() {
        return ssh_handshake(endpoint.hostname.clone(), endpoint.port)
            .await
            .map_err(|e| ConnectError::other("ssh_connect_failed", first_line(&e)));
    }
    let parsed: Vec<std::net::SocketAddr> = direct_addresses
        .iter()
        .filter_map(|raw| {
            raw.parse::<std::net::IpAddr>()
                .ok()
                .map(|ip| std::net::SocketAddr::new(ip, endpoint.port))
        })
        .collect();
    if !parsed.is_empty() {
        return ssh_handshake_addresses(endpoint.hostname.clone(), &parsed, endpoint.port)
            .await
            .map_err(|e| ConnectError::other("ssh_connect_failed", first_line(&e)));
    }
    let mut last_err = None;
    for addr in direct_addresses {
        match ssh_handshake(addr.to_owned(), endpoint.port).await {
            Ok(h) => return Ok(h),
            Err(err) => last_err = Some(err),
        }
    }
    Err(ConnectError::other(
        "ssh_connect_failed",
        last_err
            .map(|e| first_line(&e))
            .unwrap_or_else(|| "无法连接 SSH 服务".into()),
    ))
}

async fn verify_endpoint_key(
    endpoint: &ConnectEndpointSpec,
    handshake: &SshHandshake,
    trusted_hosts: &[SyncedKnownHost],
    policy: &HostKeyPolicy,
    cancel: &CancellationToken,
    newly_trusted: &mut Vec<SyncedKnownHost>,
) -> std::result::Result<(), ConnectError> {
    let existing = trusted_hosts
        .iter()
        .chain(newly_trusted.iter())
        .find(|item| {
            item.protocol == "ssh"
                && item.port == endpoint.port
                && item
                    .hostname
                    .trim()
                    .eq_ignore_ascii_case(endpoint.hostname.trim())
        });

    let prompt = HostKeyReviewPrompt {
        host_id: endpoint.host_id.clone(),
        hostname: endpoint.hostname.clone(),
        port: endpoint.port,
        key_type: handshake.key_type.clone(),
        fingerprint: handshake.fingerprint.clone(),
    };

    if let Some(trusted) = existing {
        if trusted.fingerprint == handshake.fingerprint {
            return Ok(());
        }
        return Err(ConnectError::HostKeyChanged {
            prompt: Box::new(prompt),
            expected_key_type: trusted.key_type.clone(),
            expected_fingerprint: trusted.fingerprint.clone(),
        });
    }

    match policy {
        HostKeyPolicy::StrictTrustedOnly => Err(ConnectError::HostKeyUntrusted(Box::new(prompt))),
        HostKeyPolicy::Interactive(confirm) => {
            let approved = tokio::select! {
                _ = cancel.cancelled() => return Err(ConnectError::other("cancelled", "连接已取消")),
                res = confirm(prompt.clone()) => res.map_err(|e| ConnectError::other("ssh_host_key_untrusted", first_line(&e)))?,
            };
            if !approved {
                return Err(ConnectError::HostKeyUntrusted(Box::new(prompt)));
            }
            newly_trusted.push(SyncedKnownHost {
                protocol: "ssh".into(),
                hostname: endpoint.hostname.clone(),
                port: endpoint.port,
                key_type: handshake.key_type.clone(),
                fingerprint: handshake.fingerprint.clone(),
            });
            Ok(())
        }
    }
}

async fn perform_auth(
    session_id: u32,
    expected_fingerprint: &str,
    username: &str,
    auth: &ConnectAuth,
) -> Result<u32> {
    match auth {
        ConnectAuth::Password { password } => {
            ssh_authenticate(
                session_id,
                expected_fingerprint.to_owned(),
                username.to_owned(),
                password.as_str().to_owned(),
            )
            .await
        }
        ConnectAuth::PrivateKey {
            private_key,
            passphrase,
        } => {
            ssh_authenticate_private_key(
                session_id,
                expected_fingerprint.to_owned(),
                username.to_owned(),
                private_key.as_str().to_owned(),
                passphrase.as_ref().map(|p| p.as_str().to_owned()),
            )
            .await
        }
        ConnectAuth::Agent {
            endpoint,
            key_fingerprint,
        } => {
            ssh_authenticate_agent(
                session_id,
                expected_fingerprint.to_owned(),
                username.to_owned(),
                endpoint.clone(),
                key_fingerprint.clone(),
            )
            .await
        }
    }
}

async fn cleanup_sessions(ids: Vec<u32>) {
    for id in ids.into_iter().rev() {
        let _ = ssh_disconnect(id).await;
    }
}

fn first_line(err: &anyhow::Error) -> String {
    err.to_string()
        .lines()
        .next()
        .unwrap_or("SSH 连接失败")
        .to_owned()
}

#[derive(Clone)]
pub(crate) enum GatewayConnectTarget {
    Ssh {
        request: Box<ConnectChainRequest>,
        control_hostname: String,
    },
    Page {
        gateway: PageGateway,
        control_hostname: String,
    },
}

pub(crate) fn build_connect_chain_from_state(
    state: &DaemonState,
    host_id: &str,
    require_ssh_gateway_type: bool,
) -> std::result::Result<(ConnectChainRequest, String), ConnectError> {
    let host = state
        .hosts
        .get(host_id)
        .ok_or_else(|| ConnectError::other("ssh_service_unavailable", "已保存的服务不存在"))?;
    if !host.supports_ssh_channels() || (require_ssh_gateway_type && host.gateway_type != "ssh") {
        return Err(ConnectError::other(
            "ssh_service_unavailable",
            "仅支持常规 SSH 服务",
        ));
    }

    let (target, effective_username) = resolve_endpoint_from_state(state, host, false)?;
    let effective_address = host.display_address_with_user(&effective_username);
    let gateway_chain = resolve_gateway_hops(state, &host.id, host.gateway_id.as_deref())?;

    Ok((
        ConnectChainRequest::from_endpoints(state, target, gateway_chain),
        effective_address,
    ))
}

pub(crate) fn resolve_gateway_control_hostname(
    state: &DaemonState,
    gateway_id: &str,
) -> Option<String> {
    let root = state.gateways.get(gateway_id)?;
    let mut current = root;
    let mut visited = HashSet::new();
    visited.insert(root.id.as_str());
    while current.gateway_type != "page" {
        let Some(next_id) = current.gateway_id.as_deref() else {
            break;
        };
        if !visited.insert(next_id) || visited.len() > MAX_GATEWAY_HOPS + 1 {
            return Some(root.hostname.clone());
        }
        let Some(next) = state.gateways.get(next_id) else {
            return Some(root.hostname.clone());
        };
        current = next;
    }
    Some(current.hostname.clone())
}

pub(crate) fn build_gateway_connect_target_from_state(
    state: &DaemonState,
    gateway_id: &str,
) -> std::result::Result<GatewayConnectTarget, ConnectError> {
    let gw = state
        .gateways
        .get(gateway_id)
        .ok_or_else(|| ConnectError::other("ssh_gateway_unavailable", "所选网关不存在"))?;
    if gw.gateway_type == "page" {
        let secret_ref = format!("sec-host-{}", gw.id);
        let token = state
            .secrets
            .get(&secret_ref)
            .filter(|v| !v.is_empty())
            .ok_or_else(|| {
                ConnectError::other("ssh_credentials_unavailable", "未完成网关认证或凭据缺失")
            })?;
        return Ok(GatewayConnectTarget::Page {
            gateway: PageGateway {
                server_host: gw.hostname.clone(),
                server_port: gw.port,
                client_id: gw.page_client_id.clone(),
                token: token.to_owned(),
                server_fingerprint: gw.page_server_fingerprint.clone(),
            },
            control_hostname: gw.hostname.clone(),
        });
    }

    let (target, _) = resolve_endpoint_from_state(state, gw, true)?;
    let gateway_chain = resolve_gateway_hops(state, &gw.id, gw.gateway_id.as_deref())?;
    let control_hostname = gateway_chain.first().unwrap_or(&target).hostname.clone();
    Ok(GatewayConnectTarget::Ssh {
        request: Box::new(ConnectChainRequest::from_endpoints(
            state,
            target,
            gateway_chain,
        )),
        control_hostname,
    })
}

fn resolve_gateway_hops(
    state: &DaemonState,
    root_id: &str,
    first_gateway_id: Option<&str>,
) -> std::result::Result<Vec<ConnectEndpointSpec>, ConnectError> {
    let mut reversed_chain: Vec<&SyncedHost> = Vec::new();
    let mut visited: HashSet<&str> = HashSet::new();
    visited.insert(root_id);
    let mut cursor = first_gateway_id;
    while let Some(gw_id) = cursor {
        if !visited.insert(gw_id) {
            return Err(ConnectError::other(
                "ssh_gateway_unavailable",
                "网关链路存在循环依赖",
            ));
        }
        let gw = state
            .gateways
            .get(gw_id)
            .ok_or_else(|| ConnectError::other("ssh_gateway_unavailable", "所选网关不存在"))?;
        reversed_chain.push(gw);
        if reversed_chain.len() > MAX_GATEWAY_HOPS {
            return Err(ConnectError::other(
                "ssh_gateway_unavailable",
                "网关跳数不能超过 5 级",
            ));
        }
        cursor = if gw.gateway_type == "page" {
            None
        } else {
            gw.gateway_id.as_deref()
        };
    }

    let mut gateway_chain = Vec::with_capacity(reversed_chain.len());
    for (idx, hop) in reversed_chain.into_iter().rev().enumerate() {
        if hop.gateway_type == "page" {
            if idx != 0 {
                return Err(ConnectError::other(
                    "ssh_gateway_unavailable",
                    "Page 网关只能作为最外层跳板",
                ));
            }
            let secret_ref = format!("sec-host-{}", hop.id);
            let token = state
                .secrets
                .get(&secret_ref)
                .filter(|v| !v.is_empty())
                .ok_or_else(|| {
                    ConnectError::other("ssh_gateway_unavailable", "缺少 Page 网关访问令牌")
                })?;
            gateway_chain.push(ConnectEndpointSpec {
                host_id: hop.id.clone(),
                hostname: hop.hostname.clone(),
                port: hop.port,
                username: hop.username.clone(),
                gateway_type: "page".into(),
                auth: None,
                page_gateway: Some(PageGateway {
                    server_host: hop.hostname.clone(),
                    server_port: hop.port,
                    client_id: hop.page_client_id.clone(),
                    token: token.to_owned(),
                    server_fingerprint: hop.page_server_fingerprint.clone(),
                }),
            });
        } else {
            let (spec, _) = resolve_endpoint_from_state(state, hop, true)?;
            gateway_chain.push(spec);
        }
    }
    Ok(gateway_chain)
}

fn resolve_endpoint_from_state(
    state: &DaemonState,
    host: &SyncedHost,
    is_gateway: bool,
) -> std::result::Result<(ConnectEndpointSpec, String), ConnectError> {
    let missing_err = || {
        if is_gateway {
            ConnectError::other("ssh_gateway_unavailable", "网关缺少认证凭据")
        } else {
            ConnectError::other("ssh_credentials_unavailable", "服务缺少可用认证凭据")
        }
    };

    if let Some(identity_id) = &host.identity_id {
        let identity = state.identities.get(identity_id).ok_or_else(missing_err)?;
        if identity.service_type != "ssh" {
            return Err(missing_err());
        }
        let username = identity.username.clone();
        let auth = match identity.auth_type {
            // AuthType.password = 0
            0 => {
                let secret_ref = identity.secret_ref.as_deref().ok_or_else(missing_err)?;
                let pw = state.secrets.get(secret_ref).ok_or_else(missing_err)?;
                ConnectAuth::Password {
                    password: Zeroizing::new(pw.to_owned()),
                }
            }
            // AuthType.privateKey = 1
            1 => {
                let secret_ref = identity.secret_ref.as_deref().ok_or_else(missing_err)?;
                let raw = state.secrets.get(secret_ref).ok_or_else(missing_err)?;
                decode_private_key_auth(raw).ok_or_else(missing_err)?
            }
            // AuthType.agent = 3
            3 => ConnectAuth::Agent {
                endpoint: state.settings.ssh_agent_endpoint.clone(),
                key_fingerprint: identity.agent_fingerprint.clone(),
            },
            _ => return Err(missing_err()),
        };
        return Ok((
            ConnectEndpointSpec {
                host_id: host.id.clone(),
                hostname: host.hostname.clone(),
                port: host.port,
                username: username.clone(),
                gateway_type: host.gateway_type.as_ref().to_owned(),
                auth: Some(auth),
                page_gateway: None,
            },
            username,
        ));
    }

    let auth = match host.ssh_auth.as_deref() {
        Some("privateKey") => {
            let key_ref = format!("sec-service-key-{}", host.id);
            let raw = state.secrets.get(&key_ref).ok_or_else(missing_err)?;
            decode_private_key_auth(raw).ok_or_else(missing_err)?
        }
        Some("agent") => ConnectAuth::Agent {
            endpoint: state.settings.ssh_agent_endpoint.clone(),
            key_fingerprint: host.ssh_agent_fingerprint.clone(),
        },
        None => {
            let pw_ref = format!("sec-host-{}", host.id);
            let pw = state.secrets.get(&pw_ref).ok_or_else(missing_err)?;
            ConnectAuth::Password {
                password: Zeroizing::new(pw.to_owned()),
            }
        }
        Some(_) => return Err(missing_err()),
    };

    Ok((
        ConnectEndpointSpec {
            host_id: host.id.clone(),
            hostname: host.hostname.clone(),
            port: host.port,
            username: host.username.clone(),
            gateway_type: host.gateway_type.as_ref().to_owned(),
            auth: Some(auth),
            page_gateway: None,
        },
        host.username.clone(),
    ))
}

fn decode_private_key_auth(raw: &str) -> Option<ConnectAuth> {
    let val: serde_json::Value = serde_json::from_str(raw).ok()?;
    let obj = val.as_object()?;
    if obj.get("version").and_then(serde_json::Value::as_u64) != Some(1) {
        return None;
    }
    let key = obj.get("privateKey")?.as_str()?;
    if key.trim().is_empty() || key.len() > 1024 * 1024 {
        return None;
    }
    let passphrase = match obj.get("passphrase") {
        None | Some(serde_json::Value::Null) => None,
        Some(serde_json::Value::String(s)) => Some(Zeroizing::new(s.clone())),
        Some(_) => return None,
    };
    Some(ConnectAuth::PrivateKey {
        private_key: Zeroizing::new(key.to_owned()),
        passphrase,
    })
}

fn default_ssh_gateway_type() -> String {
    "ssh".into()
}

#[derive(Clone, Debug, Deserialize)]
#[serde(tag = "type", rename_all = "camelCase")]
pub(crate) enum OverrideAuth {
    Password {
        password: String,
    },
    PrivateKey {
        #[serde(alias = "privateKey")]
        private_key: String,
        passphrase: Option<String>,
    },
    Agent {
        #[serde(alias = "keyFingerprint")]
        key_fingerprint: Option<String>,
    },
}

#[derive(Clone, Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct OverridePageGateway {
    pub server_host: String,
    pub server_port: u16,
    #[serde(default)]
    pub client_id: String,
    pub token: String,
    #[serde(default)]
    pub server_fingerprint: String,
}

#[derive(Clone, Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct OverrideEndpoint {
    pub host_id: String,
    pub hostname: String,
    pub port: u16,
    pub username: String,
    #[serde(default = "default_ssh_gateway_type")]
    pub gateway_type: String,
    pub auth: Option<OverrideAuth>,
    pub page_gateway: Option<OverridePageGateway>,
}

#[derive(Clone, Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct OverrideConnectChain {
    pub target: OverrideEndpoint,
    #[serde(default)]
    pub gateways: Vec<OverrideEndpoint>,
}

fn convert_override_endpoint(
    ep: OverrideEndpoint,
    agent_endpoint: Option<&str>,
    is_gateway: bool,
) -> std::result::Result<ConnectEndpointSpec, ConnectError> {
    let missing_err = || {
        if is_gateway {
            ConnectError::other("ssh_gateway_unavailable", "网关缺少认证凭据")
        } else {
            ConnectError::other("ssh_credentials_unavailable", "服务缺少可用认证凭据")
        }
    };
    if ep.gateway_type == "page" {
        let pg = ep.page_gateway.ok_or_else(missing_err)?;
        if pg.token.is_empty() {
            return Err(missing_err());
        }
        return Ok(ConnectEndpointSpec {
            host_id: ep.host_id,
            hostname: ep.hostname,
            port: ep.port,
            username: ep.username,
            gateway_type: "page".into(),
            auth: None,
            page_gateway: Some(PageGateway {
                server_host: pg.server_host,
                server_port: pg.server_port,
                client_id: pg.client_id,
                token: pg.token,
                server_fingerprint: pg.server_fingerprint,
            }),
        });
    }

    let auth = match ep.auth.ok_or_else(missing_err)? {
        OverrideAuth::Password { password } => ConnectAuth::Password {
            password: Zeroizing::new(password),
        },
        OverrideAuth::PrivateKey {
            private_key,
            passphrase,
        } => ConnectAuth::PrivateKey {
            private_key: Zeroizing::new(private_key),
            passphrase: passphrase.map(Zeroizing::new),
        },
        OverrideAuth::Agent { key_fingerprint } => ConnectAuth::Agent {
            endpoint: agent_endpoint.map(ToOwned::to_owned),
            key_fingerprint,
        },
    };
    Ok(ConnectEndpointSpec {
        host_id: ep.host_id,
        hostname: ep.hostname,
        port: ep.port,
        username: ep.username,
        gateway_type: ep.gateway_type,
        auth: Some(auth),
        page_gateway: None,
    })
}

pub(crate) fn build_connect_chain_from_override(
    state: &DaemonState,
    chain: OverrideConnectChain,
) -> std::result::Result<ConnectChainRequest, ConnectError> {
    let agent_ep = state.settings.ssh_agent_endpoint.as_deref();
    let target = convert_override_endpoint(chain.target, agent_ep, false)?;
    let mut gateway_chain = Vec::with_capacity(chain.gateways.len());
    for gw in chain.gateways {
        gateway_chain.push(convert_override_endpoint(gw, agent_ep, true)?);
    }
    let request = ConnectChainRequest::from_endpoints(state, target, gateway_chain);
    validate_chain(&request)?;
    Ok(request)
}

pub(crate) fn build_gateway_connect_target_from_override(
    state: &DaemonState,
    chain: OverrideConnectChain,
) -> std::result::Result<GatewayConnectTarget, ConnectError> {
    if chain.target.gateway_type == "page" {
        let pg = chain
            .target
            .page_gateway
            .filter(|p| !p.token.is_empty())
            .ok_or_else(|| {
                ConnectError::other("ssh_credentials_unavailable", "未完成网关认证或凭据缺失")
            })?;
        let control_hostname = pg.server_host.clone();
        return Ok(GatewayConnectTarget::Page {
            gateway: PageGateway {
                server_host: pg.server_host,
                server_port: pg.server_port,
                client_id: pg.client_id,
                token: pg.token,
                server_fingerprint: pg.server_fingerprint,
            },
            control_hostname,
        });
    }
    let request = build_connect_chain_from_override(state, chain)?;
    let control_hostname = request
        .gateway_chain
        .first()
        .unwrap_or(&request.target)
        .hostname
        .clone();
    Ok(GatewayConnectTarget::Ssh {
        request: Box::new(request),
        control_hostname,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio::net::TcpListener;

    #[test]
    fn override_auth_accepts_flutter_and_legacy_fields_at_every_hop() {
        for (private_field, fingerprint_field) in [
            ("privateKey", "keyFingerprint"),
            ("private_key", "key_fingerprint"),
        ] {
            let key = serde_json::json!({
                "type": "privateKey", (private_field): "fixture", "passphrase": "phrase"
            });
            let endpoint = |id: &str, auth: serde_json::Value| {
                serde_json::json!({
                    "hostId":id, "hostname":"localhost", "port":22, "username":"user",
                    "gatewayType":"ssh", "auth":auth
                })
            };
            let chain: OverrideConnectChain = serde_json::from_value(serde_json::json!({
                "target": endpoint("target", key.clone()),
                "gateways": [
                    endpoint("jump", key),
                    endpoint("agent", serde_json::json!({
                        "type":"agent", (fingerprint_field):"SHA256:fixture"
                    })),
                ]
            }))
            .unwrap();
            let request =
                build_connect_chain_from_override(&DaemonState::default(), chain).unwrap();
            for ep in [&request.target, &request.gateway_chain[0]] {
                assert!(matches!(&ep.auth,
                    Some(ConnectAuth::PrivateKey { private_key, passphrase: Some(phrase) })
                        if private_key.as_str() == "fixture" && phrase.as_str() == "phrase"
                ));
            }
            assert!(matches!(&request.gateway_chain[1].auth,
                Some(ConnectAuth::Agent { key_fingerprint: Some(fp), .. }) if fp == "SHA256:fixture"
            ));
        }
        assert!(serde_json::from_value::<OverrideAuth>(serde_json::json!({
            "type":"privateKey"
        }))
        .is_err());
    }

    fn sample_endpoint(id: &str, port: u16) -> ConnectEndpointSpec {
        ConnectEndpointSpec {
            host_id: id.into(),
            hostname: "127.0.0.1".into(),
            port,
            username: "root".into(),
            gateway_type: "ssh".into(),
            auth: Some(ConnectAuth::Password {
                password: Zeroizing::new("secret".into()),
            }),
            page_gateway: None,
        }
    }

    #[test]
    fn connection_pins_only_its_own_ssh_keys_in_hop_order() {
        let mut state = DaemonState::default();
        for (protocol, port) in [
            ("ssh", 22),
            ("rdp", 22),
            ("ssh", 2222),
            ("ssh", 2223),
            ("ssh", 2224),
        ] {
            state.record_known_host(SyncedKnownHost {
                protocol: protocol.into(),
                port,
                hostname: " 127.0.0.1 ".into(),
                key_type: "ssh-ed25519".into(),
                fingerprint: format!("{protocol}-{port}"),
            });
        }
        let request = ConnectChainRequest::from_endpoints(
            &state,
            sample_endpoint("target", 22),
            vec![
                sample_endpoint("jump1", 2223),
                sample_endpoint("jump2", 2222),
            ],
        );
        state.apply_snapshot(Default::default());
        let pinned: Vec<_> = request
            .trusted_hosts
            .iter()
            .map(|k| k.fingerprint.as_str())
            .collect();
        assert_eq!(pinned, ["ssh-2223", "ssh-2222", "ssh-22"]);
    }

    #[test]
    fn rejects_cycle_and_nested_page_gateway() {
        let mut target = sample_endpoint("h1", 22);
        target.host_id = "g1".into();
        let err = validate_chain(&ConnectChainRequest {
            target,
            gateway_chain: vec![sample_endpoint("g1", 2222)],
            direct_addresses: vec![],
            trusted_hosts: vec![],
        })
        .unwrap_err();
        assert_eq!(err.code(), "ssh_gateway_unavailable");

        let mut second = sample_endpoint("g2", 2223);
        second.gateway_type = "page".into();
        let err = validate_chain(&ConnectChainRequest {
            target: sample_endpoint("h2", 22),
            gateway_chain: vec![sample_endpoint("g1", 2222), second],
            direct_addresses: vec![],
            trusted_hosts: vec![],
        })
        .unwrap_err();
        assert_eq!(err.code(), "ssh_gateway_unavailable");
    }

    #[tokio::test]
    async fn changed_host_key_is_always_rejected_even_when_interactive() {
        let endpoint = sample_endpoint("h1", 22);
        let handshake = SshHandshake {
            session_id: 99,
            key_type: "ssh-ed25519".into(),
            fingerprint: "SHA256:new-key".into(),
        };
        let trusted = vec![SyncedKnownHost {
            protocol: "ssh".into(),
            hostname: "127.0.0.1".into(),
            port: 22,
            key_type: "ssh-ed25519".into(),
            fingerprint: "SHA256:old-key".into(),
        }];
        let cancel = CancellationToken::new();
        let confirm: HostKeyConfirmFn = Arc::new(|_| Box::pin(async { Ok(true) }));
        let mut newly_trusted = Vec::new();
        let err = verify_endpoint_key(
            &endpoint,
            &handshake,
            &trusted,
            &HostKeyPolicy::Interactive(confirm),
            &cancel,
            &mut newly_trusted,
        )
        .await
        .unwrap_err();
        assert_eq!(err.code(), "ssh_host_key_changed");
        assert!(newly_trusted.is_empty());
    }

    #[tokio::test]
    async fn strict_policy_rejects_untrusted_host_while_interactive_trusts_and_records() {
        let endpoint = sample_endpoint("h1", 22);
        let handshake = SshHandshake {
            session_id: 1,
            key_type: "ssh-ed25519".into(),
            fingerprint: "SHA256:first".into(),
        };
        let cancel = CancellationToken::new();
        let mut newly_trusted = Vec::new();
        let strict_err = verify_endpoint_key(
            &endpoint,
            &handshake,
            &[],
            &HostKeyPolicy::StrictTrustedOnly,
            &cancel,
            &mut newly_trusted,
        )
        .await
        .unwrap_err();
        assert_eq!(strict_err.code(), "ssh_host_key_untrusted");

        let confirm: HostKeyConfirmFn = Arc::new(|_| Box::pin(async { Ok(true) }));
        verify_endpoint_key(
            &endpoint,
            &handshake,
            &[],
            &HostKeyPolicy::Interactive(confirm),
            &cancel,
            &mut newly_trusted,
        )
        .await
        .unwrap();
        assert_eq!(newly_trusted.len(), 1);
        assert_eq!(newly_trusted[0].fingerprint, "SHA256:first");
    }

    #[tokio::test]
    async fn handshake_fails_cleanly_on_non_ssh_banner() {
        let listener = TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
        let port = listener.local_addr().unwrap().port();
        tokio::spawn(async move {
            if let Ok((mut socket, _)) = listener.accept().await {
                let _ = socket.write_all(b"NOT-SSH\r\n").await;
                let mut buf = [0u8; 8];
                let _ = socket.read(&mut buf).await;
            }
        });
        let cancel = CancellationToken::new();
        let err = connect_chain(
            ConnectChainRequest {
                target: sample_endpoint("bad", port),
                gateway_chain: vec![],
                direct_addresses: vec![],
                trusted_hosts: vec![],
            },
            HostKeyPolicy::StrictTrustedOnly,
            &cancel,
        )
        .await
        .unwrap_err();
        assert_eq!(err.code(), "ssh_connect_failed");
    }
}
