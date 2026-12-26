use super::*;
use crate::daemon::{
    mcp::{
        McpPromptDefinition, McpPromptResult, McpResourceContent, McpResourceDefinition,
        McpToolDefinition, McpToolResult,
    },
    protocol::read_frame,
};
use futures_util::future::BoxFuture;
use std::time::Duration;
use tokio::{
    io::{duplex, split, AsyncBufReadExt, BufReader, DuplexStream},
    time::timeout,
};

const LIMIT: Duration = Duration::from_secs(3);
type Client = BufReader<DuplexStream>;

/// Keeps calls pending until the real MCP connection delivers cancellation.
struct Probe(mpsc::UnboundedSender<(String, bool)>);

impl McpDelegate for Probe {
    fn server_name(&self) -> String {
        "probe".into()
    }
    fn server_version(&self) -> String {
        "1".into()
    }
    fn instructions(&self) -> String {
        String::new()
    }
    fn list_tools(&self) -> Vec<McpToolDefinition> {
        vec![]
    }
    fn list_resources(&self) -> Vec<McpResourceDefinition> {
        vec![]
    }
    fn list_prompts(&self) -> Vec<McpPromptDefinition> {
        vec![]
    }
    fn read_resource(&self, _: String) -> BoxFuture<'static, Option<McpResourceContent>> {
        Box::pin(async { None })
    }
    fn get_prompt(
        &self,
        _: String,
        _: HashMap<String, String>,
    ) -> BoxFuture<'static, Option<McpPromptResult>> {
        Box::pin(async { None })
    }
    fn call_tool(
        &self,
        name: String,
        _: Value,
        session: Option<Arc<McpSessionHandle>>,
    ) -> BoxFuture<'static, McpToolResult> {
        let events = self.0.clone();
        Box::pin(async move {
            events.send((name.clone(), false)).unwrap();
            session.unwrap().cancellation_token().cancelled().await;
            events.send((name, true)).unwrap();
            McpToolResult {
                text: "cancelled".into(),
                is_error: true,
                structured_content: None,
            }
        })
    }
}

async fn open(scope: &McpScope, delegate: Arc<Probe>) -> Client {
    let (peer, server) = duplex(8192);
    let (reader, writer) = split(server);
    let connection = scope.connect(delegate).unwrap();
    tokio::spawn(connection.serve(reader, writer));
    let mut client = BufReader::new(peer);
    assert!(matches!(
        timeout(LIMIT, read_frame(&mut client))
            .await
            .unwrap()
            .unwrap(),
        Some(IpcMessage::McpReady)
    ));
    client
}

async fn receive(client: &mut Client) -> Value {
    let mut line = String::new();
    timeout(LIMIT, client.read_line(&mut line))
        .await
        .unwrap()
        .unwrap();
    serde_json::from_str(&line).unwrap()
}

async fn request(client: &mut Client, method: &str, params: Value) -> Value {
    send(
        client,
        json!({"jsonrpc":"2.0","id":"x","method":method,"params":params}),
    )
    .await
    .unwrap();
    receive(client).await
}

#[tokio::test]
async fn malformed_requests_do_not_break_negotiation_or_cross_into_daemon_methods() {
    let scope = McpScope::default();
    let mut client = open(&scope, Arc::new(Probe(mpsc::unbounded_channel().0))).await;
    client.write_all(b"\r\nbad json\n[]\n").await.unwrap();
    assert_eq!(receive(&mut client).await["error"]["code"], -32700);
    assert_eq!(receive(&mut client).await["error"]["code"], -32600);
    for (method, params, code) in [
        ("tools/list", json!({}), -32002),
        ("ping", json!([]), -32602),
        ("initialize", json!({"protocolVersion":"2025-11-25"}), 0),
        ("initialize", json!({}), -32600),
        ("daemon.shutdown", json!({}), -32601),
        (
            "tools/call",
            json!({"name":"test","arguments":true}),
            -32602,
        ),
        ("resources/read", json!({}), -32602),
        ("prompts/get", json!({"name":"missing"}), -32602),
        ("ping", json!({}), 0),
    ] {
        let response = request(&mut client, method, params).await;
        assert_eq!(response["id"], "x");
        if code == 0 {
            assert!(response["result"].is_object());
        } else {
            assert_eq!(response["error"]["code"], code, "{method}");
        }
    }
    client
        .write_all(&vec![b'x'; MAX_LINE_BYTES + 1])
        .await
        .unwrap();
    assert_eq!(receive(&mut client).await["error"]["code"], -32700);
    assert!(timeout(LIMIT, client.fill_buf())
        .await
        .unwrap()
        .unwrap()
        .is_empty());
}

#[tokio::test]
async fn versioned_discovery_checks_every_message_and_sets_response_metadata() {
    let scope = McpScope::default();
    let mut client = open(&scope, Arc::new(Probe(mpsc::unbounded_channel().0))).await;
    let params =
        |version: &str| json!({"_meta":{"io.modelcontextprotocol/protocolVersion":version}});
    let discovered = request(&mut client, "server/discover", params(VERSION)).await;
    assert_eq!(discovered["result"]["supportedVersions"], json!([VERSION]));
    assert_eq!(discovered["result"]["ttlMs"], 0);
    assert_eq!(discovered["result"]["cacheScope"], "private");
    let denied = request(&mut client, "tools/list", params("invalid")).await;
    assert_eq!(denied["error"]["code"], -32022);
    let reply = request(&mut client, "tools/list", params(VERSION)).await;
    assert_eq!(reply["result"]["resultType"], "complete");
    assert_eq!(
        reply["result"]["_meta"]["io.modelcontextprotocol/serverInfo"]["name"],
        "probe"
    );
    assert_eq!(reply["result"]["tools"], json!([]));
    for method in [
        "tools/list",
        "resources/list",
        "resources/templates/list",
        "prompts/list",
    ] {
        let result = request(&mut client, method, params(VERSION)).await;
        assert_eq!(result["result"]["ttlMs"], 0, "{method}");
        assert_eq!(result["result"]["cacheScope"], "private", "{method}");
    }
    request(&mut client, "initialize", json!({})).await;
    let legacy = request(&mut client, "tools/list", json!({})).await;
    assert_eq!(legacy["result"], json!({"tools":[]}));
}

#[tokio::test]
async fn cancellation_and_eof_release_shared_call_slots_without_replying() {
    let (tx, mut events) = mpsc::unbounded_channel();
    let delegate = Arc::new(Probe(tx));
    let scope = McpScope::default();
    let mut first = open(&scope, delegate.clone()).await;
    let mut second = open(&scope, delegate).await;
    for client in [&mut first, &mut second] {
        request(client, "initialize", json!({})).await;
    }
    for id in 0..MAX_CALLS {
        send(
            &mut first,
            json!({"jsonrpc":"2.0","id":id,"method":"tools/call","params":{"name":id.to_string()}}),
        )
        .await
        .unwrap();
        assert_eq!(
            timeout(LIMIT, events.recv()).await.unwrap().unwrap(),
            (id.to_string(), false)
        );
    }
    send(&mut first, json!({"jsonrpc":"2.0","id":0,"method":"ping"}))
        .await
        .unwrap();
    let duplicate = receive(&mut first).await;
    assert!(duplicate["id"].is_null());
    assert_eq!(duplicate["error"]["code"], -32600);
    let busy = request(&mut second, "tools/call", json!({"name":"busy"})).await;
    assert_eq!(busy["error"]["code"], -32000);
    send(
        &mut first,
        json!({"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":0}}),
    )
    .await
    .unwrap();
    assert_eq!(
        timeout(LIMIT, events.recv()).await.unwrap().unwrap(),
        ("0".into(), true)
    );
    assert_eq!(request(&mut first, "ping", json!({})).await["id"], "x");
    assert_eq!(scope.calls.available_permits(), 1);
    drop(first);
    for _ in 1..MAX_CALLS {
        assert!(timeout(LIMIT, events.recv()).await.unwrap().unwrap().1);
    }
    assert_eq!(scope.calls.available_permits(), MAX_CALLS);
    assert_eq!(
        request(&mut second, "ping", json!({})).await["result"],
        json!({})
    );
}

#[tokio::test]
async fn closing_a_full_scope_interrupts_a_stalled_writer() {
    let scope = McpScope::default();
    let delegate = Arc::new(Probe(mpsc::unbounded_channel().0));
    let mut clients: Vec<_> = (0..MAX_CLIENTS)
        .map(|_| scope.connect(delegate.clone()).unwrap())
        .collect();
    assert!(scope.connect(delegate.clone()).is_none());
    let (mut peer, server) = duplex(1);
    let (reader, writer) = split(server);
    let task = tokio::spawn(clients.pop().unwrap().serve(reader, writer));
    // One byte of McpReady proves the next write is blocked on this stream.
    let mut byte = [0];
    tokio::io::AsyncReadExt::read_exact(&mut peer, &mut byte)
        .await
        .unwrap();
    scope.close();
    timeout(LIMIT, task).await.unwrap().unwrap().unwrap();
    drop(clients);
    assert!(!scope.has_clients());
    assert!(scope.connect(delegate).is_none());
}

#[tokio::test]
async fn send_encoded_streams_valid_json_rpc_for_large_payload() {
    let payload_text = "x".repeat(70 * 1024);
    let body = json!({"content":[{"type":"text","text":payload_text}]});
    let raw = serde_json::value::to_raw_value(&body).unwrap();
    let (mut writer, reader) = duplex(4096);
    let write_task = tokio::spawn(async move {
        send_encoded(&mut writer, &json!("req-7"), &raw)
            .await
            .unwrap();
    });
    let mut client = BufReader::new(reader);
    let response = receive(&mut client).await;
    write_task.await.unwrap();
    assert_eq!(response["id"], "req-7");
    assert_eq!(response["jsonrpc"], "2.0");
    assert_eq!(response["result"], body);
}
