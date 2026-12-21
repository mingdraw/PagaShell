//! Pure local Streamable HTTP + SSE MCP server shared across routes on loopback.
use std::{
    collections::HashMap,
    convert::Infallible,
    pin::Pin,
    sync::{
        atomic::{AtomicBool, AtomicU16, AtomicU64, AtomicUsize, Ordering},
        Arc,
    },
    task::{Context as TaskContext, Poll},
    time::{Duration, Instant},
};

use anyhow::{bail, Result};
use base64::Engine as _;
use bytes::Bytes;
use futures_util::future::BoxFuture;
use http_body_util::{BodyExt, Full};
use hyper::{
    body::{Body, Frame, Incoming},
    header::{
        ACCEPT, ALLOW, AUTHORIZATION, CACHE_CONTROL, CONNECTION, CONTENT_TYPE, HOST, ORIGIN,
        WWW_AUTHENTICATE,
    },
    server::conn::http1,
    service::service_fn,
    HeaderMap, Method, Request, Response, StatusCode,
};
use hyper_util::rt::TokioIo;
use serde::Serialize;
use serde_json::{json, Map, Value};
use subtle::ConstantTimeEq;
use tokio::{
    net::TcpListener,
    sync::{mpsc, oneshot, Mutex, RwLock},
    task::JoinHandle,
};
use tokio_util::sync::CancellationToken;

pub(crate) const DEFAULT_MCP_PORT: u16 = 47321;
const MCP_PATH: &str = "/mcp";
const MCP_PATH_SLASH: &str = "/mcp/";
const HEADER_MCP_SESSION_ID: &str = "MCP-Session-Id";
const HEADER_X_CONTENT_TYPE_OPTIONS: &str = "X-Content-Type-Options";
const MAX_BODY_BYTES: usize = 4 * 1024 * 1024;
const MAX_SESSIONS: usize = 32;
const MAX_CONCURRENT_CALLS: usize = 8;
const SESSION_IDLE_TTL: Duration = Duration::from_secs(24 * 60 * 60);
const SSE_KEEPALIVE_INTERVAL: Duration = Duration::from_secs(25);
const SUPPORTED_PROTOCOL_VERSIONS: &[&str] = &["2025-06-18", "2025-03-26", "2024-11-05"];

type HttpBody = Pin<Box<dyn Body<Data = Bytes, Error = Infallible> + Send>>;

fn full_body(bytes: impl Into<Bytes>) -> HttpBody {
    Box::pin(Full::new(bytes.into()).map_err(|never| match never {}))
}

fn empty_body() -> HttpBody {
    full_body(Bytes::new())
}

#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct McpToolAnnotations {
    pub read_only_hint: bool,
    pub destructive_hint: bool,
    pub idempotent_hint: bool,
    pub open_world_hint: bool,
}

#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct McpToolDefinition {
    pub name: String,
    pub description: String,
    pub input_schema: Value,
    pub annotations: McpToolAnnotations,
}

#[derive(Clone, Debug)]
pub(crate) struct McpToolResult {
    pub text: String,
    pub is_error: bool,
    pub structured_content: Option<Value>,
}

#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct McpResourceDefinition {
    pub uri: String,
    pub name: String,
    pub description: String,
    pub mime_type: String,
}

#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct McpResourceContent {
    pub uri: String,
    pub mime_type: String,
    pub text: String,
}

#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct McpPromptArgument {
    pub name: String,
    pub description: String,
    pub required: bool,
}

#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct McpPromptDefinition {
    pub name: String,
    pub description: String,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub arguments: Vec<McpPromptArgument>,
}

#[derive(Clone, Debug)]
pub(crate) struct McpPromptMessage {
    pub role: String,
    pub text: String,
}

impl Serialize for McpPromptMessage {
    fn serialize<S: serde::Serializer>(
        &self,
        serializer: S,
    ) -> std::result::Result<S::Ok, S::Error> {
        json!({
            "role": self.role,
            "content": { "type": "text", "text": self.text }
        })
        .serialize(serializer)
    }
}

#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct McpPromptResult {
    pub description: String,
    pub messages: Vec<McpPromptMessage>,
}

/// Active per-client MCP session handle passed to tool executions so long-running
/// tools or pending interactive approvals abort immediately when the client disconnects.
pub(crate) struct McpSessionHandle {
    pub id: String,
    #[allow(dead_code)]
    pub protocol_version: String,
    active: AtomicBool,
    cancel: CancellationToken,
    state: Mutex<SessionInner>,
}

struct SessionInner {
    last_active_at: Instant,
    sse_listeners: HashMap<u64, mpsc::Sender<Bytes>>,
}

impl McpSessionHandle {
    fn new(id: String, protocol_version: String) -> Arc<Self> {
        Arc::new(Self {
            id,
            protocol_version,
            active: AtomicBool::new(true),
            cancel: CancellationToken::new(),
            state: Mutex::new(SessionInner {
                last_active_at: Instant::now(),
                sse_listeners: HashMap::new(),
            }),
        })
    }

    pub(crate) fn is_active(&self) -> bool {
        self.active.load(Ordering::Acquire)
    }

    pub(crate) fn cancelled(&self) -> CancellationToken {
        self.cancel.clone()
    }

    async fn touch(&self) {
        self.state.lock().await.last_active_at = Instant::now();
    }

    async fn is_expired(&self, now: Instant) -> bool {
        let guard = self.state.lock().await;
        guard.sse_listeners.is_empty()
            && now.duration_since(guard.last_active_at) > SESSION_IDLE_TTL
    }

    async fn last_active_at(&self) -> Instant {
        self.state.lock().await.last_active_at
    }

    async fn close_sse_listeners(&self) {
        let mut guard = self.state.lock().await;
        guard.sse_listeners.clear();
    }

    async fn end(&self) {
        self.active.store(false, Ordering::Release);
        self.cancel.cancel();
        self.close_sse_listeners().await;
    }
}

pub(crate) trait McpDelegate: Send + Sync + 'static {
    fn server_name(&self) -> String;
    fn server_version(&self) -> String;
    fn instructions(&self) -> String;
    fn invalidate_pending_code_requests(&self);
    fn list_tools(&self) -> Vec<McpToolDefinition>;
    fn call_tool(
        &self,
        name: String,
        arguments: Value,
        client_session: Option<Arc<McpSessionHandle>>,
    ) -> BoxFuture<'static, McpToolResult>;
    fn list_resources(&self) -> Vec<McpResourceDefinition>;
    fn read_resource(&self, uri: String) -> BoxFuture<'static, Option<McpResourceContent>>;
    fn list_prompts(&self) -> Vec<McpPromptDefinition>;
    fn get_prompt(
        &self,
        name: String,
        arguments: HashMap<String, String>,
    ) -> BoxFuture<'static, Option<McpPromptResult>>;
}

type SessionCountCallback = Arc<dyn Fn(usize) + Send + Sync>;

struct RouteState {
    owner: Arc<McpHttpServer>,
    delegate: Arc<dyn McpDelegate>,
    token: RwLock<String>,
    closed: AtomicBool,
    generation: AtomicU64,
    in_flight_calls: AtomicUsize,
    next_listener_id: AtomicU64,
    sessions: Mutex<HashMap<String, Arc<McpSessionHandle>>>,
    on_session_count: SessionCountCallback,
}

impl RouteState {
    fn generation(&self) -> u64 {
        self.generation.load(Ordering::Acquire)
    }

    fn is_closed(&self) -> bool {
        self.closed.load(Ordering::Acquire)
    }

    async fn matches_token(&self, candidate: &str) -> bool {
        if self.is_closed() {
            return false;
        }
        let expected = self.token.read().await;
        constant_time_eq(candidate.as_bytes(), expected.as_bytes())
    }

    async fn evict_expired_sessions(&self) {
        let now = Instant::now();
        let snapshot: Vec<(String, Arc<McpSessionHandle>)> = {
            let guard = self.sessions.lock().await;
            guard.iter().map(|(k, v)| (k.clone(), v.clone())).collect()
        };
        let mut expired = Vec::new();
        for (id, session) in snapshot {
            if session.is_expired(now).await {
                expired.push(id);
            }
        }
        if expired.is_empty() {
            return;
        }
        let mut removed = Vec::new();
        let count = {
            let mut guard = self.sessions.lock().await;
            for id in expired {
                if let Some(session) = guard.remove(&id) {
                    removed.push(session);
                }
            }
            guard.len()
        };
        for session in removed {
            session.end().await;
        }
        (self.on_session_count)(count);
    }

    async fn clear_sessions(&self) {
        self.generation.fetch_add(1, Ordering::AcqRel);
        self.delegate.invalidate_pending_code_requests();
        let drained: Vec<Arc<McpSessionHandle>> = {
            let mut guard = self.sessions.lock().await;
            guard.drain().map(|(_, session)| session).collect()
        };
        for session in drained {
            session.end().await;
        }
        (self.on_session_count)(0);
    }

    async fn create_session(&self, protocol_version: String) -> Arc<McpSessionHandle> {
        let mut evicted: Option<Arc<McpSessionHandle>> = None;
        let id = random_session_id();
        let session = McpSessionHandle::new(id.clone(), protocol_version);

        // Snapshot outside or check timestamps carefully.
        loop {
            let current: Vec<(String, Arc<McpSessionHandle>)> = {
                let mut guard = self.sessions.lock().await;
                if guard.len() < MAX_SESSIONS {
                    guard.insert(id.clone(), session.clone());
                    let count = guard.len();
                    drop(guard);
                    if let Some(old) = evicted {
                        old.end().await;
                    }
                    (self.on_session_count)(count);
                    return session;
                }
                guard.iter().map(|(k, v)| (k.clone(), v.clone())).collect()
            };
            let mut oldest_id: Option<String> = None;
            let mut oldest_at = Instant::now();
            for (k, v) in current {
                let at = v.last_active_at().await;
                if oldest_id.is_none() || at < oldest_at {
                    oldest_id = Some(k);
                    oldest_at = at;
                }
            }
            let Some(victim_id) = oldest_id else {
                continue;
            };
            {
                let mut guard = self.sessions.lock().await;
                evicted = guard.remove(&victim_id);
                if guard.len() < MAX_SESSIONS {
                    guard.insert(id.clone(), session.clone());
                    let count = guard.len();
                    drop(guard);
                    if let Some(old) = evicted {
                        old.end().await;
                    }
                    (self.on_session_count)(count);
                    return session;
                }
            }
            if let Some(old) = evicted.take() {
                old.end().await;
            }
        }
    }

    async fn notify_tools_list_changed_async(&self) {
        if self.is_closed() {
            return;
        }
        let line = json!({
            "jsonrpc": "2.0",
            "method": "notifications/tools/list_changed",
        });
        let payload = Bytes::from(format!("event: message\ndata: {line}\n\n"));
        let sessions: Vec<Arc<McpSessionHandle>> = {
            let guard = self.sessions.lock().await;
            guard.values().cloned().collect()
        };
        for session in sessions {
            if !session.is_active() {
                continue;
            }
            let listeners: Vec<(u64, mpsc::Sender<Bytes>)> = {
                let guard = session.state.lock().await;
                guard
                    .sse_listeners
                    .iter()
                    .map(|(id, tx)| (*id, tx.clone()))
                    .collect()
            };
            for (lid, tx) in listeners {
                if tx.send(payload.clone()).await.is_err() {
                    let mut guard = session.state.lock().await;
                    guard.sse_listeners.remove(&lid);
                }
            }
        }
    }

    async fn active_session_count(&self) -> usize {
        self.sessions.lock().await.len()
    }
}

pub(crate) struct McpRouteHandle {
    state: Arc<RouteState>,
    port: u16,
}

impl McpRouteHandle {
    pub(crate) fn port(&self) -> u16 {
        let active = self.state.owner.active_port.load(Ordering::Acquire);
        if active != 0 {
            active
        } else {
            self.port
        }
    }

    #[allow(dead_code)]
    pub(crate) async fn active_session_count(&self) -> usize {
        self.state.active_session_count().await
    }

    pub(crate) async fn update_token(&self, token: String) -> Result<()> {
        let _op = self.state.owner.op_lock.lock().await;
        if self.state.is_closed() {
            return Ok(());
        }
        {
            let current = self.state.token.read().await;
            if *current == token {
                return Ok(());
            }
        }
        self.state
            .owner
            .check_token(&token, Some(&self.state))
            .await?;
        {
            let mut guard = self.state.token.write().await;
            *guard = token;
        }
        self.state.generation.fetch_add(1, Ordering::AcqRel);
        self.state.delegate.invalidate_pending_code_requests();
        let sessions: Vec<Arc<McpSessionHandle>> = {
            let guard = self.state.sessions.lock().await;
            guard.values().cloned().collect()
        };
        for session in sessions {
            session.close_sse_listeners().await;
        }
        Ok(())
    }

    pub(crate) async fn notify_tools_list_changed(&self) {
        self.state.notify_tools_list_changed_async().await;
    }

    pub(crate) async fn close(&self) {
        if self.state.closed.swap(true, Ordering::AcqRel) {
            return;
        }
        self.state.clear_sessions().await;
        self.state.owner.remove_route(&self.state).await;
    }
}

struct ListenerHandle {
    port: u16,
    shutdown_tx: Option<oneshot::Sender<()>>,
    join: Option<JoinHandle<()>>,
}

impl ListenerHandle {
    async fn stop(mut self) {
        if let Some(tx) = self.shutdown_tx.take() {
            let _ = tx.send(());
        }
        if let Some(join) = self.join.take() {
            let _ = join.await;
        }
    }
}

struct ServerInner {
    listener: Option<ListenerHandle>,
    routes: Vec<Arc<RouteState>>,
}

pub(crate) struct McpHttpServer {
    op_lock: Mutex<()>,
    inner: RwLock<ServerInner>,
    active_port: AtomicU16,
}

impl McpHttpServer {
    pub(crate) fn new() -> Arc<Self> {
        Arc::new(Self {
            op_lock: Mutex::new(()),
            inner: RwLock::new(ServerInner {
                listener: None,
                routes: Vec::new(),
            }),
            active_port: AtomicU16::new(0),
        })
    }

    pub(crate) async fn bound_port(&self) -> Option<u16> {
        self.inner.read().await.listener.as_ref().map(|l| l.port)
    }

    pub(crate) async fn register_route(
        self: &Arc<Self>,
        port: u16,
        token: String,
        delegate: Arc<dyn McpDelegate>,
        on_session_count: SessionCountCallback,
    ) -> Result<Arc<McpRouteHandle>> {
        let _op = self.op_lock.lock().await;
        self.check_token(&token, None).await?;

        let actual_port = {
            let mut inner = self.inner.write().await;
            if let Some(listener) = &inner.listener {
                if port != 0 && listener.port != port {
                    bail!("MCP 端口已变更，请重试");
                }
                listener.port
            } else {
                let tcp = bind_loopback(port).await?;
                let bound = tcp.local_addr()?.port();
                let handle = self.spawn_accept_loop(tcp, bound);
                inner.listener = Some(handle);
                self.active_port.store(bound, Ordering::Release);
                bound
            }
        };

        let route = Arc::new(RouteState {
            owner: self.clone(),
            delegate,
            token: RwLock::new(token),
            closed: AtomicBool::new(false),
            generation: AtomicU64::new(0),
            in_flight_calls: AtomicUsize::new(0),
            next_listener_id: AtomicU64::new(1),
            sessions: Mutex::new(HashMap::new()),
            on_session_count,
        });

        self.inner.write().await.routes.push(route.clone());
        Ok(Arc::new(McpRouteHandle {
            state: route,
            port: actual_port,
        }))
    }

    pub(crate) async fn change_port(self: &Arc<Self>, new_port: u16) -> Result<Option<u16>> {
        let _op = self.op_lock.lock().await;
        let current_port = self.inner.read().await.listener.as_ref().map(|l| l.port);
        let Some(old_port) = current_port else {
            return Ok(None);
        };
        if new_port != 0 && old_port == new_port {
            return Ok(Some(old_port));
        }

        let next_tcp = bind_loopback(new_port).await?;
        let bound_port = next_tcp.local_addr()?.port();
        let next_handle = self.spawn_accept_loop(next_tcp, bound_port);

        let (prev_handle, routes) = {
            let mut inner = self.inner.write().await;
            let prev = inner.listener.replace(next_handle);
            self.active_port.store(bound_port, Ordering::Release);
            let routes = inner.routes.clone();
            (prev, routes)
        };

        for route in routes {
            route.clear_sessions().await;
        }
        if let Some(prev) = prev_handle {
            prev.stop().await;
        }
        Ok(Some(bound_port))
    }

    pub(crate) async fn shutdown(&self) {
        let _op = self.op_lock.lock().await;
        let (listener, routes) = {
            let mut inner = self.inner.write().await;
            for route in &inner.routes {
                route.closed.store(true, Ordering::Release);
            }
            self.active_port.store(0, Ordering::Release);
            (inner.listener.take(), std::mem::take(&mut inner.routes))
        };
        for route in routes {
            route.clear_sessions().await;
        }
        if let Some(listener) = listener {
            listener.stop().await;
        }
    }

    async fn remove_route(&self, target: &Arc<RouteState>) {
        let _op = self.op_lock.lock().await;
        let listener_to_stop = {
            let mut inner = self.inner.write().await;
            inner.routes.retain(|r| !Arc::ptr_eq(r, target));
            if inner.routes.is_empty() {
                self.active_port.store(0, Ordering::Release);
                inner.listener.take()
            } else {
                None
            }
        };
        if let Some(listener) = listener_to_stop {
            listener.stop().await;
        }
    }

    async fn check_token(&self, token: &str, exclude: Option<&Arc<RouteState>>) -> Result<()> {
        if token.is_empty() {
            bail!("MCP 令牌无效或重复，请重置令牌");
        }
        let routes = {
            let inner = self.inner.read().await;
            inner.routes.clone()
        };
        for route in routes {
            if exclude.is_some_and(|ex| Arc::ptr_eq(&route, ex)) || route.is_closed() {
                continue;
            }
            let existing = route.token.read().await;
            if *existing == token {
                bail!("MCP 令牌无效或重复，请重置令牌");
            }
        }
        Ok(())
    }

    fn spawn_accept_loop(self: &Arc<Self>, tcp: TcpListener, port: u16) -> ListenerHandle {
        let (shutdown_tx, mut shutdown_rx) = oneshot::channel();
        let server = self.clone();
        let connection_cancel = CancellationToken::new();
        let loop_cancel = connection_cancel.clone();

        let join = tokio::spawn(async move {
            loop {
                tokio::select! {
                    biased;
                    _ = &mut shutdown_rx => break,
                    accepted = tcp.accept() => {
                        match accepted {
                            Ok((stream, _)) => {
                                let srv = server.clone();
                                let io = TokioIo::new(stream);
                                let conn_token = loop_cancel.child_token();
                                tokio::spawn(async move {
                                    let service = service_fn(move |req| {
                                        let srv = srv.clone();
                                        async move { Ok::<_, Infallible>(srv.handle_http(req, port).await) }
                                    });
                                    let conn = http1::Builder::new().serve_connection(io, service);
                                    tokio::pin!(conn);
                                    tokio::select! {
                                        _ = conn_token.cancelled() => {
                                            conn.as_mut().graceful_shutdown();
                                            let _ = tokio::time::timeout(Duration::from_millis(200), conn).await;
                                        }
                                        res = &mut conn => {
                                            if let Err(err) = res {
                                                tracing::debug!("MCP HTTP connection ended: {err}");
                                            }
                                        }
                                    }
                                });
                            }
                            Err(err) => {
                                tracing::warn!("MCP accept error: {err}");
                                tokio::time::sleep(Duration::from_millis(50)).await;
                            }
                        }
                    }
                }
            }
            loop_cancel.cancel();
        });

        ListenerHandle {
            port,
            shutdown_tx: Some(shutdown_tx),
            join: Some(join),
        }
    }

    async fn handle_http(&self, req: Request<Incoming>, server_port: u16) -> Response<HttpBody> {
        let path = req.uri().path().to_owned();
        if path != MCP_PATH && path != MCP_PATH_SLASH {
            drain_small_body(req.into_body()).await;
            return json_response(
                StatusCode::NOT_FOUND,
                &json!({ "error": "Not Found" }),
                true,
            );
        }

        let current_port = self.bound_port().await;
        if current_port != Some(server_port)
            || !is_allowed_host(header_str(req.headers(), HOST), server_port)
            || !is_allowed_origin(header_str(req.headers(), ORIGIN))
        {
            drain_small_body(req.into_body()).await;
            return json_response(
                StatusCode::FORBIDDEN,
                &json!({
                    "jsonrpc": "2.0",
                    "error": {
                        "code": -32003,
                        "message": "Forbidden: non-loopback Host or Origin header."
                    },
                    "id": Value::Null,
                }),
                true,
            );
        }

        let Some(route) = self
            .authorize(header_str(req.headers(), AUTHORIZATION))
            .await
        else {
            drain_small_body(req.into_body()).await;
            let mut resp = json_response(
                StatusCode::UNAUTHORIZED,
                &json!({
                    "jsonrpc": "2.0",
                    "error": {
                        "code": -32001,
                        "message": "Unauthorized: valid Bearer token required."
                    },
                    "id": Value::Null,
                }),
                true,
            );
            resp.headers_mut().insert(
                WWW_AUTHENTICATE,
                hyper::header::HeaderValue::from_static("Bearer realm=\"PagaShell MCP\""),
            );
            return resp;
        };

        route.evict_expired_sessions().await;

        match *req.method() {
            Method::POST => handle_post(route, req).await,
            Method::GET => handle_get_sse(route, req).await,
            Method::DELETE => handle_delete(route, req).await,
            _ => {
                drain_small_body(req.into_body()).await;
                let mut resp = json_response(
                    StatusCode::METHOD_NOT_ALLOWED,
                    &json!({ "error": "Method Not Allowed" }),
                    true,
                );
                resp.headers_mut().insert(
                    ALLOW,
                    hyper::header::HeaderValue::from_static("POST, GET, DELETE"),
                );
                resp
            }
        }
    }

    async fn authorize(&self, auth_header: Option<&str>) -> Option<Arc<RouteState>> {
        let header = auth_header?;
        let mut parts = header.split_whitespace();
        let scheme = parts.next()?;
        let token = parts.next()?;
        if parts.next().is_some() || !scheme.eq_ignore_ascii_case("bearer") {
            return None;
        }
        let routes = {
            let inner = self.inner.read().await;
            inner.routes.clone()
        };
        let mut matched: Option<Arc<RouteState>> = None;
        for route in routes {
            if route.matches_token(token).await {
                matched = Some(route);
            }
        }
        matched
    }
}

async fn drain_small_body(mut body: Incoming) {
    let mut drained = 0usize;
    let _ = tokio::time::timeout(Duration::from_millis(100), async {
        while drained < 64 * 1024 {
            match body.frame().await {
                Some(Ok(frame)) => {
                    if let Some(chunk) = frame.data_ref() {
                        drained = drained.saturating_add(chunk.len());
                    }
                }
                _ => break,
            }
        }
    })
    .await;
}

async fn bind_loopback(port: u16) -> Result<TcpListener> {
    match TcpListener::bind(("127.0.0.1", port)).await {
        Ok(listener) => Ok(listener),
        Err(err) => {
            tracing::debug!("MCP bind 127.0.0.1:{port} failed: {err}");
            bail!("MCP 服务端口已被占用或无权监听，请更换端口后重试");
        }
    }
}

async fn handle_post(route: Arc<RouteState>, req: Request<Incoming>) -> Response<HttpBody> {
    let generation = route.generation();
    let revoked = || {
        json_response(
            StatusCode::UNAUTHORIZED,
            &json!({ "error": "MCP authorization changed." }),
            true,
        )
    };
    let session_id_header = header_str(req.headers(), HEADER_MCP_SESSION_ID)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(ToOwned::to_owned);

    let Some(bytes) = read_body_bounded(req.into_body()).await else {
        if route.is_closed() || route.generation() != generation {
            return revoked();
        }
        return json_response(
            StatusCode::PAYLOAD_TOO_LARGE,
            &json!({
                "jsonrpc": "2.0",
                "error": { "code": -32600, "message": "Request body exceeds 4 MiB." },
                "id": Value::Null,
            }),
            true,
        );
    };
    if route.is_closed() || route.generation() != generation {
        return revoked();
    }

    let decoded: Value = match serde_json::from_slice(&bytes) {
        Ok(val) => val,
        Err(_) => {
            return json_response(
                StatusCode::BAD_REQUEST,
                &json!({
                    "jsonrpc": "2.0",
                    "error": { "code": -32700, "message": "Parse error: invalid JSON." },
                    "id": Value::Null,
                }),
                false,
            );
        }
    };

    let (is_batch, messages) = match decoded {
        Value::Array(items) => (true, items),
        Value::Object(obj) => (false, vec![Value::Object(obj)]),
        _ => (false, Vec::new()),
    };
    if messages.is_empty() {
        return json_response(
            StatusCode::BAD_REQUEST,
            &json!({
                "jsonrpc": "2.0",
                "error": { "code": -32600, "message": "Invalid Request." },
                "id": Value::Null,
            }),
            false,
        );
    }

    let mut active_session: Option<Arc<McpSessionHandle>> = None;
    if let Some(sid) = session_id_header {
        let found = {
            let guard = route.sessions.lock().await;
            guard.get(&sid).cloned()
        };
        let Some(sess) = found else {
            return json_response(
                StatusCode::NOT_FOUND,
                &json!({
                    "jsonrpc": "2.0",
                    "error": {
                        "code": -32000,
                        "message": "Unknown or expired MCP session. Re-initialize."
                    },
                    "id": Value::Null,
                }),
                false,
            );
        };
        sess.touch().await;
        active_session = Some(sess);
    }

    let mut created_session_id: Option<String> = None;
    let mut responses: Vec<Value> = Vec::new();
    for raw in messages {
        let Value::Object(obj) = raw else {
            responses.push(rpc_error(&Value::Null, -32600, "Invalid Request."));
            continue;
        };
        let (payload, created) = dispatch_json_rpc(&route, obj, active_session.clone()).await;
        if route.is_closed() || route.generation() != generation {
            return revoked();
        }
        if active_session.as_ref().is_some_and(|s| !s.is_active()) {
            return json_response(
                StatusCode::NOT_FOUND,
                &json!({ "error": "Unknown or expired MCP session." }),
                true,
            );
        }
        if let Some(sess) = created {
            created_session_id = Some(sess.id.clone());
            if active_session.is_none() {
                active_session = Some(sess);
            }
        }
        if let Some(item) = payload {
            responses.push(item);
        }
    }

    let effective_session_id = created_session_id.or_else(|| active_session.map(|s| s.id.clone()));
    if responses.is_empty() {
        let mut resp = Response::builder()
            .status(StatusCode::ACCEPTED)
            .header(CACHE_CONTROL, "no-store")
            .header(HEADER_X_CONTENT_TYPE_OPTIONS, "nosniff")
            .body(empty_body())
            .unwrap();
        if let Some(sid) = effective_session_id {
            if let Ok(val) = hyper::header::HeaderValue::from_str(&sid) {
                resp.headers_mut().insert(HEADER_MCP_SESSION_ID, val);
            }
        }
        return resp;
    }

    let body = if is_batch {
        Value::Array(responses)
    } else {
        responses.into_iter().next().unwrap_or(Value::Null)
    };
    let mut resp = json_response(StatusCode::OK, &body, false);
    if let Some(sid) = effective_session_id {
        if let Ok(val) = hyper::header::HeaderValue::from_str(&sid) {
            resp.headers_mut().insert(HEADER_MCP_SESSION_ID, val);
        }
    }
    resp
}

async fn handle_get_sse(route: Arc<RouteState>, req: Request<Incoming>) -> Response<HttpBody> {
    let accept = header_str(req.headers(), ACCEPT).unwrap_or("");
    if !accept.to_ascii_lowercase().contains("text/event-stream") {
        let mut resp = json_response(
            StatusCode::METHOD_NOT_ALLOWED,
            &json!({ "error": "Accept: text/event-stream required for GET /mcp." }),
            false,
        );
        resp.headers_mut().insert(
            ALLOW,
            hyper::header::HeaderValue::from_static("POST, GET, DELETE"),
        );
        return resp;
    }
    let Some(sid) = header_str(req.headers(), HEADER_MCP_SESSION_ID)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(ToOwned::to_owned)
    else {
        return json_response(
            StatusCode::BAD_REQUEST,
            &json!({ "error": "Missing MCP-Session-Id header." }),
            false,
        );
    };
    let session = {
        let guard = route.sessions.lock().await;
        guard.get(&sid).cloned()
    };
    let Some(session) = session else {
        return json_response(
            StatusCode::NOT_FOUND,
            &json!({ "error": "Unknown or expired MCP session." }),
            false,
        );
    };
    session.touch().await;

    let (tx, rx) = mpsc::channel::<Bytes>(32);
    let _ = tx.try_send(Bytes::from_static(b": connected\n\n"));
    let listener_id = route.next_listener_id.fetch_add(1, Ordering::Relaxed);
    {
        let mut guard = session.state.lock().await;
        guard.sse_listeners.insert(listener_id, tx.clone());
    }

    let route_ka = route.clone();
    let session_ka = session.clone();
    tokio::spawn(async move {
        let mut interval = tokio::time::interval(SSE_KEEPALIVE_INTERVAL);
        interval.tick().await;
        loop {
            tokio::select! {
                _ = tx.closed() => break,
                _ = interval.tick() => {
                    if route_ka.is_closed() || !session_ka.is_active() {
                        break;
                    }
                    if tx.send(Bytes::from_static(b": keepalive\n\n")).await.is_err() {
                        break;
                    }
                }
            }
        }
        let mut guard = session_ka.state.lock().await;
        guard.sse_listeners.remove(&listener_id);
    });

    let body: HttpBody = Box::pin(SseStreamBody {
        rx,
        listener_id,
        session: session.clone(),
        cleaned: false,
    });
    let mut resp = Response::builder()
        .status(StatusCode::OK)
        .header(CONTENT_TYPE, "text/event-stream; charset=utf-8")
        .header(CACHE_CONTROL, "no-cache")
        .header(CONNECTION, "keep-alive")
        .header(HEADER_X_CONTENT_TYPE_OPTIONS, "nosniff")
        .body(body)
        .unwrap();
    if let Ok(val) = hyper::header::HeaderValue::from_str(&session.id) {
        resp.headers_mut().insert(HEADER_MCP_SESSION_ID, val);
    }
    resp
}

struct SseStreamBody {
    rx: mpsc::Receiver<Bytes>,
    listener_id: u64,
    session: Arc<McpSessionHandle>,
    cleaned: bool,
}

impl Body for SseStreamBody {
    type Data = Bytes;
    type Error = Infallible;

    fn poll_frame(
        mut self: Pin<&mut Self>,
        cx: &mut TaskContext<'_>,
    ) -> Poll<Option<std::result::Result<Frame<Self::Data>, Self::Error>>> {
        match Pin::new(&mut self.rx).poll_recv(cx) {
            Poll::Ready(Some(chunk)) => Poll::Ready(Some(Ok(Frame::data(chunk)))),
            Poll::Ready(None) => Poll::Ready(None),
            Poll::Pending => Poll::Pending,
        }
    }
}

impl Drop for SseStreamBody {
    fn drop(&mut self) {
        if self.cleaned {
            return;
        }
        self.cleaned = true;
        let session = self.session.clone();
        let lid = self.listener_id;
        let removed_sync = match session.state.try_lock() {
            Ok(mut guard) => {
                guard.sse_listeners.remove(&lid);
                true
            }
            Err(_) => false,
        };
        if !removed_sync {
            if let Ok(handle) = tokio::runtime::Handle::try_current() {
                handle.spawn(async move {
                    session.state.lock().await.sse_listeners.remove(&lid);
                });
            }
        }
    }
}

async fn handle_delete(route: Arc<RouteState>, req: Request<Incoming>) -> Response<HttpBody> {
    let Some(sid) = header_str(req.headers(), HEADER_MCP_SESSION_ID)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(ToOwned::to_owned)
    else {
        return json_response(
            StatusCode::BAD_REQUEST,
            &json!({ "error": "Missing MCP-Session-Id header." }),
            false,
        );
    };
    let (removed, remaining) = {
        let mut guard = route.sessions.lock().await;
        (guard.remove(&sid), guard.len())
    };
    let Some(session) = removed else {
        return json_response(
            StatusCode::NOT_FOUND,
            &json!({ "error": "Unknown or expired MCP session." }),
            false,
        );
    };
    session.end().await;
    (route.on_session_count)(remaining);

    Response::builder()
        .status(StatusCode::NO_CONTENT)
        .header(CACHE_CONTROL, "no-store")
        .header(HEADER_X_CONTENT_TYPE_OPTIONS, "nosniff")
        .body(empty_body())
        .unwrap()
}

struct InFlightGuard<'a>(&'a AtomicUsize);

impl Drop for InFlightGuard<'_> {
    fn drop(&mut self) {
        self.0.fetch_sub(1, Ordering::AcqRel);
    }
}

async fn dispatch_json_rpc(
    route: &Arc<RouteState>,
    message: Map<String, Value>,
    active_session: Option<Arc<McpSessionHandle>>,
) -> (Option<Value>, Option<Arc<McpSessionHandle>>) {
    let id = message.get("id").cloned();
    let has_id = id.is_some();
    let method = message.get("method").and_then(Value::as_str);
    let jsonrpc = message.get("jsonrpc").and_then(Value::as_str);

    if jsonrpc != Some("2.0") || method.is_none_or(str::is_empty) {
        let err = id
            .as_ref()
            .map(|id_val| rpc_error(id_val, -32600, "Invalid JSON-RPC request."));
        return (err, None);
    }
    let method = method.unwrap();

    let params = match message.get("params") {
        None | Some(Value::Null) => Value::Object(Map::new()),
        Some(Value::Object(map)) => Value::Object(map.clone()),
        Some(_) => {
            let err = id
                .as_ref()
                .map(|id_val| rpc_error(id_val, -32602, "Invalid params: expected object."));
            return (err, None);
        }
    };

    if !has_id {
        return (None, None);
    }
    let id_val = id.unwrap();

    match method {
        "initialize" => {
            let requested = params.get("protocolVersion").and_then(Value::as_str);
            let negotiated = requested
                .filter(|v| SUPPORTED_PROTOCOL_VERSIONS.contains(v))
                .unwrap_or(SUPPORTED_PROTOCOL_VERSIONS[0])
                .to_owned();
            let session = route.create_session(negotiated.clone()).await;
            let result = json!({
                "protocolVersion": negotiated,
                "capabilities": {
                    "tools": { "listChanged": true },
                    "resources": {},
                    "prompts": {},
                },
                "serverInfo": {
                    "name": route.delegate.server_name(),
                    "version": route.delegate.server_version(),
                },
                "instructions": route.delegate.instructions(),
            });
            (Some(rpc_result(&id_val, result)), Some(session))
        }
        "ping" => (Some(rpc_result(&id_val, json!({}))), None),
        "tools/list" => {
            let tools = route.delegate.list_tools();
            (Some(rpc_result(&id_val, json!({ "tools": tools }))), None)
        }
        "tools/call" => {
            let name = params
                .get("name")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty());
            let args_ok = matches!(params.get("arguments"), None | Some(Value::Object(_)));
            if name.is_none() || !args_ok {
                return (
                    Some(rpc_error(
                        &id_val,
                        -32602,
                        "Invalid params: tool name and object arguments required.",
                    )),
                    None,
                );
            }
            let mut acquired = true;
            let mut curr = route.in_flight_calls.load(Ordering::Acquire);
            loop {
                if curr >= MAX_CONCURRENT_CALLS {
                    acquired = false;
                    break;
                }
                match route.in_flight_calls.compare_exchange_weak(
                    curr,
                    curr + 1,
                    Ordering::AcqRel,
                    Ordering::Acquire,
                ) {
                    Ok(_) => break,
                    Err(actual) => curr = actual,
                }
            }
            if !acquired {
                return (
                    Some(rpc_error(
                        &id_val,
                        -32000,
                        "Server busy: too many concurrent MCP tool calls.",
                    )),
                    None,
                );
            }
            let _guard = InFlightGuard(&route.in_flight_calls);
            let args = params
                .get("arguments")
                .cloned()
                .unwrap_or_else(|| Value::Object(Map::new()));
            let result = route
                .delegate
                .call_tool(name.unwrap().to_owned(), args, active_session)
                .await;
            let mut map = Map::new();
            map.insert(
                "content".into(),
                json!([{ "type": "text", "text": result.text }]),
            );
            if let Some(structured) = result.structured_content {
                map.insert("structuredContent".into(), structured);
            }
            if result.is_error {
                map.insert("isError".into(), Value::Bool(true));
            }
            (Some(rpc_result(&id_val, Value::Object(map))), None)
        }
        "resources/list" => {
            let resources = route.delegate.list_resources();
            (
                Some(rpc_result(&id_val, json!({ "resources": resources }))),
                None,
            )
        }
        "resources/read" => {
            let Some(uri) = params
                .get("uri")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
            else {
                return (
                    Some(rpc_error(
                        &id_val,
                        -32602,
                        "Invalid params: uri is required.",
                    )),
                    None,
                );
            };
            match route.delegate.read_resource(uri.to_owned()).await {
                Some(content) => (
                    Some(rpc_result(&id_val, json!({ "contents": [content] }))),
                    None,
                ),
                None => (
                    Some(rpc_error(
                        &id_val,
                        -32002,
                        &format!("Resource not found: {uri}"),
                    )),
                    None,
                ),
            }
        }
        "prompts/list" => {
            let prompts = route.delegate.list_prompts();
            (
                Some(rpc_result(&id_val, json!({ "prompts": prompts }))),
                None,
            )
        }
        "prompts/get" => {
            let Some(name) = params
                .get("name")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
            else {
                return (
                    Some(rpc_error(
                        &id_val,
                        -32602,
                        "Invalid params: prompt name required.",
                    )),
                    None,
                );
            };
            let args_val = params.get("arguments");
            if let Some(v) = args_val {
                if !v.is_object() {
                    return (
                        Some(rpc_error(
                            &id_val,
                            -32602,
                            "Invalid params: prompt name required.",
                        )),
                        None,
                    );
                }
            }
            let mut string_args = HashMap::new();
            if let Some(Value::Object(map)) = args_val {
                for (k, v) in map {
                    match v {
                        Value::Null => {}
                        Value::String(s) => {
                            string_args.insert(k.clone(), s.clone());
                        }
                        other => {
                            string_args.insert(k.clone(), other.to_string());
                        }
                    }
                }
            }
            match route
                .delegate
                .get_prompt(name.to_owned(), string_args)
                .await
            {
                Some(prompt) => (
                    Some(rpc_result(&id_val, serde_json::to_value(prompt).unwrap())),
                    None,
                ),
                None => (
                    Some(rpc_error(
                        &id_val,
                        -32602,
                        &format!("Unknown prompt: {name}"),
                    )),
                    None,
                ),
            }
        }
        other => (
            Some(rpc_error(
                &id_val,
                -32601,
                &format!("Method not found: {other}"),
            )),
            None,
        ),
    }
}

async fn read_body_bounded(mut body: Incoming) -> Option<Vec<u8>> {
    let mut out = Vec::new();
    while let Some(frame_res) = body.frame().await {
        let Ok(frame) = frame_res else {
            return None;
        };
        if let Some(chunk) = frame.data_ref() {
            if out.len().saturating_add(chunk.len()) > MAX_BODY_BYTES {
                return None;
            }
            out.extend_from_slice(chunk);
        }
    }
    Some(out)
}

fn header_str(headers: &HeaderMap, name: impl hyper::header::AsHeaderName) -> Option<&str> {
    headers.get(name).and_then(|v| v.to_str().ok())
}

fn is_allowed_host(host_header: Option<&str>, port: u16) -> bool {
    let Some(raw) = host_header else {
        return true;
    };
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return true;
    }
    let normalized = trimmed.to_ascii_lowercase();
    normalized == "127.0.0.1"
        || normalized == "localhost"
        || normalized == format!("127.0.0.1:{port}")
        || normalized == format!("localhost:{port}")
}

fn is_allowed_origin(origin_header: Option<&str>) -> bool {
    let Some(raw) = origin_header else {
        return true;
    };
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return true;
    }
    let lower = trimmed.to_ascii_lowercase();
    let rest = if let Some(r) = lower.strip_prefix("http://") {
        r
    } else if let Some(r) = lower.strip_prefix("https://") {
        r
    } else {
        return false;
    };
    let authority = rest.split(['/', '?', '#']).next().unwrap_or("");
    if authority.is_empty() || authority.contains('@') {
        return false;
    }
    let (host, port_part) = match authority.split_once(':') {
        Some((h, p)) => (h, Some(p)),
        None => (authority, None),
    };
    if host != "127.0.0.1" && host != "localhost" {
        return false;
    }
    match port_part {
        None => true,
        Some(p) => !p.is_empty() && p.parse::<u16>().is_ok(),
    }
}

fn constant_time_eq(a: &[u8], b: &[u8]) -> bool {
    !b.is_empty() && a.len() == b.len() && bool::from(a.ct_eq(b))
}

fn random_session_id() -> String {
    let mut bytes = [0u8; 24];
    getrandom::fill(&mut bytes).expect("OS CSPRNG unavailable");
    base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(bytes)
}

fn rpc_result(id: &Value, result: Value) -> Value {
    json!({
        "jsonrpc": "2.0",
        "id": id,
        "result": result,
    })
}

fn rpc_error(id: &Value, code: i64, message: &str) -> Value {
    json!({
        "jsonrpc": "2.0",
        "id": id,
        "error": { "code": code, "message": message },
    })
}

fn json_response(status: StatusCode, body: &Value, close_connection: bool) -> Response<HttpBody> {
    let encoded = serde_json::to_vec(body).unwrap_or_else(|_| b"{}".to_vec());
    let mut builder = Response::builder()
        .status(status)
        .header(CONTENT_TYPE, "application/json; charset=utf-8")
        .header(CACHE_CONTROL, "no-store")
        .header(HEADER_X_CONTENT_TYPE_OPTIONS, "nosniff");
    if close_connection {
        builder = builder.header(CONNECTION, "close");
    }
    builder.body(full_body(encoded)).unwrap()
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
    use tokio::net::TcpStream;

    struct DummyDelegate {
        name: String,
        tools: RwLock<Vec<McpToolDefinition>>,
        invalidated: AtomicUsize,
        active_sessions_seen: Mutex<Vec<bool>>,
    }

    impl DummyDelegate {
        fn new(name: &str, tool_name: &str) -> Arc<Self> {
            Arc::new(Self {
                name: name.into(),
                tools: RwLock::new(vec![McpToolDefinition {
                    name: tool_name.into(),
                    description: "dummy tool".into(),
                    input_schema: json!({ "type": "object" }),
                    annotations: McpToolAnnotations {
                        read_only_hint: true,
                        destructive_hint: false,
                        idempotent_hint: true,
                        open_world_hint: false,
                    },
                }]),
                invalidated: AtomicUsize::new(0),
                active_sessions_seen: Mutex::new(Vec::new()),
            })
        }
    }

    impl McpDelegate for DummyDelegate {
        fn server_name(&self) -> String {
            self.name.clone()
        }
        fn server_version(&self) -> String {
            "1.0.0".into()
        }
        fn instructions(&self) -> String {
            format!("instructions for {}", self.name)
        }
        fn invalidate_pending_code_requests(&self) {
            self.invalidated.fetch_add(1, Ordering::Relaxed);
        }
        fn list_tools(&self) -> Vec<McpToolDefinition> {
            self.tools.try_read().map(|g| g.clone()).unwrap_or_default()
        }
        fn call_tool(
            &self,
            name: String,
            arguments: Value,
            client_session: Option<Arc<McpSessionHandle>>,
        ) -> BoxFuture<'static, McpToolResult> {
            let active = client_session.as_ref().is_some_and(|s| s.is_active());
            let seen = self.active_sessions_seen.try_lock().ok().map(|mut g| {
                g.push(active);
            });
            let _ = seen;
            Box::pin(async move {
                McpToolResult {
                    text: json!({ "tool": name, "args": arguments }).to_string(),
                    is_error: false,
                    structured_content: None,
                }
            })
        }
        fn list_resources(&self) -> Vec<McpResourceDefinition> {
            vec![McpResourceDefinition {
                uri: "pagashell://test".into(),
                name: "Test".into(),
                description: "desc".into(),
                mime_type: "text/plain".into(),
            }]
        }
        fn read_resource(&self, uri: String) -> BoxFuture<'static, Option<McpResourceContent>> {
            Box::pin(async move {
                (uri == "pagashell://test").then(|| McpResourceContent {
                    uri,
                    mime_type: "text/plain".into(),
                    text: "hello".into(),
                })
            })
        }
        fn list_prompts(&self) -> Vec<McpPromptDefinition> {
            vec![McpPromptDefinition {
                name: "ops_test".into(),
                description: "desc".into(),
                arguments: vec![],
            }]
        }
        fn get_prompt(
            &self,
            name: String,
            arguments: HashMap<String, String>,
        ) -> BoxFuture<'static, Option<McpPromptResult>> {
            Box::pin(async move {
                (name == "ops_test").then(|| McpPromptResult {
                    description: "desc".into(),
                    messages: vec![McpPromptMessage {
                        role: "user".into(),
                        text: format!("prompt {:?}", arguments.get("target")),
                    }],
                })
            })
        }
    }

    async fn raw_http(
        port: u16,
        method: &str,
        path: &str,
        headers: &[(&str, &str)],
        body: Option<&str>,
    ) -> (u16, String, String) {
        let mut stream = TcpStream::connect(("127.0.0.1", port)).await.unwrap();
        let body_bytes = body.map(str::as_bytes).unwrap_or(&[]);
        let mut req =
            format!("{method} {path} HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nConnection: close\r\n");
        let mut has_host = false;
        for (k, v) in headers {
            if k.eq_ignore_ascii_case("host") {
                has_host = true;
                continue;
            }
            req.push_str(&format!("{k}: {v}\r\n"));
        }
        if has_host {
            let custom_host = headers
                .iter()
                .find(|(k, _)| k.eq_ignore_ascii_case("host"))
                .unwrap()
                .1;
            req =
                format!("{method} {path} HTTP/1.1\r\nHost: {custom_host}\r\nConnection: close\r\n");
            for (k, v) in headers {
                if !k.eq_ignore_ascii_case("host") {
                    req.push_str(&format!("{k}: {v}\r\n"));
                }
            }
        }
        if body.is_some() {
            req.push_str(&format!("Content-Length: {}\r\n", body_bytes.len()));
        }
        req.push_str("\r\n");
        let mut payload = req.into_bytes();
        payload.extend_from_slice(body_bytes);
        stream.write_all(&payload).await.unwrap();
        let mut buf = Vec::new();
        stream.read_to_end(&mut buf).await.unwrap();
        let raw = String::from_utf8_lossy(&buf).into_owned();
        let (head, body_out) = raw.split_once("\r\n\r\n").unwrap_or((&raw, ""));
        let status = head
            .lines()
            .next()
            .and_then(|l| l.split_whitespace().nth(1))
            .and_then(|s| s.parse::<u16>().ok())
            .unwrap_or(0);
        (status, head.to_owned(), body_out.to_owned())
    }

    fn extract_header(head: &str, name: &str) -> Option<String> {
        head.lines().find_map(|line| {
            let (k, v) = line.split_once(':')?;
            k.trim()
                .eq_ignore_ascii_case(name)
                .then(|| v.trim().to_owned())
        })
    }

    #[tokio::test]
    async fn multiplexes_tokens_enforces_security_sse_and_port_change() {
        let server = McpHttpServer::new();
        let ops = DummyDelegate::new("pagashell", "list_sessions");
        let proj = DummyDelegate::new("pagacode_abcd1234", "project_status");
        let counts = Arc::new(AtomicUsize::new(0));
        let counts_cb = counts.clone();

        let route_ops = server
            .register_route(
                0,
                "token-ops-1".into(),
                ops.clone(),
                Arc::new(move |n| counts_cb.store(n, Ordering::Relaxed)),
            )
            .await
            .unwrap();
        let port = route_ops.port();

        // Duplicate token rejected.
        assert!(server
            .register_route(port, "token-ops-1".into(), proj.clone(), Arc::new(|_| {}))
            .await
            .is_err());

        let route_proj = server
            .register_route(port, "token-proj-1".into(), proj.clone(), Arc::new(|_| {}))
            .await
            .unwrap();

        // DNS rebinding Host / Origin checks.
        let (status, _, _) = raw_http(
            port,
            "POST",
            "/mcp",
            &[
                ("Host", "evil.example.com"),
                ("Authorization", "Bearer token-ops-1"),
            ],
            Some("{}"),
        )
        .await;
        assert_eq!(status, 403);

        let (status, _, _) = raw_http(
            port,
            "POST",
            "/mcp",
            &[
                ("Origin", "https://localhost.evil.com"),
                ("Authorization", "Bearer token-ops-1"),
            ],
            Some("{}"),
        )
        .await;
        assert_eq!(status, 403);

        // Unauthorized without valid Bearer token.
        let (status, head, _) = raw_http(port, "POST", "/mcp", &[], Some("{}")).await;
        assert_eq!(status, 401);
        assert!(extract_header(&head, "WWW-Authenticate").is_some());

        // Initialize Ops vs Project routes cleanly isolate serverInfo and tools/list.
        let init_req = r#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}"#;
        let (status, head, body) = raw_http(
            port,
            "POST",
            "/mcp",
            &[("Authorization", "Bearer token-ops-1")],
            Some(init_req),
        )
        .await;
        assert_eq!(status, 200);
        let ops_sid = extract_header(&head, "MCP-Session-Id").unwrap();
        let init_json: Value = serde_json::from_str(&body).unwrap();
        assert_eq!(init_json["result"]["serverInfo"]["name"], "pagashell");
        assert_eq!(counts.load(Ordering::Relaxed), 1);

        let (status, _, body) = raw_http(
            port,
            "POST",
            "/mcp/",
            &[("Authorization", "Bearer token-proj-1")],
            Some(init_req),
        )
        .await;
        assert_eq!(status, 200);
        let proj_json: Value = serde_json::from_str(&body).unwrap();
        assert_eq!(
            proj_json["result"]["serverInfo"]["name"],
            "pagacode_abcd1234"
        );

        // Batch with notification + tools/call.
        let batch_req = r#"[
            {"jsonrpc":"2.0","method":"notifications/initialized"},
            {"jsonrpc":"2.0","id":2,"method":"tools/list"},
            {"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"list_sessions","arguments":{}}}
        ]"#;
        let (status, _, body) = raw_http(
            port,
            "POST",
            "/mcp",
            &[
                ("Authorization", "bearer token-ops-1"),
                ("MCP-Session-Id", &ops_sid),
            ],
            Some(batch_req),
        )
        .await;
        assert_eq!(status, 200);
        let batch: Vec<Value> = serde_json::from_str(&body).unwrap();
        assert_eq!(batch.len(), 2);
        assert_eq!(batch[0]["result"]["tools"][0]["name"], "list_sessions");

        // Notification-only returns 202 Accepted.
        let (status, _, _) = raw_http(
            port,
            "POST",
            "/mcp",
            &[
                ("Authorization", "Bearer token-ops-1"),
                ("MCP-Session-Id", &ops_sid),
            ],
            Some(r#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#),
        )
        .await;
        assert_eq!(status, 202);

        // Open SSE stream, verify `: connected` and `notifications/tools/list_changed`,
        // then confirm token rotation closes SSE and rejects old token immediately.
        let sse_stream = TcpStream::connect(("127.0.0.1", port)).await.unwrap();
        let (r_half, mut w_half) = sse_stream.into_split();
        let sse_req = format!(
            "GET /mcp HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nAuthorization: Bearer token-ops-1\r\nAccept: text/event-stream\r\nMCP-Session-Id: {ops_sid}\r\n\r\n"
        );
        w_half.write_all(sse_req.as_bytes()).await.unwrap();
        let mut reader = BufReader::new(r_half);
        let mut line = String::new();
        loop {
            line.clear();
            let n = reader.read_line(&mut line).await.unwrap();
            assert!(n > 0);
            if line == "\r\n" {
                break;
            }
        }
        async fn read_http_chunk(reader: &mut BufReader<tokio::net::tcp::OwnedReadHalf>) -> String {
            let mut size_line = String::new();
            loop {
                size_line.clear();
                let n = reader.read_line(&mut size_line).await.unwrap();
                assert!(n > 0);
                let trimmed = size_line.trim();
                if trimmed.is_empty() {
                    continue;
                }
                let len_hex = trimmed.split(';').next().unwrap();
                let len = usize::from_str_radix(len_hex, 16).unwrap();
                let mut buf = vec![0u8; len];
                tokio::io::AsyncReadExt::read_exact(reader, &mut buf)
                    .await
                    .unwrap();
                let mut crlf = [0u8; 2];
                tokio::io::AsyncReadExt::read_exact(reader, &mut crlf)
                    .await
                    .unwrap();
                return String::from_utf8_lossy(&buf).into_owned();
            }
        }
        assert_eq!(read_http_chunk(&mut reader).await, ": connected\n\n");

        route_ops.notify_tools_list_changed().await;
        let event_chunk = read_http_chunk(&mut reader).await;
        assert!(event_chunk.contains("notifications/tools/list_changed"));

        route_ops.update_token("token-ops-2".into()).await.unwrap();
        assert_eq!(ops.invalidated.load(Ordering::Relaxed), 1);

        // Old token now returns 401; new token works on DELETE.
        let (status, _, _) = raw_http(
            port,
            "POST",
            "/mcp",
            &[("Authorization", "Bearer token-ops-1")],
            Some(r#"{"jsonrpc":"2.0","id":9,"method":"ping"}"#),
        )
        .await;
        assert_eq!(status, 401);

        let (status, _, _) = raw_http(
            port,
            "DELETE",
            "/mcp",
            &[
                ("Authorization", "Bearer token-ops-2"),
                ("MCP-Session-Id", &ops_sid),
            ],
            None,
        )
        .await;
        assert_eq!(status, 204);
        assert_eq!(counts.load(Ordering::Relaxed), 0);

        // Atomic change_port rollback when target port is busy.
        let blocker = TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
        let busy_port = blocker.local_addr().unwrap().port();
        assert!(server.change_port(busy_port).await.is_err());
        assert_eq!(server.bound_port().await, Some(port));
        drop(blocker);

        let next_port = server.change_port(0).await.unwrap().unwrap();
        assert_eq!(server.bound_port().await, Some(next_port));
        let (status, _, _) = raw_http(
            next_port,
            "POST",
            "/mcp",
            &[("Authorization", "Bearer token-proj-1")],
            Some(r#"{"jsonrpc":"2.0","id":10,"method":"ping"}"#),
        )
        .await;
        assert_eq!(status, 200);

        route_ops.close().await;
        assert_eq!(server.bound_port().await, Some(next_port));
        route_proj.close().await;
        assert_eq!(server.bound_port().await, None);
    }
}
