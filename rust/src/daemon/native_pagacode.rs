//! Authenticated PagaCode TLS v1. The carrier never sees a project frame.
//! Even a trusted Page server / SSH gateway is not a trusted PagaCode node.
use std::{
    sync::{Arc, Weak},
    time::Duration,
};

use futures_util::future::BoxFuture;
use serde::Serialize;
use serde_json::{json, Map, Value};
use sha2::{Digest, Sha256};
use tokio::{
    io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt},
    net::lookup_host,
    sync::Mutex,
    time::{timeout, Instant},
};
use tokio_rustls::{client::TlsStream, rustls, TlsConnector};
use tokio_util::sync::CancellationToken;
use zeroize::Zeroizing;

#[cfg(test)]
#[path = "native_pagacode_tests.rs"]
mod tests;

use super::{
    ipc_server::{DaemonHub, SshTarget},
    projects::{DaemonProjectClient, ProjectChannel, ProjectTransport},
    ssh_connect::{build_gateway_connect_target, connect_chain, GatewayConnectTarget},
    state::{
        CodeNodeMode, DaemonState, SyncedCodeNode, SyncedCodeProject, SyncedHost, SyncedIdentity,
        SyncedKnownHost,
    },
};
use crate::{
    api::{
        paga_code::append_frame,
        ssh::{desktop_tunnel, ssh_disconnect},
    },
    page::{PageConnector, PageRejection},
    proxy::connect_happy_eyeballs,
};

const ALPN: &[u8] = b"pagacode-v1";
const KEY_TYPE: &str = "PagaCode TLS";
const CONNECT: Duration = Duration::from_secs(15);
const HANDSHAKE: Duration = Duration::from_secs(10);
const IDLE: Duration = Duration::from_secs(25);
const CHANGED: &str = "pagacode_cert_changed";
const UNTRUSTED: &str = "pagacode_cert_untrusted";
const MISSING: &str = "code_node_unavailable";
const NO_TOKEN: &str = "code_node_token_unavailable";
const FAILED: &str = "pagacode_connect_failed";
const TIMEOUT: &str = "pagacode_timeout";
const INVALID: &str = "protocol_mismatch";

type Result<T> = std::result::Result<T, &'static str>;

/// Public metadata and vault revisions only. Changes invalidate a channel even
/// when the visible address, project ID and node ID all stayed the same.
#[derive(PartialEq, Eq)]
struct Hop {
    gateway: SyncedHost,
    identity: Option<SyncedIdentity>,
    credential: Option<u64>,
}

#[derive(PartialEq, Eq)]
struct Route {
    node: SyncedCodeNode,
    token_revision: u64,
    hops: Vec<Hop>,
}

impl Route {
    fn resolve(state: &DaemonState, id: &str) -> Result<Self> {
        let mut matches = state.settings.code_nodes.iter().filter(|n| n.id == id);
        let node = matches.next().filter(|n| n.valid()).ok_or(MISSING)?;
        if matches.next().is_some() {
            return Err(MISSING);
        }
        let token_revision = state.secrets.revision(&node.secret_ref).ok_or(NO_TOKEN)?;
        state
            .secrets
            .get(&node.secret_ref)
            .filter(|t| {
                !t.is_empty()
                    && t.len() <= 4096
                    && !t.chars().any(|c| c.is_control() || c.is_whitespace())
            })
            .ok_or(NO_TOKEN)?;
        let page = node.mode != CodeNodeMode::Direct;
        let unavailable = if page {
            "page_gateway_unavailable"
        } else {
            "ssh_gateway_unavailable"
        };
        let mut id = node.gateway_id.as_deref();
        let mut hops = Vec::new();
        while let Some(gid) = id {
            let gw = state.gateways.get(gid).ok_or(unavailable)?;
            let page_hop = gw.gateway_type == "page";
            if (hops.is_empty() && page_hop != page)
                || gw.port == 0
                || !SyncedCodeNode::valid_hostname(&gw.hostname)
                || (!page_hop && (gw.gateway_type != "ssh" || !gw.supports_ssh_channels()))
                || hops.len() >= 6
                || hops.iter().any(|hop: &Hop| hop.gateway.id == gid)
            {
                return Err(unavailable);
            }
            let identity = gw
                .identity_id
                .as_ref()
                .and_then(|id| state.identities.get(id))
                .cloned();
            let key = if page_hop {
                format!("sec-host-{gid}")
            } else if let Some(ident) = &identity {
                ident.secret_ref.clone().unwrap_or_default()
            } else if gw.ssh_auth.as_deref() == Some("privateKey") {
                format!("sec-service-key-{gid}")
            } else {
                format!("sec-host-{gid}")
            };
            let credential = state.secrets.revision(&key);
            if page_hop && credential.is_none() {
                return Err(unavailable);
            }
            hops.push(Hop {
                gateway: gw.clone(),
                identity,
                credential,
            });
            id = if page_hop {
                None
            } else {
                gw.gateway_id.as_deref()
            };
        }
        Ok(Self {
            node: node.clone(),
            token_revision,
            hops,
        })
    }

    fn endpoint(&self) -> (String, u16) {
        let n = &self.node;
        let host = n.hostname.to_lowercase();
        let Some(Hop { gateway: gw, .. }) = self.hops.first() else {
            return (host, n.port);
        };
        match n.mode {
            CodeNodeMode::PageReverse => (
                format!(
                    "{}@{}",
                    gw.page_client_id,
                    gw.hostname.to_lowercase().replace(':', "-")
                ),
                gw.port,
            ),
            CodeNodeMode::PageForward => (
                format!("{}/{}", gw.page_client_id, host.replace(':', "-")),
                n.port,
            ),
            CodeNodeMode::Direct if matches!(host.as_str(), "localhost" | "127.0.0.1" | "::1") => {
                (format!("ssh-{}/{}", gw.id, host.replace(':', "-")), n.port)
            }
            CodeNodeMode::Direct => (host, n.port),
        }
    }

    fn gateway(&self, state: &DaemonState) -> Result<Option<GatewayConnectTarget>> {
        let Some(id) = self.node.gateway_id.as_deref() else {
            return Ok(None);
        };
        let target = build_gateway_connect_target(state, id, None).map_err(|e| {
            if self.node.mode == CodeNodeMode::Direct {
                e.code()
            } else {
                "page_gateway_unavailable"
            }
        })?;
        Ok(Some(target))
    }

    fn current(&self, state: &DaemonState) -> bool {
        Self::resolve(state, &self.node.id).is_ok_and(|r| &r == self)
    }
}

struct Binding {
    route: Route,
    certificate: SyncedKnownHost,
    ssh_keys: Vec<SyncedKnownHost>,
}

impl Binding {
    fn current(&self, state: &DaemonState) -> bool {
        self.route.current(state)
            && self.ssh_keys.iter().chain([&self.certificate]).all(|key| {
                state
                    .find_known_host(&key.protocol, &key.hostname, key.port)
                    .is_some_and(|known| {
                        known.key_type == key.key_type && known.fingerprint == key.fingerprint
                    })
            })
    }
}

trait Carrier: AsyncRead + AsyncWrite + Unpin + Send {}
impl<T: AsyncRead + AsyncWrite + Unpin + Send> Carrier for T {}
type Stream = Box<dyn Carrier>;

struct SshLease(u32);

impl Drop for SshLease {
    fn drop(&mut self) {
        let id = self.0;
        tokio::spawn(async move {
            let _ = ssh_disconnect(id).await;
        });
    }
}

struct Wire {
    stream: TlsStream<Stream>,
    _jump: Option<SshLease>,
    last_used: Instant,
    needs_hello: bool,
}

async fn carrier(
    hub: &Arc<DaemonHub>,
    project: &SyncedCodeProject,
    route: &Route,
    interactive: bool,
    cancel: &CancellationToken,
) -> Result<(Stream, Option<SshLease>, Vec<SyncedKnownHost>)> {
    let target = {
        let state = hub.state.read().await;
        if !route.current(&state) {
            return Err(MISSING);
        }
        route.gateway(&state)?
    };
    let node = &route.node;
    let host = node.hostname.as_str();
    let port = node.port;
    match target {
        None => {
            let stream = timeout(CONNECT, async {
                let endpoints: Vec<_> = lookup_host((host, port))
                    .await
                    .map_err(|_| FAILED)?
                    .collect();
                if endpoints.is_empty() {
                    return Err(FAILED);
                }
                connect_happy_eyeballs(&endpoints).await.map_err(|_| FAILED)
            })
            .await
            .map_err(|_| TIMEOUT)??;
            let _ = stream.set_nodelay(true);
            Ok((Box::new(stream), None, vec![]))
        }
        Some(GatewayConnectTarget::Page(page)) => {
            let connector = PageConnector::new(page).map_err(|_| "page_gateway_unavailable")?;
            let target = if node.mode == CodeNodeMode::PageReverse {
                "pagacode.page"
            } else {
                host
            };
            let stream = connector
                .connect(target, port, Instant::now() + CONNECT)
                .await
                .map_err(|e| {
                    e.downcast_ref::<PageRejection>()
                        .map_or("page_connect_failed", |r| r.code)
                })?;
            Ok((Box::new(stream), None, vec![]))
        }
        Some(GatewayConnectTarget::Ssh(chain)) => {
            let (policy, limit) = hub.ssh_policy(interactive, SshTarget::Project(project));
            let mut keys = chain.trusted_hosts.clone();
            let connected = timeout(limit, connect_chain(*chain, policy, cancel))
                .await
                .map_err(|_| "ssh_timeout")?
                .map_err(|e| e.code())?;
            let lease = SshLease(connected.session_id);
            keys.extend(connected.newly_trusted.iter().cloned());
            hub.record_known_hosts(connected.newly_trusted).await;
            let stream = desktop_tunnel(lease.0, host.to_owned(), port)
                .await
                .map_err(|_| FAILED)?;
            Ok((Box::new(stream), Some(lease), keys))
        }
    }
}

/// Verify possession via rustls. Identity is checked against KnownHosts after
/// the handshake, before a Wire is handed to the application or can write data.
#[derive(Debug)]
struct LeafVerifier(Arc<rustls::crypto::CryptoProvider>);

impl rustls::client::danger::ServerCertVerifier for LeafVerifier {
    fn verify_server_cert(
        &self,
        _: &rustls::pki_types::CertificateDer<'_>,
        _: &[rustls::pki_types::CertificateDer<'_>],
        _: &rustls::pki_types::ServerName<'_>,
        _: &[u8],
        _: rustls::pki_types::UnixTime,
    ) -> std::result::Result<rustls::client::danger::ServerCertVerified, rustls::Error> {
        Ok(rustls::client::danger::ServerCertVerified::assertion())
    }

    fn verify_tls12_signature(
        &self,
        _: &[u8],
        _: &rustls::pki_types::CertificateDer<'_>,
        _: &rustls::DigitallySignedStruct,
    ) -> std::result::Result<rustls::client::danger::HandshakeSignatureValid, rustls::Error> {
        Err(rustls::Error::General("TLS 1.3 required".into()))
    }

    fn verify_tls13_signature(
        &self,
        message: &[u8],
        cert: &rustls::pki_types::CertificateDer<'_>,
        dss: &rustls::DigitallySignedStruct,
    ) -> std::result::Result<rustls::client::danger::HandshakeSignatureValid, rustls::Error> {
        rustls::crypto::verify_tls13_signature(
            message,
            cert,
            dss,
            &self.0.signature_verification_algorithms,
        )
    }

    fn supported_verify_schemes(&self) -> Vec<rustls::SignatureScheme> {
        self.0.signature_verification_algorithms.supported_schemes()
    }
}

async fn handshake(stream: Stream) -> Result<(TlsStream<Stream>, String)> {
    let provider = Arc::new(rustls::crypto::aws_lc_rs::default_provider());
    let mut cfg = rustls::ClientConfig::builder_with_provider(provider.clone())
        .with_protocol_versions(&[&rustls::version::TLS13])
        .map_err(|_| FAILED)?
        .dangerous()
        .with_custom_certificate_verifier(Arc::new(LeafVerifier(provider)))
        .with_no_client_auth();
    cfg.resumption = rustls::client::Resumption::disabled();
    cfg.alpn_protocols = vec![ALPN.to_vec()];
    let name = rustls::pki_types::ServerName::try_from("pagacode.local").map_err(|_| INVALID)?;
    let tls = timeout(
        HANDSHAKE,
        TlsConnector::from(Arc::new(cfg)).connect(name, stream),
    )
    .await
    .map_err(|_| TIMEOUT)?
    .map_err(|_| INVALID)?;
    let (_, conn) = tls.get_ref();
    if conn.alpn_protocol() != Some(ALPN) {
        return Err(INVALID);
    }
    let cert = conn
        .peer_certificates()
        .and_then(|certs| certs.first())
        .ok_or(INVALID)?;
    let fingerprint = format!("SHA256:{}", hex::encode(Sha256::digest(cert.as_ref())));
    Ok((tls, fingerprint))
}

pub(super) struct NativePagaCodeTransport;

impl ProjectTransport for NativePagaCodeTransport {
    fn open(
        &self,
        hub: Option<Arc<DaemonHub>>,
        project: SyncedCodeProject,
        interactive: bool,
        cancel: CancellationToken,
    ) -> BoxFuture<'static, std::result::Result<Box<dyn ProjectChannel>, String>> {
        Box::pin(async move {
            let hub = hub.ok_or_else(|| MISSING.to_owned())?;
            let (wire, binding) = cancel
                .run_until_cancelled(open_verified(&hub, &project, interactive, &cancel))
                .await
                .ok_or("disconnected")??;
            Ok(Box::new(NativePagaCodeChannel(Arc::new(ChannelState {
                wire: Mutex::new(Some(wire)),
                binding,
                cancel,
                hub: Arc::downgrade(&hub),
            }))) as Box<dyn ProjectChannel>)
        })
    }
}

async fn resolve(hub: &DaemonHub, id: &str) -> Result<Route> {
    let route = |state: &DaemonState| {
        let route = Route::resolve(state, id)?;
        route.gateway(state)?;
        Ok(route)
    };
    {
        let state = hub.state.read().await;
        let first = route(&state);
        if first.is_ok() || matches!(first, Err(MISSING)) || state.ui.is_none() {
            return first;
        }
    }
    let _ = hub
        .call_ui_callback(
            "ui.resolve_code_node_secrets",
            json!({"nodeId": id}),
            false,
            HANDSHAKE,
        )
        .await;
    route(&*hub.state.read().await)
}

async fn open_verified(
    hub: &Arc<DaemonHub>,
    project: &SyncedCodeProject,
    interactive: bool,
    cancel: &CancellationToken,
) -> Result<(Wire, Binding)> {
    let route = resolve(hub, &project.node_id).await?;
    let (hostname, port) = route.endpoint();
    let mut approved: Option<String> = None;
    loop {
        let (raw, jump, ssh_keys) = carrier(hub, project, &route, interactive, cancel).await?;
        let (stream, fingerprint) = handshake(raw).await?;
        let known = {
            let state = hub.state.read().await;
            if !route.current(&state) {
                return Err(MISSING);
            }
            state.find_known_host("pagacode", &hostname, port).cloned()
        };
        let certificate = SyncedKnownHost {
            protocol: "pagacode".into(),
            hostname: hostname.clone(),
            port,
            key_type: KEY_TYPE.into(),
            fingerprint: fingerprint.clone(),
        };
        let changed = known
            .as_ref()
            .is_some_and(|k| k.fingerprint != fingerprint || k.key_type != KEY_TYPE)
            || approved.as_ref().is_some_and(|fp| fp != &fingerprint);
        if known.is_some() && !changed {
            let wire = Wire {
                stream,
                _jump: jump,
                last_used: Instant::now(),
                needs_hello: true,
            };
            return Ok((
                wire,
                Binding {
                    route,
                    certificate,
                    ssh_keys,
                },
            ));
        }
        // A human review may exceed the server's 10s first-frame deadline. Never
        // hold a handshake slot during review, nor trust a different leaf on retry.
        drop(stream);
        drop(jump);
        let reason = if changed { CHANGED } else { UNTRUSTED };
        if !interactive || (approved.is_some() && !changed) {
            return Err(reason);
        }
        let reply = hub.call_ui_callback(
            "ssh.host_key_review",
            json!({
                "protocol": "pagacode", "projectId": project.id, "hostId": route.node.id,
                "hostname": hostname, "port": port, "keyType": KEY_TYPE, "fingerprint": fingerprint,
                "changed": changed, "previousFingerprint": known.as_ref().map(|r| &r.fingerprint).or(approved.as_ref()),
            }),
            false, Duration::from_secs(120),
        ).await;
        if changed || !reply.is_ok_and(|v| v.get("approved") == Some(&Value::Bool(true))) {
            return Err(reason);
        }
        let mut state = hub.state.write().await;
        if cancel.is_cancelled() || !route.current(&state) {
            return Err(MISSING);
        }
        // The UI commits trustIfAbsent to disk first. Never overwrite a racing
        // approval of a different certificate, even for the same project.
        state.record_known_host(certificate);
        if !state
            .find_known_host("pagacode", &hostname, port)
            .is_some_and(|k| k.key_type == KEY_TYPE && k.fingerprint == fingerprint)
        {
            return Err(CHANGED);
        }
        approved = Some(fingerprint);
    }
}

struct NativePagaCodeChannel(Arc<ChannelState>);

struct ChannelState {
    wire: Mutex<Option<Wire>>,
    binding: Binding,
    cancel: CancellationToken,
    hub: Weak<DaemonHub>,
}

impl ChannelState {
    async fn hello(&self, frame: &str) -> Result<Zeroizing<Vec<u8>>> {
        #[derive(Serialize)]
        struct Hello<'a> {
            id: u64,
            op: &'static str,
            args: Args<'a>,
        }
        #[derive(Serialize)]
        struct Args<'a> {
            #[serde(flatten)]
            fields: &'a Map<String, Value>,
            token: &'a str,
        }
        let request: Value = serde_json::from_str(frame).map_err(|_| INVALID)?;
        let id = request["id"].as_u64().ok_or(INVALID)?;
        let fields = request["args"].as_object().ok_or(INVALID)?;
        if request["op"] != "hello" || fields.contains_key("token") {
            return Err(INVALID);
        }
        let hub = self.hub.upgrade().ok_or(MISSING)?;
        let state = hub.state.read().await;
        if !self.binding.current(&state) {
            return Err("project_changed");
        }
        let token = state
            .secrets
            .get(&self.binding.route.node.secret_ref)
            .ok_or(NO_TOKEN)?;
        let mut bytes = Zeroizing::new(Vec::with_capacity(frame.len() + token.len() + 16));
        serde_json::to_writer(
            &mut *bytes,
            &Hello {
                id,
                op: "hello",
                args: Args { fields, token },
            },
        )
        .map_err(|_| INVALID)?;
        Ok(bytes)
    }

    async fn exchange(&self, frame: String) -> Result<String> {
        let mut slot = self.wire.lock().await;
        // Taking the wire before the first await is a discard-on-drop guard.
        // Cancellation, malformed frames and partial writes cannot be replayed.
        let mut wire = slot.take().ok_or("connection_lost")?;
        let bytes = if wire.needs_hello {
            self.hello(&frame).await?
        } else {
            Zeroizing::new(frame.into_bytes())
        };
        let limit = if wire.needs_hello {
            HANDSHAKE
        } else {
            Duration::from_secs(60)
        };
        let reply = self
            .cancel
            .run_until_cancelled(wire.request(&bytes, limit))
            .await
            .ok_or("disconnected")??;
        wire.needs_hello = false;
        *slot = Some(wire);
        Ok(reply)
    }

    async fn ping(&self) -> Result<Instant> {
        let mut slot = self.wire.lock().await;
        let mut wire = slot.take().ok_or("connection_lost")?;
        if wire.last_used.elapsed() >= IDLE {
            let reply = wire
                .request(br#"{"id":0,"op":"ping","args":{}}"#, HANDSHAKE)
                .await?;
            let result: Value = serde_json::from_str(&reply).map_err(|_| INVALID)?;
            if result != json!({"id":0,"result":{"pong":true}}) {
                return Err(INVALID);
            }
        }
        let next = wire.last_used + IDLE;
        *slot = Some(wire);
        Ok(next)
    }
}

impl Wire {
    async fn request(&mut self, frame: &[u8], limit: Duration) -> Result<String> {
        if frame.is_empty()
            || frame.len() > 512 * 1024
            || frame.contains(&b'\n')
            || frame.contains(&b'\r')
        {
            return Err("frame_too_large");
        }
        let reply = timeout(limit, async {
            let stream = &mut self.stream;
            stream.write_all(frame).await.map_err(|_| FAILED)?;
            stream.write_all(b"\n").await.map_err(|_| FAILED)?;
            stream.flush().await.map_err(|_| FAILED)?;
            let mut data = [0; 8192];
            let mut reply = Vec::new();
            loop {
                let n = stream.read(&mut data).await.map_err(|_| FAILED)?;
                if n == 0 {
                    return Err(FAILED);
                }
                if append_frame(&mut reply, &data[..n]).map_err(|_| INVALID)? {
                    return String::from_utf8(reply).map_err(|_| INVALID);
                }
            }
        })
        .await
        .map_err(|_| TIMEOUT)??;
        self.last_used = Instant::now();
        Ok(reply)
    }
}

impl ProjectChannel for NativePagaCodeChannel {
    fn exchange(&self, frame: String) -> BoxFuture<'static, std::result::Result<String, String>> {
        let state = self.0.clone();
        Box::pin(async move { state.exchange(frame).await.map_err(str::to_owned) })
    }

    fn close(&self) -> BoxFuture<'static, ()> {
        let state = self.0.clone();
        state.cancel.cancel();
        Box::pin(async move {
            state.wire.lock().await.take();
        })
    }

    fn is_current(&self, state: &DaemonState) -> bool {
        self.0.binding.current(state)
    }

    fn start_keepalive(&self, owner: Weak<DaemonProjectClient>) {
        let channel = Arc::downgrade(&self.0);
        let cancel = self.0.cancel.clone();
        tokio::spawn(async move {
            let mut next = Instant::now() + IDLE;
            loop {
                if cancel
                    .run_until_cancelled(tokio::time::sleep_until(next))
                    .await
                    .is_none()
                {
                    break;
                }
                let Some(state) = channel.upgrade() else {
                    break;
                };
                match cancel.run_until_cancelled(state.ping()).await {
                    None => break,
                    Some(Ok(at)) => next = at,
                    Some(Err(reason)) => {
                        if let Some(client) = owner.upgrade() {
                            client.keepalive_failed(&cancel, reason == INVALID).await;
                        }
                        break;
                    }
                }
            }
        });
    }
}
