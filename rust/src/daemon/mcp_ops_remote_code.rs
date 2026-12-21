//! Experimental remote-code tools (`read_remote_code`, `search_remote_code`,
//! `find_remote_files`, `replace_remote_code`, `run_remote_bash`) for daemon SSH sessions.
use std::{
    collections::{HashMap, HashSet, VecDeque},
    sync::Arc,
    time::{Duration, Instant},
};

use base64::Engine as _;
use serde_json::{json, Map, Value};
use sha2::{Digest, Sha256};
use tokio::sync::Mutex;
use tokio_util::sync::CancellationToken;

use crate::api::agent_ops::{
    run_code_query_capture, run_exec_capture, ssh_read_remote_text, ssh_validate_remote_text,
    ssh_write_remote_text, RemoteWriteRequest,
};

use super::ops_parsers::{
    clean_ssh_output_text, contains_sensitive_output, generate_remote_backup_suffix,
    has_ssh_control_characters, is_protected_config, is_protected_path, is_valid_agent_command,
    is_valid_agent_path, prefix_safe_utf16, quote_posix_path, truncate_tool_output,
    unified_diff_between, utf16_len,
};

const CACHE_CAPACITY_BYTES: usize = 12 * 1024 * 1024;
const CACHE_MAX_ENTRIES: usize = 96;
const CACHE_LIFETIME: Duration = Duration::from_secs(120);
const FRESH_DOC_INTERVAL: Duration = Duration::from_secs(5);
const FRESH_QUERY_INTERVAL: Duration = Duration::from_secs(30);
const MAX_FILE_BYTES: usize = 2 * 1024 * 1024;
const BUILD_LOG_LIMIT: usize = 256 * 1024;

#[derive(Clone)]
struct CachedDoc {
    sha256: String,
    size_bytes: u32,
    text: String,
    blocks: Vec<usize>,
    lines: usize,
    cost: usize,
}

impl CachedDoc {
    fn from_raw(raw_text: &str, sha256: String, size_bytes: u32) -> Self {
        let trimmed = raw_text.strip_prefix('\u{feff}').unwrap_or(raw_text);
        let text = trimmed.replace("\r\n", "\n").replace('\r', "\n");
        let mut blocks = Vec::new();
        let mut lines = 0usize;
        let mut start = 0usize;
        while start < text.len() {
            if lines.is_multiple_of(128) {
                blocks.push(start);
            }
            lines += 1;
            match text[start..].find('\n') {
                Some(rel) => start = start + rel + 1,
                None => break,
            }
        }
        let cost = (raw_text.len() + text.len()) * 2 + blocks.len() * 16 + 256;
        Self {
            sha256,
            size_bytes,
            text,
            blocks,
            lines,
            cost,
        }
    }

    fn line_offset(&self, line: usize) -> usize {
        if line > self.lines {
            return self.text.len();
        }
        let index = line - 1;
        let mut start = self.blocks[index / 128];
        for _ in 0..(index % 128) {
            if let Some(rel) = self.text[start..].find('\n') {
                start += rel + 1;
            }
        }
        start
    }

    fn utf16_to_byte_offset(
        &self,
        byte_base: usize,
        utf16_col_offset: usize,
        line_limit_byte: usize,
    ) -> Option<usize> {
        let slice = &self.text[byte_base..line_limit_byte];
        let mut units = 0usize;
        for (rel_byte, ch) in slice.char_indices() {
            if units == utf16_col_offset {
                return Some(byte_base + rel_byte);
            }
            units += ch.len_utf16();
            if units > utf16_col_offset {
                // Mid-surrogate offset
                return None;
            }
        }
        if units == utf16_col_offset {
            Some(line_limit_byte)
        } else {
            None
        }
    }

    fn page(
        &self,
        range: &Map<String, Value>,
        budget: usize,
    ) -> Result<Map<String, Value>, &'static str> {
        let start = range
            .get("start_line")
            .and_then(Value::as_u64)
            .map_or(1, |v| v as usize)
            .min(self.lines + 1);
        let column = range
            .get("start_column")
            .and_then(Value::as_u64)
            .map_or(1, |v| v as usize);
        let max_lines = range
            .get("max_lines")
            .and_then(Value::as_u64)
            .map_or(120, |v| v as usize);
        let last = (self.lines + 1).min(start + max_lines);
        let base = self.line_offset(start);
        let bound = self.line_offset(last);
        let next_line_bound = if start < self.lines + 1 {
            self.line_offset(start + 1).min(bound)
        } else {
            bound
        };
        let offset = if column > 1 {
            if start > self.lines {
                return Err("invalid_start_column");
            }
            let Some(off) = self.utf16_to_byte_offset(base, column - 1, next_line_bound) else {
                return Err("invalid_start_column");
            };
            if off >= next_line_bound && next_line_bound > base {
                return Err("invalid_start_column");
            }
            off
        } else {
            base
        };
        if offset > bound {
            return Err("invalid_start_column");
        }

        let mut content = prefix_safe_utf16(&self.text[offset..bound], budget).to_owned();
        while serde_json::to_string(&content).map_or(usize::MAX, |s| s.len()) > budget + 2 {
            let next_len = (utf16_len(&content) * 3) / 4;
            content = prefix_safe_utf16(&content, next_len).to_owned();
            if content.is_empty() {
                break;
            }
        }
        if offset + content.len() < bound {
            if let Some(nl) = content.rfind('\n') {
                content.truncate(nl + 1);
            }
        }
        let breaks = content.bytes().filter(|&b| b == b'\n').count();
        let next = start + breaks;
        let partial = offset + content.len() < self.text.len() && !content.ends_with('\n');

        let mut out = Map::new();
        out.insert("start_line".into(), json!(start));
        let end_line =
            next.saturating_sub(usize::from(content.is_empty() || content.ends_with('\n')));
        out.insert("end_line".into(), json!(end_line));
        if column > 1 {
            out.insert("start_column".into(), json!(column));
        }
        out.insert("total_lines".into(), json!(self.lines));
        out.insert("content".into(), Value::String(content.clone()));
        if offset + content.len() < self.text.len() {
            out.insert("next_start_line".into(), json!(next));
        }
        if partial {
            out.insert("next_column".into(), json!(column + utf16_len(&content)));
        }
        Ok(out)
    }
}

#[derive(Clone)]
struct QueryWindow {
    start: usize,
    rows: Vec<Value>,
    more: bool,
    skipped: u64,
    incomplete: bool,
}

impl QueryWindow {
    fn covers(&self, offset: usize) -> bool {
        offset >= self.start
            && (offset < self.start + self.rows.len()
                || (!self.more && offset == self.start + self.rows.len()))
    }

    fn page(&self, root: &str, offset: usize, limit: usize, cached: bool) -> Value {
        let mut page = Vec::new();
        let mut remaining: isize = 14000;
        for row in self.rows.iter().skip(offset - self.start).take(limit) {
            let len = serde_json::to_string(row).map_or(0, |s| s.len()) as isize;
            remaining -= len + 1;
            if remaining < 0 && !page.is_empty() {
                break;
            }
            page.push(row.clone());
        }
        let next = offset + page.len();
        let mut obj = Map::new();
        obj.insert("root".into(), Value::String(root.to_owned()));
        obj.insert("offset".into(), json!(offset));
        obj.insert("rows".into(), Value::Array(page));
        if cached {
            obj.insert("cached".into(), Value::Bool(true));
        }
        if self.more || next < self.start + self.rows.len() {
            obj.insert("next_offset".into(), json!(next));
        }
        if self.skipped > 0 {
            obj.insert("skipped".into(), json!(self.skipped));
        }
        if self.incomplete {
            obj.insert(
                "incomplete".into(),
                Value::String("scan_limit_narrow_root_or_globs".into()),
            );
        }
        Value::Object(obj)
    }
}

#[derive(Clone)]
struct BuildLog {
    cwd: String,
    stdout: String,
    stderr: String,
    exit_code: Option<i32>,
    duration_ms: u64,
    timed_out: bool,
    cancelled: bool,
    truncated_capture: bool,
    sudo_password_required: bool,
}

impl BuildLog {
    fn total_len(&self) -> usize {
        utf16_len(&self.stdout) + utf16_len(&self.stderr)
    }

    fn slice_utf16(
        text: &str,
        start_units: usize,
        size_units: usize,
    ) -> Result<&str, &'static str> {
        let total = utf16_len(text);
        if start_units >= total || size_units == 0 {
            return Ok("");
        }
        let mut units = 0usize;
        let mut start_byte = None;
        for (idx, ch) in text.char_indices() {
            if units == start_units {
                start_byte = Some(idx);
                break;
            }
            units += ch.len_utf16();
            if units > start_units {
                return Err("invalid_offset");
            }
        }
        let sb = start_byte.ok_or("invalid_offset")?;
        Ok(prefix_safe_utf16(&text[sb..], size_units))
    }

    fn page(
        &self,
        id: &str,
        offset: usize,
        mut budget: usize,
        cached: bool,
    ) -> Result<Value, &'static str> {
        let out_units = utf16_len(&self.stdout);
        let total = self.total_len();
        if offset > total {
            return Err("invalid_offset");
        }
        let mut stdout_part;
        let mut stderr_part;
        loop {
            stdout_part = Self::slice_utf16(&self.stdout, offset, budget)?;
            let out_slice_units = utf16_len(stdout_part);
            stderr_part = if offset + out_slice_units < out_units {
                ""
            } else {
                let err_off = offset.saturating_sub(out_units);
                let rem = budget.saturating_sub(out_slice_units);
                Self::slice_utf16(&self.stderr, err_off, rem)?
            };
            let wire_len = serde_json::to_string(stdout_part).map_or(0, |s| s.len())
                + serde_json::to_string(stderr_part).map_or(0, |s| s.len());
            if wire_len <= 18000 || budget <= 64 {
                break;
            }
            budget = (budget * 3) / 4;
        }
        let next = offset + utf16_len(stdout_part) + utf16_len(stderr_part);
        let mut map = Map::new();
        map.insert(
            "exitCode".into(),
            self.exit_code.map_or(Value::Null, |c| json!(c)),
        );
        map.insert("stdout".into(), Value::String(stdout_part.to_owned()));
        map.insert("stderr".into(), Value::String(stderr_part.to_owned()));
        map.insert("durationMs".into(), json!(self.duration_ms));
        map.insert("timedOut".into(), json!(self.timed_out));
        map.insert("cancelled".into(), json!(self.cancelled));
        map.insert(
            "truncated".into(),
            json!(self.truncated_capture || next < total),
        );
        map.insert(
            "sudoPasswordRequired".into(),
            json!(self.sudo_password_required),
        );
        map.insert(
            "completionKnown".into(),
            json!(self.exit_code.is_some() && !self.timed_out && !self.cancelled),
        );
        map.insert("cwd".into(), Value::String(self.cwd.clone()));
        if cached {
            map.insert("cached".into(), Value::Bool(true));
        }
        if cached || next < total {
            map.insert("output_id".into(), Value::String(id.to_owned()));
        }
        if next < total {
            map.insert("next_offset".into(), json!(next));
        }
        if next < out_units && !self.stderr.is_empty() {
            map.insert("stderr_offset".into(), json!(out_units));
        }
        if self.truncated_capture {
            map.insert("capture_limit_reached".into(), Value::Bool(true));
        }
        if self.timed_out || self.cancelled {
            map.insert(
                "note".into(),
                Value::String("Execution interrupted. Verify remote state before retrying.".into()),
            );
        }
        Ok(Value::Object(map))
    }
}

#[derive(Clone)]
enum CachePayload {
    Doc(CachedDoc),
    Query(QueryWindow),
    Log(BuildLog),
}

struct CacheEntry {
    payload: CachePayload,
    cost: usize,
    at: Instant,
}

#[derive(Default)]
struct CacheInner {
    entries: HashMap<(String, String), CacheEntry>,
    order: VecDeque<(String, String)>,
    total_cost: usize,
    revision: u64,
}

pub(crate) struct RemoteCodeCache {
    inner: Mutex<CacheInner>,
}

impl RemoteCodeCache {
    pub(crate) fn new() -> Arc<Self> {
        Arc::new(Self {
            inner: Mutex::new(CacheInner::default()),
        })
    }

    pub(crate) async fn revision(&self) -> u64 {
        self.inner.lock().await.revision
    }

    pub(crate) async fn invalidate(&self) {
        let mut guard = self.inner.lock().await;
        Self::purge_where(&mut guard, |e| !matches!(e.payload, CachePayload::Log(_)));
        guard.revision += 1;
    }

    pub(crate) async fn clear(&self) {
        let mut guard = self.inner.lock().await;
        guard.entries.clear();
        guard.order.clear();
        guard.total_cost = 0;
        guard.revision += 1;
    }

    fn purge_where(guard: &mut CacheInner, mut pred: impl FnMut(&CacheEntry) -> bool) {
        let to_remove: Vec<(String, String)> = guard
            .entries
            .iter()
            .filter(|(_, e)| pred(e))
            .map(|(k, _)| k.clone())
            .collect();
        for key in to_remove {
            if let Some(entry) = guard.entries.remove(&key) {
                guard.total_cost = guard.total_cost.saturating_sub(entry.cost);
            }
            guard.order.retain(|k| k != &key);
        }
    }

    async fn lookup(&self, session_id: &str, subkey: &str) -> Option<(CachePayload, Instant)> {
        let mut guard = self.inner.lock().await;
        let now = Instant::now();
        Self::purge_where(&mut guard, |e| now.duration_since(e.at) >= CACHE_LIFETIME);
        let key = (session_id.to_owned(), subkey.to_owned());
        let entry = guard.entries.get(&key)?;
        let out = (entry.payload.clone(), entry.at);
        guard.order.retain(|k| k != &key);
        guard.order.push_back(key);
        Some(out)
    }

    async fn remove(&self, session_id: &str, subkey: &str) {
        let mut guard = self.inner.lock().await;
        let key = (session_id.to_owned(), subkey.to_owned());
        if let Some(old) = guard.entries.remove(&key) {
            guard.total_cost = guard.total_cost.saturating_sub(old.cost);
        }
        guard.order.retain(|k| k != &key);
    }

    async fn store(
        &self,
        session_id: &str,
        subkey: &str,
        payload: CachePayload,
        cost: usize,
        expected_revision: u64,
    ) {
        if cost > CACHE_CAPACITY_BYTES {
            return;
        }
        let mut guard = self.inner.lock().await;
        if guard.revision != expected_revision {
            return;
        }
        let key = (session_id.to_owned(), subkey.to_owned());
        if let Some(old) = guard.entries.remove(&key) {
            guard.total_cost = guard.total_cost.saturating_sub(old.cost);
        }
        guard.order.retain(|k| k != &key);
        while !guard.entries.is_empty()
            && (guard.total_cost + cost > CACHE_CAPACITY_BYTES
                || guard.entries.len() >= CACHE_MAX_ENTRIES)
        {
            if let Some(oldest) = guard.order.pop_front() {
                if let Some(e) = guard.entries.remove(&oldest) {
                    guard.total_cost = guard.total_cost.saturating_sub(e.cost);
                }
            } else {
                break;
            }
        }
        guard.total_cost += cost;
        guard.order.push_back(key.clone());
        guard.entries.insert(
            key,
            CacheEntry {
                payload,
                cost,
                at: Instant::now(),
            },
        );
    }
}

pub(crate) fn is_remote_code_tool(name: &str) -> bool {
    matches!(
        name,
        "read_remote_code"
            | "search_remote_code"
            | "find_remote_files"
            | "replace_remote_code"
            | "run_remote_bash"
    )
}

pub(crate) fn remote_code_tool_writes(name: &str) -> bool {
    matches!(name, "replace_remote_code" | "run_remote_bash")
}

#[allow(clippy::too_many_arguments)]
pub(crate) async fn execute_remote_code_tool(
    tool: &str,
    arguments: &Map<String, Value>,
    session_id: &str,
    ssh_session_id: u32,
    cache: &Arc<RemoteCodeCache>,
    cancel: &CancellationToken,
) -> Map<String, Value> {
    let wrap_err = |code: &str| {
        let mut m = Map::new();
        m.insert("session_id".into(), Value::String(session_id.to_owned()));
        m.insert("error".into(), Value::String(code.to_owned()));
        m
    };

    if let Some(sid) = arguments.get("session_id") {
        if sid.as_str() != Some(session_id) {
            return wrap_err("invalid_arguments");
        }
    }
    if let Some(purpose) = arguments.get("purpose") {
        let Some(p) = purpose.as_str() else {
            return wrap_err("invalid_arguments");
        };
        if p.trim().is_empty() || utf16_len(p) > 2000 {
            return wrap_err("invalid_arguments");
        }
    }
    if !validate_remote_code_arguments(tool, arguments) {
        return wrap_err("invalid_arguments");
    }

    let res = match tool {
        "read_remote_code" => exec_read(arguments, session_id, ssh_session_id, cache, cancel).await,
        "find_remote_files" | "search_remote_code" => {
            exec_query(tool, arguments, session_id, ssh_session_id, cache, cancel).await
        }
        "replace_remote_code" => exec_replace(arguments, ssh_session_id, cache, cancel).await,
        "run_remote_bash" => exec_bash(arguments, session_id, ssh_session_id, cache, cancel).await,
        _ => Err("invalid_arguments".to_owned()),
    };

    let mut out = Map::new();
    out.insert("session_id".into(), Value::String(session_id.to_owned()));
    match res {
        Ok(val) => {
            if let Value::Object(obj) = val {
                for (k, v) in obj {
                    out.insert(k, v);
                }
            }
        }
        Err(code) => {
            out.insert("error".into(), Value::String(code));
        }
    }
    out
}

fn check_cancelled(cancel: &CancellationToken) -> Result<(), String> {
    if cancel.is_cancelled() {
        Err("disabled_or_disconnected".into())
    } else {
        Ok(())
    }
}

fn validate_path_arg(raw: Option<&Value>, directory: bool) -> Result<String, String> {
    let Some(s) = raw.and_then(Value::as_str) else {
        return Err("invalid_or_protected_path".into());
    };
    if !is_valid_agent_path(s, directory) || is_protected_path(s) || contains_sensitive_output(s) {
        return Err("invalid_or_protected_path".into());
    }
    Ok(s.to_owned())
}

fn map_file_ops_err(err: &anyhow::Error) -> &'static str {
    let first = err.to_string();
    let code = first.lines().next().unwrap_or("");
    match code {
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

fn is_sha256_hex(s: &str) -> bool {
    s.len() == 64
        && s.bytes()
            .all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase())
}

type DocLoadResult = Result<(CachedDoc, bool, bool), String>;

struct DocLoadRequest<'a> {
    session_id: &'a str,
    ssh_session_id: u32,
    path: &'a str,
    encoding: &'a str,
    cache: &'a Arc<RemoteCodeCache>,
    cancel: &'a CancellationToken,
    refresh: bool,
    if_sha256: Option<&'a str>,
}

async fn load_document(req: DocLoadRequest<'_>) -> DocLoadResult {
    let DocLoadRequest {
        session_id,
        ssh_session_id,
        path,
        encoding,
        cache,
        cancel,
        refresh,
        if_sha256,
    } = req;
    check_cancelled(cancel)?;
    let key = format!("file:{encoding}:{path}");
    let version = cache.revision().await;
    let cached = cache.lookup(session_id, &key).await;
    let old = match cached {
        Some((CachePayload::Doc(doc), at)) => {
            if !refresh && at.elapsed() < FRESH_DOC_INTERVAL {
                return Ok((doc, true, false));
            }
            cache.remove(session_id, &key).await;
            Some(doc)
        }
        _ => None,
    };

    let known = old
        .as_ref()
        .map(|d| d.sha256.clone())
        .or_else(|| if_sha256.map(ToOwned::to_owned));

    let read_fut = ssh_read_remote_text(
        ssh_session_id,
        path.to_owned(),
        false,
        Some(encoding.to_owned()),
        known.clone(),
    );
    let file = tokio::select! {
        biased;
        _ = cancel.cancelled() => return Err("disabled_or_disconnected".into()),
        res = tokio::time::timeout(Duration::from_secs(32), read_fut) => match res {
            Ok(Ok(f)) => f,
            Ok(Err(e)) => return Err(map_file_ops_err(&e).to_owned()),
            Err(_) => return Err("timeout".into()),
        }
    };
    check_cancelled(cancel)?;

    if file.used_sudo || (file.unchanged && known.as_deref() != Some(file.sha256.as_str())) {
        return Err("invalid_snapshot".into());
    }
    if file.unchanged && old.is_none() {
        let doc = CachedDoc::from_raw("", file.sha256, file.size_bytes);
        return Ok((doc, false, true));
    }
    if !file.unchanged && contains_sensitive_output(&file.text) {
        return Err("sensitive".into());
    }
    let doc = if file.unchanged {
        old.unwrap()
    } else {
        CachedDoc::from_raw(&file.text, file.sha256, file.size_bytes)
    };
    let cost = doc.cost;
    cache
        .store(
            session_id,
            &key,
            CachePayload::Doc(doc.clone()),
            cost,
            version,
        )
        .await;
    Ok((doc, file.unchanged, false))
}

async fn exec_read(
    args: &Map<String, Value>,
    session_id: &str,
    ssh_session_id: u32,
    cache: &Arc<RemoteCodeCache>,
    cancel: &CancellationToken,
) -> Result<Value, String> {
    let batch = args.get("files").and_then(Value::as_array);
    if batch.is_some() == args.contains_key("path") {
        return Err("supply_path_or_files".into());
    }
    let ranges: Vec<Map<String, Value>> = match batch {
        None => vec![args.clone()],
        Some(items) => items
            .iter()
            .map(|item| {
                let mut merged = args.clone();
                if let Some(obj) = item.as_object() {
                    for (k, v) in obj {
                        merged.insert(k.clone(), v.clone());
                    }
                }
                merged
            })
            .collect(),
    };
    let budget = 13000 / ranges.len().max(1);
    let mut paths_wire = 0usize;
    for r in &ranges {
        let p = validate_path_arg(r.get("path"), false)?;
        paths_wire += serde_json::to_string(&p).map_or(p.len(), |s| s.len());
    }
    if paths_wire > 5400 {
        return Err("split_long_paths".into());
    }

    let mut results = Vec::with_capacity(ranges.len());
    let mut resolved_docs: HashMap<(String, String), DocLoadResult> = HashMap::new();

    for range in &ranges {
        check_cancelled(cancel)?;
        let path = validate_path_arg(range.get("path"), false)?;
        let encoding = range
            .get("encoding")
            .and_then(Value::as_str)
            .unwrap_or("utf-8")
            .to_owned();
        let known = range.get("if_sha256").and_then(Value::as_str);
        if let Some(k) = known {
            if !is_sha256_hex(k) {
                results.push(json!({ "path": path, "error": "invalid_sha256" }));
                continue;
            }
        }
        let doc_key = (path.clone(), encoding.clone());
        let doc_res = if let Some(cached_res) = resolved_docs.get(&doc_key) {
            cached_res.clone()
        } else {
            let shared_known = known.filter(|k| {
                ranges.iter().all(|r| {
                    r.get("path").and_then(Value::as_str) != Some(path.as_str())
                        || r.get("if_sha256").and_then(Value::as_str) == Some(*k)
                })
            });
            let refresh = args.get("refresh") == Some(&Value::Bool(true))
                || ranges.iter().any(|r| {
                    r.get("path").and_then(Value::as_str) == Some(path.as_str())
                        && r.contains_key("if_sha256")
                });
            let loaded = load_document(DocLoadRequest {
                session_id,
                ssh_session_id,
                path: &path,
                encoding: &encoding,
                cache,
                cancel,
                refresh,
                if_sha256: shared_known,
            })
            .await;
            resolved_docs.insert(doc_key, loaded.clone());
            loaded
        };
        match doc_res {
            Err(code) => {
                results.push(json!({ "path": path, "error": code }));
            }
            Ok((doc, cached, unchanged_no_body)) => {
                let mut item = Map::new();
                item.insert("path".into(), Value::String(path));
                item.insert("encoding".into(), Value::String(encoding));
                item.insert("sha256".into(), Value::String(doc.sha256.clone()));
                if !unchanged_no_body {
                    item.insert("bytes".into(), json!(doc.size_bytes));
                }
                if cached {
                    item.insert("cached".into(), Value::Bool(true));
                }
                if known == Some(doc.sha256.as_str()) {
                    item.insert("unchanged".into(), Value::Bool(true));
                } else {
                    match doc.page(range, budget) {
                        Ok(page) => {
                            for (k, v) in page {
                                item.insert(k, v);
                            }
                        }
                        Err(code) => {
                            item.insert("error".into(), Value::String(code.to_owned()));
                        }
                    }
                }
                results.push(Value::Object(item));
            }
        }
    }

    if batch.is_none() {
        Ok(results.into_iter().next().unwrap_or(Value::Null))
    } else {
        let has_err = results.iter().any(|r| r.get("error").is_some());
        let mut out = Map::new();
        out.insert("files".into(), Value::Array(results));
        if has_err {
            out.insert(
                "error".into(),
                Value::String("some_files_unavailable".into()),
            );
        }
        Ok(Value::Object(out))
    }
}

async fn exec_query(
    tool: &str,
    args: &Map<String, Value>,
    session_id: &str,
    ssh_session_id: u32,
    cache: &Arc<RemoteCodeCache>,
    cancel: &CancellationToken,
) -> Result<Value, String> {
    let root = validate_path_arg(args.get("root"), true)?;
    let is_search = tool == "search_remote_code";
    let offset = args.get("offset").and_then(Value::as_u64).unwrap_or(0) as usize;
    let limit = args
        .get("limit")
        .and_then(Value::as_u64)
        .map_or(if is_search { 40 } else { 100 }, |v| v as usize);
    let pattern = args.get("pattern").and_then(Value::as_str);
    let globs: Vec<String> = args
        .get("globs")
        .and_then(Value::as_array)
        .map(|arr| {
            arr.iter()
                .filter_map(|v| v.as_str().map(ToOwned::to_owned))
                .collect()
        })
        .unwrap_or_default();

    if let Some(pat) = pattern {
        if contains_sensitive_output(pat) || pat.contains('\0') || pat.contains('\n') {
            return Err("invalid_query".into());
        }
    }
    if globs
        .iter()
        .any(|g| g == "!" || has_ssh_control_characters(g) || contains_sensitive_output(g))
    {
        return Err("invalid_query".into());
    }

    let mut query = Map::new();
    query.insert(
        "op".into(),
        Value::String(if is_search { "search" } else { "find" }.into()),
    );
    query.insert("root".into(), Value::String(root.clone()));
    query.insert("globs".into(), json!(globs));
    query.insert(
        "include_generated".into(),
        json!(args.get("include_generated") == Some(&Value::Bool(true))),
    );
    if is_search {
        query.insert(
            "pattern".into(),
            Value::String(pattern.unwrap_or("").to_owned()),
        );
        query.insert(
            "mode".into(),
            Value::String(
                args.get("mode")
                    .and_then(Value::as_str)
                    .unwrap_or("content")
                    .to_owned(),
            ),
        );
        query.insert(
            "encoding".into(),
            Value::String(
                args.get("encoding")
                    .and_then(Value::as_str)
                    .unwrap_or("utf-8")
                    .to_owned(),
            ),
        );
        query.insert(
            "context".into(),
            json!(args.get("context").and_then(Value::as_u64).unwrap_or(0)),
        );
        query.insert(
            "regex".into(),
            json!(args.get("regex") == Some(&Value::Bool(true))),
        );
        query.insert(
            "ignore_case".into(),
            json!(args.get("ignore_case") == Some(&Value::Bool(true))),
        );
    }

    let key = format!(
        "{:x}",
        Sha256::digest(
            serde_json::to_string(&Value::Object(query.clone()))
                .unwrap()
                .as_bytes()
        )
    );
    let version = cache.revision().await;
    if args.get("refresh") != Some(&Value::Bool(true)) {
        if let Some((CachePayload::Query(prev), at)) = cache.lookup(session_id, &key).await {
            if at.elapsed() < FRESH_QUERY_INTERVAL && prev.covers(offset) {
                return Ok(prev.page(&root, offset, limit, true));
            }
        }
    }
    cache.remove(session_id, &key).await;

    query.insert("offset".into(), json!(offset));
    let encoded = serde_json::to_string(&Value::Object(query)).map_err(|_| "invalid_query")?;
    if encoded.len() > 32_768 {
        return Err("query_too_large".into());
    }
    check_cancelled(cancel)?;
    let out = run_code_query_capture(ssh_session_id, encoded, cancel).await;
    check_cancelled(cancel)?;

    if out.timed_out {
        return Err("query_timeout".into());
    }
    if out.cancelled {
        return Err("cancelled".into());
    }
    if out.exit_code == Some(127) {
        return Err("remote_python3_required".into());
    }
    if out.exit_code != Some(0) {
        return Err("remote_query_failed".into());
    }
    if out.truncated {
        return Err("query_output_too_large".into());
    }
    let payload: Map<String, Value> =
        serde_json::from_str(&out.stdout).map_err(|_| "remote_query_failed".to_owned())?;
    if let Some(err) = payload.get("error").and_then(Value::as_str) {
        return Err(match err {
            "invalid_regex"
            | "invalid_or_protected_root"
            | "directory_unavailable"
            | "query_timeout"
            | "invalid_encoding" => err.to_owned(),
            _ => "remote_query_failed".into(),
        });
    }
    let raw_rows = payload
        .get("rows")
        .and_then(Value::as_array)
        .ok_or_else(|| "invalid_response".to_owned())?;
    let more = payload.get("more") == Some(&Value::Bool(true));
    if raw_rows.len() > 1000 || (raw_rows.is_empty() && more) {
        return Err("invalid_response".into());
    }

    let mut rows = Vec::with_capacity(raw_rows.len());
    for raw in raw_rows {
        let obj = raw
            .as_object()
            .ok_or_else(|| "invalid_response".to_owned())?;
        let relative = obj
            .get("path")
            .and_then(Value::as_str)
            .ok_or_else(|| "invalid_response".to_owned())?;
        let joined = if root == "/" {
            format!("/{relative}")
        } else {
            format!("{root}/{relative}")
        };
        validate_path_arg(Some(&Value::String(joined)), false)?;
        let mut row_map = Map::new();
        row_map.insert("path".into(), Value::String(relative.to_owned()));
        for field in ["size", "line", "column", "lines"] {
            if let Some(v) = obj.get(field).filter(|v| v.as_i64().is_some()) {
                row_map.insert(field.into(), v.clone());
            }
        }
        if let Some(text) = obj.get("text").and_then(Value::as_str) {
            let cleaned = clean_ssh_output_text(text);
            row_map.insert(
                "text".into(),
                Value::String(prefix_safe_utf16(&cleaned, 1200).to_owned()),
            );
        }
        if obj.get("clipped") == Some(&Value::Bool(true)) {
            row_map.insert("clipped".into(), Value::Bool(true));
        }
        if let Some(ctx) = obj.get("context").and_then(Value::as_array) {
            let mut pairs = Vec::new();
            for pair in ctx.iter().take(10) {
                if let Some(arr) = pair.as_array() {
                    if arr.len() == 2 {
                        if let (Some(n), Some(v)) = (arr[0].as_i64(), arr[1].as_str()) {
                            let cleaned = clean_ssh_output_text(v);
                            pairs.push(json!([n, prefix_safe_utf16(&cleaned, 480)]));
                        }
                    }
                }
            }
            row_map.insert("context".into(), Value::Array(pairs));
        }
        let val = Value::Object(row_map);
        if serde_json::to_string(&val).map_or(0, |s| s.len()) > 14000 {
            return Err("invalid_response".into());
        }
        rows.push(val);
    }

    let window = QueryWindow {
        start: offset,
        skipped: payload.get("skipped").and_then(Value::as_u64).unwrap_or(0),
        incomplete: payload.get("incomplete").is_some_and(|v| !v.is_null()),
        more,
        rows,
    };
    let cost = out.stdout.len() * 3 + window.rows.len() * 512;
    let page = window.page(&root, offset, limit, false);
    cache
        .store(session_id, &key, CachePayload::Query(window), cost, version)
        .await;
    Ok(page)
}

struct PreparedCodeChange {
    path: String,
    encoding: String,
    original_text: Option<String>,
    original_sha256: Option<String>,
    content: String,
    parents: bool,
    replacements: usize,
    changed: bool,
    diff: String,
    added: usize,
    removed: usize,
}

async fn exec_replace(
    args: &Map<String, Value>,
    ssh_session_id: u32,
    cache: &Arc<RemoteCodeCache>,
    cancel: &CancellationToken,
) -> Result<Value, String> {
    let dry_run = args.get("dry_run") != Some(&Value::Bool(false));
    let items = args
        .get("files")
        .and_then(Value::as_array)
        .ok_or_else(|| "invalid_arguments".to_owned())?;
    let mut seen_paths = HashSet::new();
    let mut paths_wire = 0usize;
    for item in items {
        let obj = item.as_object().ok_or_else(|| "invalid_edit".to_owned())?;
        let path = validate_path_arg(obj.get("path"), false)?;
        if !seen_paths.insert(path.clone()) {
            return Err("duplicate_path".into());
        }
        paths_wire += serde_json::to_string(&path).map_or(path.len(), |s| s.len());
    }
    if paths_wire > 3600 {
        return Err("split_long_paths".into());
    }

    let mut changes = Vec::with_capacity(items.len());
    let mut total_chars = 0usize;
    for item in items {
        check_cancelled(cancel)?;
        let item_obj = item.as_object().ok_or_else(|| "invalid_edit".to_owned())?;
        let raw_path = item_obj.get("path").and_then(Value::as_str).unwrap_or("");
        let change = match prepare_code_change(args, item_obj, ssh_session_id, cancel).await {
            Ok(c) => c,
            Err(code) => {
                return Ok(json!({
                    "error": code,
                    "path": raw_path,
                    "applied": 0,
                }));
            }
        };
        if change.changed {
            if let Err(err) =
                ssh_validate_remote_text(change.content.clone(), change.encoding.clone())
            {
                return Ok(json!({
                    "error": map_file_ops_err(&err),
                    "path": change.path,
                    "applied": 0,
                }));
            }
        }
        total_chars +=
            utf16_len(&change.content) + change.original_text.as_deref().map_or(0, utf16_len);
        if total_chars > 4 * MAX_FILE_BYTES {
            return Ok(json!({
                "error": "split_large_batch",
                "path": change.path,
                "applied": 0,
            }));
        }
        changes.push(change);
    }

    let mut results = Vec::with_capacity(changes.len());
    let mut applied = 0usize;
    let item_count = items.len().max(1);
    for change in changes {
        let mut summary = Map::new();
        summary.insert("path".into(), Value::String(change.path.clone()));
        summary.insert("changed".into(), json!(change.changed));
        summary.insert(
            "original_sha256".into(),
            change
                .original_sha256
                .as_ref()
                .map_or(Value::Null, |s| Value::String(s.clone())),
        );
        summary.insert("replacements".into(), json!(change.replacements));
        summary.insert("added".into(), json!(change.added));
        summary.insert("removed".into(), json!(change.removed));

        if !change.changed || dry_run {
            if dry_run && change.changed {
                let cap = 7000 / item_count;
                summary.insert(
                    "diff".into(),
                    Value::String(prefix_safe_utf16(&change.diff, cap).to_owned()),
                );
            }
            results.push(Value::Object(summary));
            continue;
        }

        if check_cancelled(cancel).is_err() {
            return Ok(json!({
                "error": "disabled_or_disconnected",
                "failed_path": change.path,
                "applied": applied,
                "files": results,
            }));
        }

        cache.invalidate().await;
        let write_fut = ssh_write_remote_text(
            ssh_session_id,
            RemoteWriteRequest {
                path: change.path.clone(),
                content: change.content,
                expected_sha256: change.original_sha256,
                create_if_missing: change.original_text.is_none(),
                create_parent_dirs: change.parents,
                backup_suffix: generate_remote_backup_suffix(),
                use_sudo: false,
                encoding: Some(change.encoding),
            },
        );
        let written = tokio::select! {
            biased;
            _ = cancel.cancelled() => {
                cache.invalidate().await;
                return Ok(json!({
                    "error": "disabled_or_disconnected",
                    "failed_path": change.path,
                    "applied": applied,
                    "files": results,
                }));
            }
            res = tokio::time::timeout(Duration::from_secs(32), write_fut) => res,
        };
        cache.invalidate().await;
        match written {
            Ok(Ok(outcome)) => {
                summary.insert("sha256".into(), Value::String(outcome.new_sha256));
                summary.insert(
                    "backup_path".into(),
                    outcome.backup_path.map_or(Value::Null, Value::String),
                );
                summary.insert("created".into(), json!(outcome.created_new));
                results.push(Value::Object(summary));
                applied += 1;
            }
            Ok(Err(err)) => {
                return Ok(json!({
                    "error": map_file_ops_err(&err),
                    "failed_path": change.path,
                    "applied": applied,
                    "files": results,
                }));
            }
            Err(_) => {
                return Ok(json!({
                    "error": "outcome_unknown",
                    "failed_path": change.path,
                    "applied": applied,
                    "files": results,
                }));
            }
        }
    }

    Ok(json!({
        "dry_run": dry_run,
        "applied": applied,
        "files": results,
    }))
}

fn apply_remote_code_edits(
    before: &str,
    content: Option<&str>,
    edits: Option<&[Value]>,
) -> Result<(String, usize), String> {
    let crlf = before.contains("\r\n") && !has_bare_lf(before);
    let eol = |v: &str| -> String {
        if crlf {
            v.replace("\r\n", "\n").replace('\n', "\r\n")
        } else {
            v.to_owned()
        }
    };
    let bom = before.starts_with('\u{feff}');
    let mut updated = match content {
        None => before.strip_prefix('\u{feff}').unwrap_or(before).to_owned(),
        Some(c) => eol(c),
    };
    let mut replacements = 0usize;
    if let Some(edits_arr) = edits {
        for edit in edits_arr {
            let e = edit.as_object().ok_or_else(|| "invalid_edit".to_owned())?;
            let from = eol(e
                .get("oldText")
                .and_then(Value::as_str)
                .ok_or_else(|| "invalid_edit".to_owned())?);
            if from.is_empty() {
                return Err("invalid_edit".into());
            }
            let to = eol(e
                .get("newText")
                .and_then(Value::as_str)
                .ok_or_else(|| "invalid_edit".to_owned())?);
            let all = e.get("replace_all") == Some(&Value::Bool(true));
            let Some(first) = updated.find(&from) else {
                return Err("no_match".into());
            };
            let next = updated[first..]
                .chars()
                .next()
                .map_or(updated.len(), |c| first + c.len_utf8());
            let count = if all {
                updated.matches(&from).take(10001).count()
            } else if updated[next..].contains(&from) {
                2
            } else {
                1
            };
            let expected_count = e
                .get("expected_count")
                .and_then(Value::as_u64)
                .map(|v| v as usize);
            if count > 10000 || (!all && count != 1) || expected_count.is_some_and(|ec| ec != count)
            {
                return Err("unexpected_match_count".into());
            }
            if updated.len() as isize + (count as isize) * (to.len() as isize - from.len() as isize)
                > MAX_FILE_BYTES as isize
            {
                return Err("tooLarge".into());
            }
            updated = if all {
                updated.replace(&from, &to)
            } else {
                let mut s = updated;
                s.replace_range(first..first + from.len(), &to);
                s
            };
            replacements += count;
        }
    }
    if bom && !updated.starts_with('\u{feff}') {
        updated.insert(0, '\u{feff}');
    }
    if updated.len() > MAX_FILE_BYTES {
        return Err("tooLarge".into());
    }
    Ok((updated, replacements))
}

async fn prepare_code_change(
    args: &Map<String, Value>,
    item: &Map<String, Value>,
    ssh_session_id: u32,
    cancel: &CancellationToken,
) -> Result<PreparedCodeChange, String> {
    let path = validate_path_arg(item.get("path"), false)?;
    let encoding = item
        .get("encoding")
        .and_then(Value::as_str)
        .unwrap_or("utf-8")
        .to_owned();
    let create = item.get("create_if_missing") == Some(&Value::Bool(true));
    let parents = item.get("create_parent_dirs") == Some(&Value::Bool(true));
    let expected = item.get("expected_sha256").and_then(Value::as_str);
    let content = item.get("content").and_then(Value::as_str);
    let edits = item
        .get("edits")
        .or_else(|| args.get("edits"))
        .and_then(Value::as_array);

    if is_protected_config(&path)
        || (content.is_none() == edits.is_none())
        || (item.contains_key("edits") && args.contains_key("edits"))
        || (parents && !create)
        || (create && content.is_none())
        || expected.is_some_and(|e| !is_sha256_hex(e))
    {
        return Err("invalid_edit".into());
    }

    let read_fut = ssh_read_remote_text(
        ssh_session_id,
        path.clone(),
        false,
        Some(encoding.clone()),
        None,
    );
    let original = tokio::select! {
        biased;
        _ = cancel.cancelled() => return Err("disabled_or_disconnected".into()),
        res = tokio::time::timeout(Duration::from_secs(32), read_fut) => match res {
            Ok(Ok(f)) => Some(f),
            Ok(Err(e)) => {
                let code = map_file_ops_err(&e);
                if create && code == "notFound" {
                    None
                } else {
                    return Err(code.to_owned());
                }
            }
            Err(_) => return Err("timeout".into()),
        }
    };
    check_cancelled(cancel)?;
    if let Some(orig) = &original {
        if orig.used_sudo || contains_sensitive_output(&orig.text) {
            return Err(if orig.used_sudo {
                "invalid_snapshot"
            } else {
                "sensitive"
            }
            .into());
        }
    }

    let orig_sha = original.as_ref().map(|f| f.sha256.clone());
    if let Some(exp) = expected {
        if orig_sha.as_deref() != Some(exp) {
            return Err("conflict".into());
        }
    }
    if content.is_some()
        && original.is_some()
        && expected.is_none()
        && args.get("dry_run") == Some(&Value::Bool(false))
    {
        return Err("expected_sha256_required_for_full_overwrite".into());
    }

    let before = original.as_ref().map(|f| f.text.as_str()).unwrap_or("");
    let (updated, replacements) =
        apply_remote_code_edits(before, content, edits.map(Vec::as_slice))?;
    if has_ssh_control_characters(&updated.replace("\r\n", "\n"))
        || contains_sensitive_output(&updated)
    {
        return Err("sensitive".into());
    }

    let changed = before != updated;
    let (diff, added, removed) = if changed {
        unified_diff_between(before, &updated, &path, 24000)
    } else {
        (String::new(), 0, 0)
    };

    Ok(PreparedCodeChange {
        path,
        encoding,
        original_text: original.map(|f| f.text),
        original_sha256: orig_sha,
        content: updated,
        parents,
        replacements,
        changed,
        diff,
        added,
        removed,
    })
}

fn has_bare_lf(s: &str) -> bool {
    let bytes = s.as_bytes();
    bytes
        .iter()
        .enumerate()
        .any(|(i, &b)| b == b'\n' && (i == 0 || bytes[i - 1] != b'\r'))
}

async fn exec_bash(
    args: &Map<String, Value>,
    session_id: &str,
    ssh_session_id: u32,
    cache: &Arc<RemoteCodeCache>,
    cancel: &CancellationToken,
) -> Result<Value, String> {
    let budget = args
        .get("max_output_chars")
        .and_then(Value::as_u64)
        .map_or(8000, |v| v as usize);
    if let Some(output_id) = args.get("output_id").and_then(Value::as_str) {
        let disallowed = args.keys().any(|k| {
            !matches!(
                k.as_str(),
                "session_id" | "output_id" | "offset" | "max_output_chars" | "purpose"
            )
        });
        if disallowed {
            return Err("separate_command_and_output".into());
        }
        let log_key = format!("log:true:{output_id}");
        let Some((CachePayload::Log(log), _)) = cache.lookup(session_id, &log_key).await else {
            return Err("output_expired".into());
        };
        let offset = args.get("offset").and_then(Value::as_u64).unwrap_or(0) as usize;
        return log
            .page(output_id, offset, budget, true)
            .map_err(str::to_owned);
    }

    let Some(script) = args.get("command").and_then(Value::as_str) else {
        return Err("supply_cwd_and_command_or_output_id".into());
    };
    if !args.contains_key("cwd") || args.contains_key("offset") {
        return Err("supply_cwd_and_command_or_output_id".into());
    }
    let cwd = validate_path_arg(args.get("cwd"), true)?;
    let argv: Vec<&str> = args
        .get("args")
        .and_then(Value::as_array)
        .map(|arr| arr.iter().filter_map(Value::as_str).collect())
        .unwrap_or_default();
    let timeout_secs = args
        .get("timeout_secs")
        .and_then(Value::as_u64)
        .map_or(120, |v| v as u32);
    if !is_valid_agent_command(script)
        || argv
            .iter()
            .any(|a| !a.trim().is_empty() && !is_valid_agent_command(a))
    {
        return Err("invalid_command_or_credentials".into());
    }
    let mut parts = vec![
        "cd".to_owned(),
        quote_posix_path(&cwd),
        "&& exec /bin/bash --noprofile --norc -c".to_owned(),
        quote_posix_path(script),
        "pagashell".to_owned(),
    ];
    for a in argv {
        parts.push(quote_posix_path(a));
    }
    let command = parts.join(" ");
    if !is_valid_agent_command(&command) || command.len() > 32000 {
        return Err("invalid_or_oversize_command".into());
    }

    check_cancelled(cancel)?;
    cache.invalidate().await;
    let started = Instant::now();
    let res = run_exec_capture(ssh_session_id, command, timeout_secs, cancel).await;
    let duration_ms = started.elapsed().as_millis() as u64;
    cache.invalidate().await;
    check_cancelled(cancel)?;

    let err_lower = res.stderr.to_ascii_lowercase();
    let needs_sudo = (res.exit_code == Some(77))
        || (res.exit_code.is_some_and(|c| c != 0)
            && err_lower.contains("sudo:")
            && (err_lower.contains("password is required")
                || err_lower.contains("a terminal is required")
                || err_lower.contains("需要密码")
                || err_lower.contains("需要终端")));
    let stdout = truncate_tool_output(&clean_ssh_output_text(&res.stdout), BUILD_LOG_LIMIT);
    let stderr = truncate_tool_output(&clean_ssh_output_text(&res.stderr), BUILD_LOG_LIMIT);
    let log = BuildLog {
        cwd,
        stdout,
        stderr,
        exit_code: res.exit_code,
        duration_ms,
        timed_out: res.timed_out,
        cancelled: res.cancelled,
        truncated_capture: res.truncated,
        sudo_password_required: needs_sudo,
    };
    let mut rnd = [0u8; 18];
    let _ = getrandom::fill(&mut rnd);
    let id = base64::engine::general_purpose::URL_SAFE.encode(rnd);
    let page = log.page(&id, 0, budget, false).map_err(str::to_owned)?;
    if page.get("next_offset").is_some() {
        let rev = cache.revision().await;
        let cost = log.total_len() * 2 + 1024;
        cache
            .store(
                session_id,
                &format!("log:true:{id}"),
                CachePayload::Log(log),
                cost,
                rev,
            )
            .await;
    }
    Ok(page)
}

fn validate_remote_code_arguments(tool: &str, args: &Map<String, Value>) -> bool {
    let check_str = |v: Option<&Value>, min: usize, max: usize, allowed: Option<&[&str]>| -> bool {
        let Some(s) = v.and_then(Value::as_str) else {
            return false;
        };
        let len = utf16_len(s);
        len >= min && len <= max && allowed.is_none_or(|list| list.contains(&s))
    };
    let check_int = |v: Option<&Value>, min: i64, max: i64| -> bool {
        v.and_then(Value::as_i64)
            .is_some_and(|n| n >= min && n <= max)
    };
    let check_bool = |v: Option<&Value>| -> bool { v.is_some_and(Value::is_boolean) };
    let encodings = &["utf-8", "gb18030", "big5", "windows-1252"];

    let check_edits = |v: Option<&Value>| -> bool {
        let Some(arr) = v.and_then(Value::as_array) else {
            return false;
        };
        if arr.is_empty() || arr.len() > 32 {
            return false;
        }
        arr.iter().all(|item| {
            let Some(obj) = item.as_object() else {
                return false;
            };
            obj.contains_key("oldText")
                && obj.contains_key("newText")
                && obj.iter().all(|(k, val)| match k.as_str() {
                    "oldText" => check_str(Some(val), 1, i32::MAX as usize, None),
                    "newText" => check_str(Some(val), 0, i32::MAX as usize, None),
                    "replace_all" => check_bool(Some(val)),
                    "expected_count" => check_int(Some(val), 1, 10000),
                    _ => false,
                })
        })
    };

    match tool {
        "read_remote_code" => {
            if !args.contains_key("path") && !args.contains_key("files") {
                return false;
            }
            if args.contains_key("path") && args.contains_key("files") {
                return false;
            }
            args.iter().all(|(k, v)| match k.as_str() {
                "session_id" => check_str(Some(v), 1, i32::MAX as usize, None),
                "path" => check_str(Some(v), 0, 1500, None),
                "encoding" => check_str(Some(v), 0, 64, Some(encodings)),
                "start_line" | "start_column" => check_int(Some(v), 1, i64::MAX),
                "max_lines" => check_int(Some(v), 1, 500),
                "if_sha256" => check_str(Some(v), 64, 64, None),
                "refresh" => check_bool(Some(v)),
                "files" => v.as_array().is_some_and(|arr| {
                    (1..=12).contains(&arr.len())
                        && arr.iter().all(|f| {
                            f.as_object().is_some_and(|fo| {
                                fo.contains_key("path")
                                    && fo.iter().all(|(fk, fv)| match fk.as_str() {
                                        "path" => check_str(Some(fv), 0, 1500, None),
                                        "encoding" => check_str(Some(fv), 0, 64, Some(encodings)),
                                        "start_line" | "start_column" => {
                                            check_int(Some(fv), 1, i64::MAX)
                                        }
                                        "max_lines" => check_int(Some(fv), 1, 500),
                                        "if_sha256" => check_str(Some(fv), 64, 64, None),
                                        _ => false,
                                    })
                            })
                        })
                }),
                _ => false,
            })
        }
        "find_remote_files" => {
            args.contains_key("root")
                && args.iter().all(|(k, v)| match k.as_str() {
                    "session_id" => check_str(Some(v), 1, i32::MAX as usize, None),
                    "root" => check_str(Some(v), 0, 1500, None),
                    "globs" => v.as_array().is_some_and(|arr| {
                        arr.len() <= 32 && arr.iter().all(|g| check_str(Some(g), 1, 256, None))
                    }),
                    "include_generated" | "refresh" => check_bool(Some(v)),
                    "offset" => check_int(Some(v), 0, i64::MAX),
                    "limit" => check_int(Some(v), 1, 250),
                    _ => false,
                })
        }
        "search_remote_code" => {
            args.contains_key("root")
                && args.contains_key("pattern")
                && args.iter().all(|(k, v)| match k.as_str() {
                    "session_id" => check_str(Some(v), 1, i32::MAX as usize, None),
                    "root" => check_str(Some(v), 0, 1500, None),
                    "pattern" => check_str(Some(v), 1, 1024, None),
                    "globs" => v.as_array().is_some_and(|arr| {
                        arr.len() <= 32 && arr.iter().all(|g| check_str(Some(g), 1, 256, None))
                    }),
                    "include_generated" | "refresh" | "regex" | "ignore_case" => {
                        check_bool(Some(v))
                    }
                    "offset" => check_int(Some(v), 0, i64::MAX),
                    "limit" => check_int(Some(v), 1, 250),
                    "context" => check_int(Some(v), 0, 5),
                    "mode" => check_str(Some(v), 0, 32, Some(&["content", "files", "count"])),
                    "encoding" => check_str(Some(v), 0, 64, Some(encodings)),
                    _ => false,
                })
        }
        "replace_remote_code" => {
            args.contains_key("files")
                && args.iter().all(|(k, v)| match k.as_str() {
                    "session_id" => check_str(Some(v), 1, i32::MAX as usize, None),
                    "dry_run" => check_bool(Some(v)),
                    "edits" => check_edits(Some(v)),
                    "purpose" => check_str(Some(v), 1, 2000, None),
                    "files" => v.as_array().is_some_and(|arr| {
                        (1..=12).contains(&arr.len())
                            && arr.iter().all(|f| {
                                f.as_object().is_some_and(|fo| {
                                    fo.contains_key("path")
                                        && fo.iter().all(|(fk, fv)| match fk.as_str() {
                                            "path" => check_str(Some(fv), 0, 1500, None),
                                            "expected_sha256" => check_str(Some(fv), 64, 64, None),
                                            "encoding" => {
                                                check_str(Some(fv), 0, 64, Some(encodings))
                                            }
                                            "edits" => check_edits(Some(fv)),
                                            "content" => {
                                                check_str(Some(fv), 0, i32::MAX as usize, None)
                                            }
                                            "create_if_missing" | "create_parent_dirs" => {
                                                check_bool(Some(fv))
                                            }
                                            _ => false,
                                        })
                                })
                            })
                    }),
                    _ => false,
                })
        }
        "run_remote_bash" => {
            let cmd_mode = args.contains_key("cwd")
                && args.contains_key("command")
                && !args.contains_key("output_id")
                && !args.contains_key("offset");
            let page_mode = args.contains_key("output_id")
                && !args.contains_key("cwd")
                && !args.contains_key("command")
                && !args.contains_key("args")
                && !args.contains_key("timeout_secs");
            (cmd_mode ^ page_mode)
                && args.iter().all(|(k, v)| match k.as_str() {
                    "session_id" => check_str(Some(v), 1, i32::MAX as usize, None),
                    "output_id" => check_str(Some(v), 1, 64, None),
                    "offset" => check_int(Some(v), 0, i64::MAX),
                    "cwd" => check_str(Some(v), 0, 1500, None),
                    "command" => check_str(Some(v), 1, 8000, None),
                    "args" => v.as_array().is_some_and(|arr| {
                        arr.len() <= 64 && arr.iter().all(|a| check_str(Some(a), 0, 2000, None))
                    }),
                    "timeout_secs" => check_int(Some(v), 1, 600),
                    "max_output_chars" => check_int(Some(v), 256, 16000),
                    "purpose" => check_str(Some(v), 1, 2000, None),
                    _ => false,
                })
        }
        _ => false,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn apply_remote_code_edits_handles_multibyte_utf8_boundaries() {
        let before = "标题：旧内容\n结尾\n";
        let edits = vec![json!({
            "oldText": "旧内容",
            "newText": "新内容",
        })];
        let (updated, count) = apply_remote_code_edits(before, None, Some(&edits)).unwrap();
        assert_eq!(count, 1);
        assert_eq!(updated, "标题：新内容\n结尾\n");

        let dup_edits = vec![json!({
            "oldText": "中中",
            "newText": "甲",
        })];
        assert_eq!(
            apply_remote_code_edits("中中中", None, Some(&dup_edits)).unwrap_err(),
            "unexpected_match_count"
        );
    }
}
