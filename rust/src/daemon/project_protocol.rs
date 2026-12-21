//! PagaCode v1 tool definitions, capabilities narrowing, and strict response validation.
use serde_json::{json, Map, Value};

use super::{
    mcp_http::{McpToolAnnotations, McpToolDefinition},
    state::SyncedCodeProject,
};

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub(crate) enum ProjectTool {
    Status,
    Graph,
    Search,
    Read,
    Preview,
    Apply,
    Rollback,
    Refresh,
    GitStatus,
    GitDiff,
    Lsp,
    TaskStart,
    TaskList,
    TaskStatus,
    TaskCancel,
}

impl ProjectTool {
    pub(crate) fn op(self) -> &'static str {
        match self {
            Self::Status => "status",
            Self::Graph => "graph",
            Self::Search => "search",
            Self::Read => "read",
            Self::Preview => "preview",
            Self::Apply => "apply",
            Self::Rollback => "rollback",
            Self::Refresh => "refresh",
            Self::GitStatus => "git_status",
            Self::GitDiff => "git_diff",
            Self::Lsp => "lsp",
            Self::TaskStart => "task_start",
            Self::TaskList => "task_list",
            Self::TaskStatus => "task_status",
            Self::TaskCancel => "task_cancel",
        }
    }

    pub(crate) fn tool_name(self) -> &'static str {
        match self {
            Self::Status => "project_status",
            Self::Graph => "project_graph",
            Self::Search => "project_search",
            Self::Read => "project_read",
            Self::Preview => "project_preview",
            Self::Apply => "project_apply",
            Self::Rollback => "project_rollback",
            Self::Refresh => "project_refresh",
            Self::GitStatus => "project_git_status",
            Self::GitDiff => "project_git_diff",
            Self::Lsp => "project_lsp",
            Self::TaskStart => "project_task_start",
            Self::TaskList => "project_task_list",
            Self::TaskStatus => "project_task_status",
            Self::TaskCancel => "project_task_cancel",
        }
    }

    pub(crate) fn description(self) -> &'static str {
        match self {
            Self::Status => "Read project capabilities, named tasks, languages and index status.",
            Self::Graph => "Find related declarations using a symbol or file path. Edges reference zero-based nodes. Use direction in for callers and out for dependencies. Syntax matches can be ambiguous. Prefer depth 1 and small limits. Reuse result_sha256 as if_result_sha256.",
            Self::Search => "Use narrow globs and few hits. For the next page pass next_offset as offset and keep revision. If next_path is present, also set start_path to it. Reuse result_sha256 as if_result_sha256 for unchanged queries. Set refresh once after external edits.",
            Self::Read => "Read 1–12 small file ranges or named symbols. Lines and UTF-16 columns are 1-based. Use next_start_line and next_column for long results. Send if_sha256 for unchanged files.",
            Self::Preview => "Preview a patch without writing. Each file takes exact edits (default one match), or content with expected_sha256, or create=true with content. Paths use / relative to the project. Returns diff and change_id.",
            Self::Apply => "Request local approval and apply an exact preview, rechecking hashes. Check partial failures. Never retry blindly.",
            Self::Rollback => "Request approval to undo a previously applied change in this live connection, only if files are unchanged.",
            Self::Refresh => "Re-scan the project and rebuild the remote index. Prefer search for incremental updates.",
            Self::GitStatus => "Show a bounded Git working tree summary with porcelain XY status.",
            Self::GitDiff => "Show a single UTF-8 file diff. Default compares the worktree to the index. staged compares the index to HEAD.",
            Self::Lsp => "Ask an approved language server for definition, references, hover or pull diagnostics. Positions are 1-based UTF-16. Requires local approval.",
            Self::TaskStart => "Request local approval for a named remote build/test preset. Returns a task_id that can be polled after reconnect. No shell arguments.",
            Self::TaskList => "List recent remote tasks, including tasks started before reconnect.",
            Self::TaskStatus => "Poll task state, exit code, compiler diagnostics and test totals.",
            Self::TaskCancel => "Request local approval to stop a running task.",
        }
    }

    pub(crate) fn review(self) -> bool {
        matches!(
            self,
            Self::Apply | Self::Rollback | Self::Lsp | Self::TaskStart | Self::TaskCancel
        )
    }

    pub(crate) fn schema(self, grant: &ProjectCapabilities) -> Value {
        let obj = |props: Value, req: &[&str]| -> Value {
            let mut m = Map::new();
            m.insert("type".into(), Value::String("object".into()));
            m.insert("properties".into(), props);
            m.insert("additionalProperties".into(), Value::Bool(false));
            if !req.is_empty() {
                m.insert(
                    "required".into(),
                    Value::Array(req.iter().map(|s| Value::String((*s).into())).collect()),
                );
            }
            Value::Object(m)
        };
        let files = |item: Value| -> Value {
            obj(
                json!({
                    "files": {
                        "type": "array",
                        "minItems": 1,
                        "maxItems": 12,
                        "items": item
                    }
                }),
                &["files"],
            )
        };
        let encoding = json!({
            "type": "string",
            "enum": ["utf-8", "gb18030", "big5", "windows-1252"]
        });

        match self {
            Self::Status | Self::Refresh | Self::GitStatus | Self::TaskList => obj(json!({}), &[]),
            Self::Graph => obj(
                json!({
                    "symbol": { "type": "string" },
                    "path": { "type": "string" },
                    "line": { "type": "integer", "minimum": 1 },
                    "direction": { "type": "string", "enum": ["in", "out", "both"] },
                    "relation": { "type": "string", "enum": ["all", "calls", "imports", "inherits", "contains", "uses"] },
                    "depth": { "type": "integer", "minimum": 1, "maximum": 3 },
                    "limit": { "type": "integer", "minimum": 1, "maximum": 80 },
                    "if_result_sha256": { "type": "string" }
                }),
                &[],
            ),
            Self::Search => {
                let mut kinds = vec!["file", "symbol"];
                if grant.code {
                    kinds.push("text");
                }
                obj(
                    json!({
                        "kind": { "type": "string", "enum": kinds },
                        "query": { "type": "string" },
                        "glob": { "type": "string" },
                        "regex": { "type": "boolean" },
                        "ignore_case": { "type": "boolean" },
                        "offset": { "type": "integer", "minimum": 0 },
                        "limit": { "type": "integer", "minimum": 1, "maximum": 150 },
                        "revision": { "type": "string" },
                        "start_path": { "type": "string" },
                        "if_result_sha256": { "type": "string" },
                        "refresh": { "type": "boolean" },
                        "encoding": encoding
                    }),
                    &["kind"],
                )
            }
            Self::Read => files(obj(
                json!({
                    "path": { "type": "string" },
                    "start_line": { "type": "integer", "minimum": 1 },
                    "start_column": { "type": "integer", "minimum": 1 },
                    "max_lines": { "type": "integer", "minimum": 1, "maximum": 500 },
                    "symbol": { "type": "string" },
                    "if_sha256": { "type": "string" },
                    "encoding": encoding
                }),
                &["path"],
            )),
            Self::Preview => files(obj(
                json!({
                    "path": { "type": "string" },
                    "encoding": encoding,
                    "expected_sha256": { "type": "string" },
                    "create": { "type": "boolean" },
                    "content": { "type": "string" },
                    "edits": {
                        "type": "array",
                        "minItems": 1,
                        "maxItems": 32,
                        "items": obj(
                            json!({
                                "old_text": { "type": "string" },
                                "new_text": { "type": "string" },
                                "expected_count": { "type": "integer", "minimum": 1 }
                            }),
                            &["old_text", "new_text"]
                        )
                    }
                }),
                &["path"],
            )),
            Self::Apply | Self::Rollback => {
                obj(json!({ "change_id": { "type": "string" } }), &["change_id"])
            }
            Self::GitDiff => obj(
                json!({ "path": { "type": "string" }, "staged": { "type": "boolean" } }),
                &["path"],
            ),
            Self::Lsp => obj(
                json!({
                    "path": { "type": "string" },
                    "method": { "type": "string", "enum": ["definition", "references", "hover", "diagnostic"] },
                    "line": { "type": "integer", "minimum": 1 },
                    "column": { "type": "integer", "minimum": 1 }
                }),
                &["path", "method"],
            ),
            Self::TaskStart => {
                let name_prop = if grant.pending {
                    json!({ "type": "string" })
                } else {
                    json!({ "type": "string", "enum": grant.tasks })
                };
                obj(json!({ "name": name_prop }), &["name"])
            }
            Self::TaskStatus | Self::TaskCancel => {
                obj(json!({ "task_id": { "type": "string" } }), &["task_id"])
            }
        }
    }

    pub(crate) fn definition(self, grant: &ProjectCapabilities) -> McpToolDefinition {
        McpToolDefinition {
            name: self.tool_name().into(),
            description: self.description().into(),
            input_schema: self.schema(grant),
            annotations: McpToolAnnotations {
                read_only_hint: !self.review() && self != Self::Preview && self != Self::Refresh,
                destructive_hint: self.review(),
                idempotent_hint: !self.review() && self != Self::Preview,
                open_world_hint: self.review(),
            },
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct ProjectCapabilities {
    pub os: String,
    pub arch: String,
    pub version: String,
    pub index: String,
    pub remote_id: String,
    pub tasks: Vec<String>,
    pub languages: Vec<String>,
    pub code: bool,
    pub view: bool,
    pub writable: bool,
    pub git: bool,
    pub run: bool,
    pub graph: bool,
    pub pending: bool,
}

impl ProjectCapabilities {
    pub(crate) fn pending(target: &SyncedCodeProject) -> Self {
        Self {
            pending: true,
            code: target.access == "code",
            view: target.access != "status",
            writable: target.writable,
            git: target.access != "status",
            graph: target.access != "status",
            run: target.run,
            os: String::new(),
            arch: String::new(),
            version: String::new(),
            remote_id: String::new(),
            index: String::new(),
            tasks: Vec::new(),
            languages: Vec::new(),
        }
    }

    pub(crate) fn from_hello(
        target: &SyncedCodeProject,
        response: &Map<String, Value>,
    ) -> Result<Self, &'static str> {
        if response.get("protocol").and_then(Value::as_u64) != Some(1)
            || response.get("access").and_then(Value::as_str) != Some(target.access.as_str())
            || response.get("writable").and_then(Value::as_bool) != Some(target.writable)
        {
            return Err("protocol_mismatch");
        }
        let remote_id = response
            .get("project")
            .and_then(Value::as_str)
            .ok_or("protocol_mismatch")?
            .to_owned();
        let os = response
            .get("os")
            .and_then(Value::as_str)
            .ok_or("protocol_mismatch")?
            .to_owned();
        let arch = response
            .get("arch")
            .and_then(Value::as_str)
            .ok_or("protocol_mismatch")?
            .to_owned();
        let version = response
            .get("version")
            .and_then(Value::as_str)
            .ok_or("protocol_mismatch")?
            .to_owned();
        let index = response
            .get("index")
            .and_then(Value::as_str)
            .ok_or("protocol_mismatch")?
            .to_owned();
        let tasks = parse_id_list(response.get("tasks"))?;
        let languages = parse_id_list(response.get("languages"))?;

        if !is_safe_id(&remote_id)
            || (is_safe_id(&target.selector) && target.selector != remote_id)
            || !is_safe_id(&os)
            || !is_safe_version(&version)
            || !matches!(index.as_str(), "memory" | "sqlite" | "fts")
            || (!target.run && (!tasks.is_empty() || !languages.is_empty()))
        {
            return Err("protocol_mismatch");
        }

        let git = response
            .get("git")
            .and_then(Value::as_bool)
            .unwrap_or(false);
        let graph = response
            .get("graph")
            .and_then(Value::as_bool)
            .unwrap_or(false);

        Ok(Self {
            os,
            arch,
            version,
            index,
            remote_id,
            tasks,
            languages,
            code: target.access == "code",
            view: target.access != "status",
            writable: target.writable,
            git,
            run: target.run,
            graph,
            pending: false,
        })
    }

    pub(crate) fn tools(&self) -> Vec<ProjectTool> {
        let mut out = vec![ProjectTool::Status];
        if self.view {
            out.push(ProjectTool::Search);
            out.push(ProjectTool::Refresh);
        }
        if self.view && self.graph {
            out.push(ProjectTool::Graph);
        }
        if self.code {
            out.push(ProjectTool::Read);
        }
        if self.writable {
            out.push(ProjectTool::Preview);
            out.push(ProjectTool::Apply);
            out.push(ProjectTool::Rollback);
        }
        if self.git && self.view {
            out.push(ProjectTool::GitStatus);
        }
        if self.git && self.code {
            out.push(ProjectTool::GitDiff);
        }
        if self.code && (!self.languages.is_empty() || (self.pending && self.run)) {
            out.push(ProjectTool::Lsp);
        }
        if !self.tasks.is_empty() || (self.pending && self.run) {
            out.push(ProjectTool::TaskStart);
            out.push(ProjectTool::TaskList);
            out.push(ProjectTool::TaskStatus);
            out.push(ProjectTool::TaskCancel);
        }
        out
    }

    pub(crate) fn definitions(&self) -> Vec<McpToolDefinition> {
        self.tools()
            .into_iter()
            .map(|t| t.definition(self))
            .collect()
    }

    pub(crate) fn to_json(&self) -> Value {
        json!({
            "pending": self.pending,
            "os": self.os,
            "arch": self.arch,
            "version": self.version,
            "remoteId": self.remote_id,
            "index": self.index,
            "tasks": self.tasks,
            "languages": self.languages,
            "code": self.code,
            "view": self.view,
            "writable": self.writable,
            "git": self.git,
            "run": self.run,
            "graph": self.graph,
        })
    }
}

fn is_safe_id(s: &str) -> bool {
    (1..=64).contains(&s.len())
        && s.bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
}

fn is_safe_hex64(s: &str) -> bool {
    s.len() == 64 && s.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))
}

fn is_safe_hex32(s: &str) -> bool {
    s.len() == 32 && s.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))
}

fn is_safe_version(s: &str) -> bool {
    (1..=48).contains(&s.len())
        && s.bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'+' | b'-'))
}

fn parse_id_list(val: Option<&Value>) -> Result<Vec<String>, &'static str> {
    let arr = val.and_then(Value::as_array).ok_or("protocol_mismatch")?;
    if arr.len() > 32 {
        return Err("protocol_mismatch");
    }
    let mut out = Vec::with_capacity(arr.len());
    for item in arr {
        let s = item.as_str().ok_or("protocol_mismatch")?;
        if !is_safe_id(s) {
            return Err("protocol_mismatch");
        }
        out.push(s.to_owned());
    }
    Ok(out)
}

fn check_only(map: &Map<String, Value>, allowed: &[&str]) -> bool {
    map.keys().all(|k| allowed.contains(&k.as_str()))
}

fn check_list(val: Option<&Value>, max: usize) -> Option<&Vec<Value>> {
    let arr = val?.as_array()?;
    (arr.len() <= max).then_some(arr)
}

fn check_num(val: Option<&Value>, min: i64) -> Option<i64> {
    val?.as_i64().filter(|&n| n >= min)
}

fn check_rel_path(val: Option<&Value>) -> bool {
    let Some(s) = val.and_then(Value::as_str) else {
        return false;
    };
    SyncedCodeProject::valid_text(s, 2048)
        && !s.contains(['\\', ':'])
        && !s.split('/').any(|p| matches!(p, "" | "." | ".."))
}

fn validate_cache(data: &Map<String, Value>) -> bool {
    if !check_only(
        data,
        &[
            "index",
            "watching",
            "files",
            "indexed",
            "dirty",
            "skipped",
            "incomplete",
            "revision",
            "graph",
        ],
    ) {
        return false;
    }
    if let Some(graph_val) = data.get("graph").filter(|v| !v.is_null()) {
        let Some(graph) = graph_val.as_object() else {
            return false;
        };
        if !check_only(
            graph,
            &["languages", "symbols", "references", "truncated_files"],
        ) {
            return false;
        }
        let Some(langs) = graph.get("languages").and_then(Value::as_object) else {
            return false;
        };
        if check_num(graph.get("symbols"), 0).is_none()
            || check_num(graph.get("references"), 0).is_none()
            || check_num(graph.get("truncated_files"), 0).is_none()
            || langs.len() > 64
            || !langs
                .iter()
                .all(|(k, v)| is_safe_id(k) && check_num(Some(v), 0).is_some())
        {
            return false;
        }
    }
    check_num(data.get("files"), 0).is_some()
        && check_num(data.get("skipped"), 0).is_some()
        && data.get("watching").is_some_and(Value::is_boolean)
        && data.get("indexed").is_some_and(Value::is_boolean)
        && data.get("dirty").is_some_and(Value::is_boolean)
        && data.get("incomplete").is_some_and(Value::is_boolean)
        && data
            .get("revision")
            .and_then(Value::as_str)
            .is_some_and(is_safe_hex32)
        && data
            .get("index")
            .and_then(Value::as_str)
            .is_some_and(|s| matches!(s, "memory" | "sqlite" | "fts"))
}

fn validate_search(
    result: &Map<String, Value>,
    args: &Map<String, Value>,
    caps: &ProjectCapabilities,
) -> bool {
    if result.get("unchanged") == Some(&Value::Bool(true)) {
        return check_only(result, &["unchanged", "revision", "result_sha256"])
            && result
                .get("result_sha256")
                .and_then(Value::as_str)
                .is_some_and(|h| {
                    is_safe_hex64(h)
                        && Some(h) == args.get("if_result_sha256").and_then(Value::as_str)
                })
            && result
                .get("revision")
                .and_then(Value::as_str)
                .is_some_and(is_safe_hex32);
    }
    if !check_only(
        result,
        &[
            "revision",
            "rows",
            "skipped",
            "incomplete",
            "next_path",
            "next_offset",
            "result_sha256",
        ],
    ) {
        return false;
    }
    if !result
        .get("revision")
        .and_then(Value::as_str)
        .is_some_and(is_safe_hex32)
        || check_num(result.get("skipped"), 0).is_none()
        || !result.get("incomplete").is_some_and(Value::is_boolean)
        || !result
            .get("result_sha256")
            .and_then(Value::as_str)
            .is_some_and(is_safe_hex64)
        || result
            .get("next_offset")
            .is_some_and(|v| !v.is_null() && check_num(Some(v), 0).is_none())
        || result
            .get("next_path")
            .is_some_and(|v| !v.is_null() && !check_rel_path(Some(v)))
    {
        return false;
    }
    let Some(rows) = check_list(result.get("rows"), 150) else {
        return false;
    };
    let kind = args.get("kind").and_then(Value::as_str).unwrap_or("");
    for row_val in rows {
        let Some(row) = row_val.as_object() else {
            return false;
        };
        if !check_rel_path(row.get("path")) {
            return false;
        }
        match kind {
            "file" => {
                if !check_only(row, &["path", "bytes"]) || check_num(row.get("bytes"), 0).is_none()
                {
                    return false;
                }
            }
            "symbol" => {
                if !check_only(row, &["path", "name", "kind", "line", "end_line"])
                    || !row.get("name").is_some_and(Value::is_string)
                    || !row
                        .get("kind")
                        .and_then(Value::as_str)
                        .is_some_and(is_safe_id)
                    || check_num(row.get("line"), 1).is_none()
                    || check_num(row.get("end_line"), 1).is_none()
                {
                    return false;
                }
            }
            _ => {
                if !caps.code
                    || !check_only(row, &["path", "line", "column", "text"])
                    || !row.get("text").is_some_and(Value::is_string)
                    || check_num(row.get("line"), 1).is_none()
                    || check_num(row.get("column"), 1).is_none()
                {
                    return false;
                }
            }
        }
    }
    true
}

fn validate_graph(
    result: &Map<String, Value>,
    args: &Map<String, Value>,
    caps: &ProjectCapabilities,
) -> bool {
    if !caps.view || !caps.graph {
        return false;
    }
    if result.get("unchanged") == Some(&Value::Bool(true)) {
        return validate_search(result, args, caps);
    }
    if !check_only(
        result,
        &[
            "revision",
            "resolution",
            "roots",
            "nodes",
            "edges",
            "truncated",
            "incomplete",
            "result_sha256",
        ],
    ) {
        return false;
    }
    let Some(nodes) = check_list(result.get("nodes"), 88) else {
        return false;
    };
    let Some(edges) = check_list(result.get("edges"), 80) else {
        return false;
    };
    let valid_id = |v: &Value| v.as_u64().is_some_and(|n| (n as usize) < nodes.len());
    let Some(roots) = check_list(result.get("roots"), 8) else {
        return false;
    };
    if !result
        .get("revision")
        .and_then(Value::as_str)
        .is_some_and(is_safe_hex32)
        || !result.get("incomplete").is_some_and(Value::is_boolean)
        || !roots.iter().all(valid_id)
    {
        return false;
    }
    if result.get("incomplete") == Some(&Value::Bool(true)) && !result.contains_key("resolution") {
        return check_only(
            result,
            &["revision", "roots", "nodes", "edges", "incomplete"],
        ) && nodes.is_empty()
            && edges.is_empty();
    }
    if !result
        .get("result_sha256")
        .and_then(Value::as_str)
        .is_some_and(is_safe_hex64)
        || result.get("resolution").and_then(Value::as_str) != Some("syntax")
        || !result.get("truncated").is_some_and(Value::is_boolean)
    {
        return false;
    }
    for n_val in nodes {
        let Some(node) = n_val.as_object() else {
            return false;
        };
        if !check_only(node, &["path", "name", "kind", "line", "end_line", "lang"])
            || !check_rel_path(node.get("path"))
            || !node
                .get("lang")
                .and_then(Value::as_str)
                .is_some_and(is_safe_id)
            || !node
                .get("kind")
                .and_then(Value::as_str)
                .is_some_and(is_safe_id)
            || !node
                .get("name")
                .and_then(Value::as_str)
                .is_some_and(|s| SyncedCodeProject::valid_text(s, 2048))
        {
            return false;
        }
        let Some(line) = check_num(node.get("line"), 1) else {
            return false;
        };
        if check_num(node.get("end_line"), line).is_none() {
            return false;
        }
    }
    for e_val in edges {
        let Some(edge) = e_val.as_object() else {
            return false;
        };
        if !check_only(edge, &["from", "to", "kind", "line", "ambiguous"])
            || !edge.get("from").is_some_and(valid_id)
            || !edge.get("to").is_some_and(valid_id)
            || check_num(edge.get("line"), 1).is_none()
            || edge.get("ambiguous").is_some_and(|v| !v.is_boolean())
            || !edge.get("kind").and_then(Value::as_str).is_some_and(|k| {
                matches!(k, "calls" | "contains" | "inherits" | "uses" | "imports")
            })
        {
            return false;
        }
    }
    true
}

fn validate_task(item: &Map<String, Value>, caps: &ProjectCapabilities, details: bool) -> bool {
    let mut allowed = vec![
        "task_id",
        "name",
        "state",
        "started",
        "finished",
        "exit_code",
    ];
    if details {
        allowed.extend([
            "tests",
            "errors",
            "warnings",
            "truncated",
            "cancel_requested",
        ]);
        if caps.code {
            allowed.push("diagnostics");
        }
    }
    if !check_only(item, &allowed) {
        return false;
    }
    if !item
        .get("task_id")
        .and_then(Value::as_str)
        .is_some_and(is_safe_hex32)
        || !item
            .get("name")
            .and_then(Value::as_str)
            .is_some_and(|n| caps.tasks.iter().any(|t| t == n))
        || !item.get("state").and_then(Value::as_str).is_some_and(|s| {
            matches!(
                s,
                "queued"
                    | "running"
                    | "succeeded"
                    | "failed"
                    | "cancelled"
                    | "timed_out"
                    | "interrupted"
                    | "policy_changed"
            )
        })
        || check_num(item.get("started"), 0).is_none()
        || item
            .get("finished")
            .is_some_and(|v| !v.is_null() && check_num(Some(v), 0).is_none())
        || item
            .get("exit_code")
            .is_some_and(|v| !v.is_null() && !v.is_i64())
    {
        return false;
    }
    if let Some(cr) = item.get("cancel_requested") {
        if !cr.is_boolean() {
            return false;
        }
    }
    if item.contains_key("errors")
        && (check_num(item.get("errors"), 0).is_none()
            || check_num(item.get("warnings"), 0).is_none()
            || !item.get("truncated").is_some_and(Value::is_boolean))
    {
        return false;
    }
    if let Some(tests_val) = item.get("tests").filter(|v| !v.is_null()) {
        let Some(tests) = tests_val.as_object() else {
            return false;
        };
        if !check_only(tests, &["passed", "failed", "skipped"])
            || check_num(tests.get("passed"), 0).is_none()
            || check_num(tests.get("failed"), 0).is_none()
            || check_num(tests.get("skipped"), 0).is_none()
        {
            return false;
        }
    }
    if let Some(diag_val) = item.get("diagnostics") {
        let Some(rows) = check_list(Some(diag_val), 24) else {
            return false;
        };
        for r_val in rows {
            let Some(row) = r_val.as_object() else {
                return false;
            };
            if !check_only(row, &["path", "line", "column", "severity", "message"])
                || !check_rel_path(row.get("path"))
                || check_num(row.get("line"), 0).is_none()
                || row
                    .get("column")
                    .is_some_and(|v| !v.is_null() && check_num(Some(v), 0).is_none())
                || !row
                    .get("severity")
                    .and_then(Value::as_str)
                    .is_some_and(|s| matches!(s, "error" | "warning"))
                || row
                    .get("message")
                    .is_some_and(|v| !v.is_null() && !v.is_string())
            {
                return false;
            }
        }
    }
    true
}

pub(crate) fn validate_project_response(
    op: &str,
    args: &Map<String, Value>,
    result: &Map<String, Value>,
    target: &SyncedCodeProject,
    grant: Option<&ProjectCapabilities>,
) -> Result<(), &'static str> {
    if op == "hello" || op == "status" {
        if !check_only(
            result,
            &[
                "protocol",
                "version",
                "os",
                "arch",
                "project",
                "access",
                "writable",
                "git",
                "index",
                "tasks",
                "languages",
                "cache",
                "graph",
            ],
        ) {
            return Err("protocol_mismatch");
        }
        let caps = ProjectCapabilities::from_hello(target, result)?;
        if !is_safe_id(&caps.arch)
            || !result.get("git").is_some_and(Value::is_boolean)
            || result.get("graph").is_some_and(|v| !v.is_boolean())
            || (caps.graph && !caps.view)
            || (!caps.code && !caps.languages.is_empty())
            || (!caps.view
                && (caps.git
                    || caps.index != "memory"
                    || result.get("cache").is_some_and(|v| !v.is_null())))
        {
            return Err("protocol_mismatch");
        }
        if let Some(g) = grant {
            if caps.remote_id != g.remote_id
                || caps.os != g.os
                || caps.arch != g.arch
                || caps.version != g.version
                || caps.git != g.git
                || caps.graph != g.graph
                || caps.index != g.index
                || caps.tasks != g.tasks
                || caps.languages != g.languages
            {
                return Err("protocol_mismatch");
            }
        }
        if let Some(cache_val) = result.get("cache").filter(|v| !v.is_null()) {
            let Some(cache_obj) = cache_val.as_object() else {
                return Err("protocol_mismatch");
            };
            if !validate_cache(cache_obj) {
                return Err("protocol_mismatch");
            }
        }
        return Ok(());
    }

    let caps = grant.ok_or("protocol_mismatch")?;
    let valid = match op {
        "refresh" => validate_cache(result),
        "search" => validate_search(result, args, caps),
        "graph" => validate_graph(result, args, caps),
        "read" => {
            check_only(result, &["files"])
                && args
                    .get("files")
                    .and_then(Value::as_array)
                    .zip(check_list(result.get("files"), 12))
                    .is_some_and(|(req_files, rows)| {
                        req_files.len() == rows.len()
                            && rows.iter().enumerate().all(|(i, row_val)| {
                                let Some(req) = req_files[i].as_object() else {
                                    return false;
                                };
                                let Some(row) = row_val.as_object() else {
                                    return false;
                                };
                                if !check_only(
                                    row,
                                    &[
                                        "path",
                                        "sha256",
                                        "encoding",
                                        "start_line",
                                        "content",
                                        "unchanged",
                                        "next_start_line",
                                        "next_column",
                                    ],
                                ) {
                                    return false;
                                }
                                let expected_enc = req
                                    .get("encoding")
                                    .and_then(Value::as_str)
                                    .unwrap_or("utf-8");
                                if !check_rel_path(row.get("path"))
                                    || row.get("path") != req.get("path")
                                    || !row
                                        .get("sha256")
                                        .and_then(Value::as_str)
                                        .is_some_and(is_safe_hex64)
                                    || row.get("encoding").and_then(Value::as_str)
                                        != Some(expected_enc)
                                {
                                    return false;
                                }
                                if row.get("unchanged") == Some(&Value::Bool(true)) {
                                    row.get("sha256") == req.get("if_sha256")
                                        && !row.contains_key("content")
                                } else {
                                    row.get("content").is_some_and(Value::is_string)
                                        && check_num(row.get("start_line"), 1).is_some()
                                        && row.get("next_start_line").is_none_or(|v| {
                                            v.is_null() || check_num(Some(v), 1).is_some()
                                        })
                                        && row.get("next_column").is_none_or(|v| {
                                            v.is_null() || check_num(Some(v), 1).is_some()
                                        })
                                }
                            })
                    })
        }
        "describe" => {
            check_only(result, &["applied", "diff", "files"])
                && check_list(result.get("files"), 12).is_some_and(|files| {
                    result.get("applied").is_some_and(Value::is_boolean)
                        && result.get("diff").is_some_and(Value::is_string)
                        && !files.is_empty()
                        && files.iter().all(|f| check_rel_path(Some(f)))
                })
        }
        "preview" => {
            if !check_only(result, &["changed", "change_id", "diff", "files"]) {
                false
            } else if result.get("changed") == Some(&Value::Bool(false)) {
                result.len() == 1
            } else {
                result.get("changed") == Some(&Value::Bool(true))
                    && result
                        .get("change_id")
                        .and_then(Value::as_str)
                        .is_some_and(is_safe_hex32)
                    && result.get("diff").is_some_and(Value::is_string)
                    && check_list(result.get("files"), 12).is_some_and(|rows| {
                        rows.iter().all(|rv| {
                            rv.as_object().is_some_and(|row| {
                                check_only(row, &["path", "original_sha256", "sha256"])
                                    && check_rel_path(row.get("path"))
                                    && row
                                        .get("sha256")
                                        .and_then(Value::as_str)
                                        .is_some_and(is_safe_hex64)
                                    && row.get("original_sha256").is_none_or(|v| {
                                        v.is_null() || v.as_str().is_some_and(is_safe_hex64)
                                    })
                            })
                        })
                    })
            }
        }
        "apply" | "rollback" => {
            check_only(
                result,
                &[
                    "change_id",
                    "files",
                    "count",
                    "rolled_back",
                    "failed_path",
                    "error",
                ],
            ) && check_list(result.get("files"), 12).is_some_and(|files| {
                files.iter().all(|f| check_rel_path(Some(f)))
                    && result.get("count").and_then(Value::as_u64) == Some(files.len() as u64)
                    && result.get("change_id") == args.get("change_id")
                    && result.get("rolled_back").and_then(Value::as_bool) == Some(op == "rollback")
                    && result.get("error").is_none_or(|err| {
                        err.is_null()
                            || (err.as_str().is_some_and(is_safe_id)
                                && check_rel_path(result.get("failed_path")))
                    })
            })
        }
        "git_status" => {
            check_only(result, &["files", "omitted"])
                && check_num(result.get("omitted"), 0).is_some()
                && check_list(result.get("files"), 150).is_some_and(|rows| {
                    rows.iter().all(|rv| {
                        rv.as_object().is_some_and(|row| {
                            check_only(row, &["path", "xy"])
                                && check_rel_path(row.get("path"))
                                && row.get("xy").and_then(Value::as_str).is_some_and(|xy| {
                                    xy.len() == 2
                                        && xy.bytes().all(|b| {
                                            matches!(
                                                b,
                                                b' ' | b'M'
                                                    | b'A'
                                                    | b'D'
                                                    | b'R'
                                                    | b'C'
                                                    | b'U'
                                                    | b'T'
                                                    | b'?'
                                                    | b'!'
                                            )
                                        })
                                })
                        })
                    })
                })
        }
        "git_diff" => {
            check_only(result, &["path", "staged", "diff", "truncated"])
                && result.get("path") == args.get("path")
                && result.get("diff").is_some_and(Value::is_string)
                && result.get("staged").and_then(Value::as_bool)
                    == Some(args.get("staged").and_then(Value::as_bool).unwrap_or(false))
                && result.get("truncated").is_some_and(Value::is_boolean)
        }
        "task_list" => {
            check_only(result, &["tasks"])
                && check_list(result.get("tasks"), 52).is_some_and(|items| {
                    items.iter().all(|it| {
                        it.as_object()
                            .is_some_and(|m| validate_task(m, caps, false))
                    })
                })
        }
        "task_start" | "task_status" | "task_cancel" => {
            validate_task(result, caps, op != "task_start")
                && if op == "task_start" {
                    result.get("name") == args.get("name")
                } else {
                    result.get("task_id") == args.get("task_id")
                }
        }
        "lsp" => {
            let method = args.get("method").and_then(Value::as_str).unwrap_or("");
            if method == "hover" {
                check_only(result, &["text", "truncated"])
                    && result.get("text").is_some_and(Value::is_string)
                    && result.get("truncated").is_some_and(Value::is_boolean)
            } else {
                check_only(result, &["rows", "omitted"])
                    && check_num(result.get("omitted"), 0).is_some()
                    && check_list(result.get("rows"), 80).is_some_and(|rows| {
                        rows.iter().all(|rv| {
                            rv.as_object().is_some_and(|row| {
                                if method == "diagnostic" {
                                    check_only(row, &["line", "column", "severity", "message"])
                                        && check_num(row.get("line"), 1).is_some()
                                        && check_num(row.get("column"), 1).is_some()
                                        && row.get("message").is_some_and(Value::is_string)
                                        && row.get("severity").is_none_or(|v| {
                                            v.is_null() || check_num(Some(v), 0).is_some()
                                        })
                                } else {
                                    check_only(row, &["line", "column", "path"])
                                        && check_num(row.get("line"), 1).is_some()
                                        && check_num(row.get("column"), 1).is_some()
                                        && check_rel_path(row.get("path"))
                                }
                            })
                        })
                    })
            }
        }
        _ => false,
    };
    if valid {
        Ok(())
    } else {
        Err("protocol_mismatch")
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn project_paths_follow_client_label_rules_for_unicode_whitespace() {
        for name in [
            "api-key\u{a0}=value.txt",
            "secret\u{3000}=file",
            "Token =.txt",
        ] {
            assert!(!check_rel_path(Some(&json!(name))), "{name}");
        }
        assert!(check_rel_path(Some(&json!("目录/token_store.rs"))));
    }

    #[test]
    fn validate_lsp_rejects_cross_method_fields_and_invalid_severity() {
        let target = SyncedCodeProject {
            access: "code".into(),
            ..Default::default()
        };
        let caps = ProjectCapabilities::pending(&target);
        let diag_ok = json!({
            "rows": [{ "line": 1, "column": 2, "severity": 1, "message": "warn" }],
            "omitted": 0
        });
        let diag_args: Map<String, Value> =
            serde_json::from_value(json!({ "method": "diagnostic", "path": "a.rs" })).unwrap();
        assert!(validate_project_response(
            "lsp",
            &diag_args,
            diag_ok.as_object().unwrap(),
            &target,
            Some(&caps)
        )
        .is_ok());

        let diag_bad_sev = json!({
            "rows": [{ "line": 1, "column": 2, "severity": "error", "message": "warn" }],
            "omitted": 0
        });
        assert!(validate_project_response(
            "lsp",
            &diag_args,
            diag_bad_sev.as_object().unwrap(),
            &target,
            Some(&caps)
        )
        .is_err());

        let def_args: Map<String, Value> = serde_json::from_value(
            json!({ "method": "definition", "path": "a.rs", "line": 1, "column": 1 }),
        )
        .unwrap();
        let def_extra = json!({
            "rows": [{ "line": 1, "column": 2, "path": "b.rs", "severity": 1 }],
            "omitted": 0
        });
        assert!(validate_project_response(
            "lsp",
            &def_args,
            def_extra.as_object().unwrap(),
            &target,
            Some(&caps)
        )
        .is_err());
    }
}
