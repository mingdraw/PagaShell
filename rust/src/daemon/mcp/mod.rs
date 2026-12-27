//! Shared MCP data model. The authenticated local IPC channel carries JSON lines.
mod command;
mod stdio;

pub(crate) use stdio::{McpConnection, McpScope};

pub(crate) fn valid_project_id(id: &str) -> bool {
    id.len() == 22
        && id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-'))
}

use futures_util::future::BoxFuture;
use serde::Serialize;
use serde_json::{json, Value};
use std::{collections::HashMap, sync::Arc};
use tokio_util::sync::CancellationToken;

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

pub(super) fn object_schema(properties: Value, required: &[&str]) -> Value {
    let mut schema = json!({"type": "object"});
    schema["properties"] = properties;
    if !required.is_empty() {
        schema["required"] = json!(required);
    }
    schema["additionalProperties"] = Value::Bool(false);
    schema
}

pub(super) fn object_array(properties: Value, required: &[&str], max: usize) -> Value {
    let mut array = json!({"type": "array", "minItems": 1, "maxItems": max});
    array["items"] = object_schema(properties, required);
    array
}

pub(super) fn file_encoding_schema() -> Value {
    json!({
        "type": "string",
        "enum": ["utf-8", "gb18030", "big5", "windows-1252"]
    })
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

pub(crate) struct McpSessionHandle(CancellationToken);

impl McpSessionHandle {
    pub(crate) fn is_active(&self) -> bool {
        !self.0.is_cancelled()
    }
    pub(crate) fn cancellation_token(&self) -> CancellationToken {
        self.0.clone()
    }
}

pub(crate) trait McpDelegate: Send + Sync + 'static {
    /// Optional serialized copy of a public, immutable result. The envelope
    /// and its request ID are always written separately for each client.
    fn encoded_result(&self, _result: &Value) -> Option<Arc<serde_json::value::RawValue>> {
        None
    }
    fn server_name(&self) -> String;
    fn server_version(&self) -> String;
    fn instructions(&self) -> String;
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

fn rpc_result(id: &Value, result: Value) -> Value {
    let mut response = json!({"jsonrpc": "2.0", "id": id});
    response["result"] = result;
    response
}

fn rpc_error(id: &Value, code: i64, message: &str) -> Value {
    json!({
        "jsonrpc": "2.0",
        "id": id,
        "error": { "code": code, "message": message },
    })
}
