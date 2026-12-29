//! One JSON-RPC stream per command process. No HTTP framing, session IDs or TCP.
use std::{
    collections::HashMap,
    sync::{
        atomic::{AtomicU64, Ordering},
        Arc,
    },
};

use anyhow::Result;
use futures_util::StreamExt;
use serde::Serialize;
use serde_json::value::RawValue;
use serde_json::{json, Value};
use tokio::{
    io::{AsyncRead, AsyncWrite, AsyncWriteExt},
    sync::{mpsc, watch, OwnedSemaphorePermit, Semaphore},
};
use tokio_util::{
    codec::{FramedRead, LinesCodec},
    sync::CancellationToken,
};

use super::{rpc_error, rpc_result, McpDelegate, McpSessionHandle};
use crate::daemon::protocol::{write_frame, IpcMessage};

#[cfg(test)]
#[path = "stdio_tests.rs"]
mod tests;

const MAX_LINE_BYTES: usize = 4 * 1024 * 1024;
const MAX_CLIENTS: usize = 32;
const MAX_CALLS: usize = 8;
// A connection owns its grants across calls. Never derive this ID from JSON-RPC.
static NEXT_CLIENT: AtomicU64 = AtomicU64::new(1);
const VERSION: &str = "2026-07-28";
const LEGACY: &[&str] = &["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"];

/// Shared limits and permission notifications for one project or operations.
pub(crate) struct McpScope {
    changes: watch::Sender<()>,
    closed: CancellationToken,
    clients: Arc<Semaphore>,
    calls: Arc<Semaphore>,
}

impl Default for McpScope {
    fn default() -> Self {
        Self {
            changes: watch::channel(()).0,
            closed: CancellationToken::new(),
            clients: Arc::new(Semaphore::new(MAX_CLIENTS)),
            calls: Arc::new(Semaphore::new(MAX_CALLS)),
        }
    }
}

impl McpScope {
    pub(crate) fn connect(&self, delegate: Arc<dyn McpDelegate>) -> Option<McpConnection> {
        if self.closed.is_cancelled() {
            return None;
        }
        Some(McpConnection {
            delegate,
            client_id: NEXT_CLIENT.fetch_add(1, Ordering::Relaxed),
            changes: self.changes.subscribe(),
            _permit: self.clients.clone().try_acquire_owned().ok()?,
            closed: self.closed.child_token(),
            calls: self.calls.clone(),
        })
    }
    pub(crate) fn notify_changed(&self) {
        self.changes.send_replace(());
    }
    pub(crate) fn has_clients(&self) -> bool {
        !self.closed.is_cancelled() && self.changes.receiver_count() > 0
    }
    pub(crate) fn close(&self) {
        self.closed.cancel();
    }
}

pub(crate) struct McpConnection {
    client_id: u64,
    _permit: OwnedSemaphorePermit,
    pub(crate) delegate: Arc<dyn McpDelegate>,
    pub(crate) changes: watch::Receiver<()>,
    pub(crate) closed: CancellationToken,
    calls: Arc<Semaphore>,
}

impl Drop for McpConnection {
    fn drop(&mut self) {
        self.closed.cancel();
        self.delegate.client_closed(self.client_id);
    }
}

impl McpConnection {
    pub(crate) async fn serve(
        mut self,
        reader: impl AsyncRead + Unpin,
        mut writer: impl AsyncWrite + Unpin,
    ) -> Result<()> {
        // Cancelling the outer future interrupts a blocked writer as well.
        let closed = self.closed.clone();
        tokio::select! {
            biased;
            _ = closed.cancelled() => Ok(()),
            result = self.exchange(reader, &mut writer) => result,
        }
    }

    async fn exchange(
        &mut self,
        reader: impl AsyncRead + Unpin,
        writer: &mut (impl AsyncWrite + Unpin),
    ) -> Result<()> {
        write_frame(writer, &IpcMessage::McpReady).await?;
        let mut input = FramedRead::with_capacity(
            reader,
            LinesCodec::new_with_max_length(MAX_LINE_BYTES),
            64 * 1024,
        );
        let mut initialized = false;
        let (replies, mut results) = mpsc::channel::<(Value, Value)>(MAX_CALLS);
        let mut pending = HashMap::<Value, CancellationToken>::new();
        let delegate = &self.delegate;
        loop {
            let line = tokio::select! {
                biased;
                Some((id, result)) = results.recv() => {
                    if result.get("method").is_some() {
                        if pending.get(&id).is_some_and(|request| !request.is_cancelled()) {
                            send(writer, result).await?;
                        }
                    } else if pending.remove(&id).is_some_and(|request| !request.is_cancelled()) {
                        if let Some(encoded) = result.get("result").and_then(|body| delegate.encoded_result(body)) {
                            send_encoded(writer, &id, &encoded).await?;
                        } else {
                            send(writer, result).await?;
                        }
                    }
                    continue;
                }
                changed = self.changes.changed() => {
                    if changed.is_err() { return Ok(()); }
                    if initialized {
                        send(writer, json!({"jsonrpc":"2.0", "method":"notifications/tools/list_changed"})).await?;
                    }
                    continue;
                }
                next = input.next() => match next {
                    Some(Ok(line)) => line,
                    Some(Err(_)) => {
                        send(writer, rpc_error(&Value::Null, -32700, "Invalid or oversized MCP line.")).await?;
                        return Ok(());
                    }
                    None => return Ok(()),
                },
            };
            if line.trim().is_empty() {
                continue;
            }
            let mut msg = match serde_json::from_str::<Value>(&line) {
                Ok(Value::Object(msg)) => msg,
                Ok(_) => {
                    send(
                        writer,
                        rpc_error(&Value::Null, -32600, "Expected a JSON-RPC object."),
                    )
                    .await?;
                    continue;
                }
                Err(_) => {
                    send(writer, rpc_error(&Value::Null, -32700, "Parse error.")).await?;
                    continue;
                }
            };
            let method = msg.remove("method");
            let method = method.as_ref().and_then(Value::as_str).unwrap_or_default();
            let id = msg.remove("id");
            if msg.get("jsonrpc").and_then(Value::as_str) != Some("2.0")
                || method.is_empty()
                || id
                    .as_ref()
                    .is_some_and(|v| !(v.is_string() || v.is_i64() || v.is_u64()))
            {
                send(
                    writer,
                    rpc_error(&Value::Null, -32600, "Invalid JSON-RPC request."),
                )
                .await?;
                continue;
            }
            let params = msg.remove("params").unwrap_or_else(|| json!({}));
            let Some(id) = id else {
                if method == "notifications/cancelled" {
                    if let Some(request) = params.get("requestId").and_then(|key| pending.get(key))
                    {
                        request.cancel();
                    }
                }
                continue;
            };
            if !params.is_object() {
                send(writer, rpc_error(&id, -32602, "Expected object params.")).await?;
                continue;
            }
            if pending.contains_key(&id) {
                // The original call still owns this ID until it completes.
                send(
                    writer,
                    rpc_error(&Value::Null, -32600, "Duplicate request ID."),
                )
                .await?;
                continue;
            }

            let version = params["_meta"].get("io.modelcontextprotocol/protocolVersion");
            let modern = version.is_some();
            if let Some(v) = version {
                if v.as_str() != Some(VERSION) {
                    let mut error = rpc_error(&id, -32022, "Unsupported protocol version");
                    error["error"]["data"] = json!({"supported":[VERSION],"requested":v});
                    send(writer, error).await?;
                    continue;
                }
            }
            let response = match method {
                "initialize" if !initialized && !modern => {
                    initialized = true;
                    let version = params["protocolVersion"]
                        .as_str()
                        .filter(|v| LEGACY.contains(v))
                        .unwrap_or(LEGACY[0]);
                    rpc_result(
                        &id,
                        json!({
                            "protocolVersion":version,
                            "capabilities":{"tools":{"listChanged":true},"resources":{},"prompts":{}},
                            "serverInfo":{"name":delegate.server_name(),"version":delegate.server_version()},
                            "instructions":delegate.instructions(),
                        }),
                    )
                }
                "initialize" => rpc_error(&id, -32600, "Unexpected initialize request."),
                "server/discover" if modern => rpc_result(
                    &id,
                    json!({
                        "supportedVersions":[VERSION],
                        "capabilities":{"tools":{},"resources":{},"prompts":{}},
                        "instructions":delegate.instructions(),
                    }),
                ),
                "ping" => rpc_result(&id, json!({})),
                _ if !initialized && !modern => {
                    rpc_error(&id, -32002, "Initialize the MCP connection first.")
                }
                "tools/list" => rpc_result(&id, json!({"tools":delegate.list_tools()})),
                "resources/list" => rpc_result(&id, json!({"resources":delegate.list_resources()})),
                "resources/templates/list" => rpc_result(&id, json!({"resourceTemplates":[]})),
                "prompts/list" => rpc_result(&id, json!({"prompts":delegate.list_prompts()})),
                "tools/call" | "resources/read" | "prompts/get" => {
                    let Ok(permit) = self.calls.clone().try_acquire_owned() else {
                        send(
                            writer,
                            rpc_error(&id, -32000, "Too many concurrent MCP calls."),
                        )
                        .await?;
                        continue;
                    };
                    let cancel = self.closed.child_token();
                    pending.insert(id.clone(), cancel.clone());
                    let mut session = McpSessionHandle {
                        cancel,
                        client_id: self.client_id,
                        progress: None,
                    };
                    // Send a single progress message only when the client asked
                    // for updates. Keep the tool request pending for its reply.
                    if method == "tools/call" && params["name"] == "open_service" {
                        let token = &params["_meta"]["progressToken"];
                        if token.is_string() || token.is_i64() || token.is_u64() {
                            let token = token.clone();
                            let request = id.clone();
                            let tx = replies.clone();
                            session.progress = Some(Box::new(move |message| {
                                let _ = tx.try_send((request.clone(), json!({
                                    "jsonrpc": "2.0", "method": "notifications/progress",
                                    "params": { "progressToken": token, "progress": 1, "message": message }
                                })));
                            }));
                        }
                    }
                    let sender = replies.clone();
                    let delegate = delegate.clone();
                    let method = method.to_owned();
                    // Allow tool cleanup to finish on cancellation. The child token
                    // invalidates the request without affecting sibling approvals.
                    tokio::spawn(async move {
                        let response =
                            dispatch(delegate.as_ref(), &id, &method, params, session).await;
                        let response = with_metadata(response, delegate.as_ref(), &method, modern);
                        let _ = sender.send((id, response)).await;
                        drop(permit);
                    });
                    continue;
                }
                _ => rpc_error(&id, -32601, "Method not found."),
            };
            send(
                writer,
                with_metadata(response, delegate.as_ref(), method, modern),
            )
            .await?;
        }
    }
}

async fn send_encoded(
    writer: &mut (impl AsyncWrite + Unpin),
    id: &Value,
    encoded: &RawValue,
) -> Result<()> {
    let mut prefix = Vec::with_capacity(64);
    prefix.extend_from_slice(br#"{"id":"#);
    serde_json::to_writer(&mut prefix, id)?;
    prefix.extend_from_slice(br#","jsonrpc":"2.0","result":"#);
    let parts = [prefix.as_slice(), encoded.get().as_bytes(), b"}\n"];
    let mut part_idx = 0usize;
    let mut offset = 0usize;
    while part_idx < parts.len() {
        let mut slices = [std::io::IoSlice::new(&[]); 3];
        let mut count = 0usize;
        for (i, part) in parts.iter().enumerate().skip(part_idx) {
            let bytes = if i == part_idx { &part[offset..] } else { part };
            if !bytes.is_empty() {
                slices[count] = std::io::IoSlice::new(bytes);
                count += 1;
            }
        }
        let mut written = writer.write_vectored(&slices[..count]).await?;
        if written == 0 {
            anyhow::bail!("unexpected eof while writing MCP response");
        }
        while written > 0 && part_idx < parts.len() {
            let rem = parts[part_idx].len() - offset;
            if written < rem {
                offset += written;
                written = 0;
            } else {
                written -= rem;
                part_idx += 1;
                offset = 0;
            }
        }
    }
    writer.flush().await?;
    Ok(())
}

async fn send(writer: &mut (impl AsyncWrite + Unpin), message: impl Serialize) -> Result<()> {
    let mut bytes = serde_json::to_vec(&message)?;
    bytes.push(b'\n');
    writer.write_all(&bytes).await?;
    writer.flush().await?;
    Ok(())
}

fn with_metadata(
    mut response: Value,
    delegate: &dyn McpDelegate,
    method: &str,
    modern: bool,
) -> Value {
    if modern {
        if let Some(result) = response.get_mut("result") {
            result["resultType"] = json!("complete");
            result["_meta"]["io.modelcontextprotocol/serverInfo"] =
                json!({"name":delegate.server_name(),"version":delegate.server_version()});
            // Modern CacheableResult requires both hints. Access and session
            // state can change between invocations, even on the same stream.
            if matches!(
                method,
                "server/discover"
                    | "tools/list"
                    | "resources/list"
                    | "resources/read"
                    | "resources/templates/list"
                    | "prompts/list"
            ) {
                result["ttlMs"] = json!(0);
                result["cacheScope"] = json!("private");
            }
        }
    }
    response
}

async fn dispatch(
    delegate: &dyn McpDelegate,
    id: &Value,
    method: &str,
    mut params: Value,
    session: McpSessionHandle,
) -> Value {
    if !session.is_active() {
        return rpc_error(id, -32000, "Request cancelled.");
    }
    if method == "resources/read" {
        let Some(uri) = params["uri"]
            .as_str()
            .map(str::trim)
            .filter(|s| !s.is_empty())
        else {
            return rpc_error(id, -32602, "Resource URI required.");
        };
        return match delegate.read_resource(uri.to_owned()).await {
            Some(content) => rpc_result(id, json!({"contents":[content]})),
            None => rpc_error(id, -32002, "Resource not found."),
        };
    }
    let args = params
        .as_object_mut()
        .and_then(|obj| obj.remove("arguments"))
        .unwrap_or_else(|| json!({}));
    let Some(name) = params["name"]
        .as_str()
        .map(str::trim)
        .filter(|s| !s.is_empty() && args.is_object())
    else {
        return rpc_error(id, -32602, "Name and object arguments required.");
    };
    if method == "prompts/get" {
        let mut values = HashMap::new();
        if let Value::Object(map) = args {
            for (k, v) in map {
                match v {
                    Value::Null => continue,
                    Value::String(s) => values.insert(k, s),
                    other => values.insert(k, other.to_string()),
                };
            }
        }
        return match delegate.get_prompt(name.to_owned(), values).await {
            Some(prompt) => rpc_result(id, json!(prompt)),
            None => rpc_error(id, -32602, "Unknown prompt."),
        };
    }
    let result = delegate
        .call_tool(name.to_owned(), args, Some(Arc::new(session)))
        .await;
    let mut body = json!({"content":[{"type":"text"}]});
    body["content"][0]["text"] = Value::String(result.text);
    if let Some(data) = result.structured_content {
        body["structuredContent"] = data;
    }
    if result.is_error {
        body["isError"] = Value::Bool(true);
    } else if let Some(png) = result.image_png {
        let mut image = json!({"type":"image","mimeType":"image/png"});
        image["data"] = Value::String(png.into_string());
        body["content"].as_array_mut().unwrap().push(image);
    }
    rpc_result(id, body)
}
