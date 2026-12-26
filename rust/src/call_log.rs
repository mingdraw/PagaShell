//! One atomic JSON file per completed call. Only the first line is needed
//! when rebuilding the workbench, regardless of the size of the transcript.
use std::{
    borrow::Cow,
    fs::{self, File},
    io::{self, BufRead, BufReader, Read, Write},
    path::{Path, PathBuf},
    sync::{
        atomic::{AtomicBool, Ordering},
        mpsc, LazyLock, Mutex,
    },
    time::{SystemTime, UNIX_EPOCH},
};

use regex::Regex;
use serde::de::DeserializeOwned;
use serde_json::Value;

use crate::daemon::ops_parsers::scrub_agent_output_cow;

pub(crate) const LIMIT: usize = 50;
const PREFIX: &str = "{\"audit\":";
const MAX_HEADER: u64 = 32 * 1024;
static WRITER: Mutex<()> = Mutex::new(());

enum McpLogCmd {
    Append { audit: Value, details: Value },
    Flush(mpsc::SyncSender<()>),
    Clear(mpsc::SyncSender<io::Result<()>>),
}

static MCP_LOG_DIRTY: AtomicBool = AtomicBool::new(false);

static MCP_LOG_TX: LazyLock<mpsc::Sender<McpLogCmd>> = LazyLock::new(|| {
    let (tx, rx) = mpsc::channel::<McpLogCmd>();
    let _ = std::thread::Builder::new()
        .name("pagashell-call-log".into())
        .spawn(move || {
            while let Ok(cmd) = rx.recv() {
                match cmd {
                    McpLogCmd::Append { audit, details } => {
                        let _ = CallLog::Mcp.append(audit, details);
                    }
                    McpLogCmd::Flush(ack) => {
                        let _ = ack.send(());
                    }
                    McpLogCmd::Clear(ack) => {
                        let _ = ack.send(CallLog::Mcp.clear());
                    }
                }
            }
        });
    tx
});

#[derive(Clone, Copy)]
pub(crate) enum CallLog {
    Agent,
    Mcp,
}

impl CallLog {
    fn prefix(self) -> &'static str {
        match self {
            Self::Agent => "agent-",
            Self::Mcp => "mcp-",
        }
    }

    fn directory() -> Option<PathBuf> {
        // Native unit tests never touch real application data. Isolated stdio
        // runners and the UI library use the same explicit test directory.
        if cfg!(test) {
            return None;
        }
        let base = match std::env::var_os("PAGASHELL_DAEMON_DIR") {
            Some(dir) if !dir.is_empty() => PathBuf::from(dir),
            _ => std::env::home_dir()?.join("PagaShell"),
        };
        base.is_absolute().then(|| base.join("logs"))
    }

    fn files(self, dir: &Path) -> io::Result<Vec<(u64, PathBuf)>> {
        if !fs::symlink_metadata(dir)?.is_dir() {
            return Err(io::ErrorKind::InvalidInput.into());
        }
        let mut files = Vec::new();
        for item in fs::read_dir(dir)? {
            let item = item?;
            let name = item.file_name();
            let Some(id) = name
                .to_str()
                .and_then(|s| s.strip_prefix(self.prefix()))
                .and_then(|s| s.strip_suffix(".json"))
                .filter(|s| s.len() == 20 && s.bytes().all(|b| b.is_ascii_digit()))
                .and_then(|s| s.parse::<u64>().ok())
            else {
                continue;
            };
            if item.file_type()?.is_file() {
                files.push((id, item.path()));
            }
        }
        files.sort_unstable_by_key(|(id, _)| std::cmp::Reverse(*id));
        Ok(files)
    }

    pub(crate) fn recent<T: DeserializeOwned>(self) -> Vec<T> {
        Self::directory()
            .map(|dir| self.recent_in(&dir))
            .unwrap_or_default()
    }

    fn recent_in<T: DeserializeOwned>(self, dir: &Path) -> Vec<T> {
        let Ok(files) = self.files(dir) else {
            return Vec::new();
        };
        files
            .iter()
            .take(LIMIT)
            .filter_map(|(_, path)| {
                let mut line = String::new();
                BufReader::new(File::open(path).ok()?)
                    .take(MAX_HEADER)
                    .read_line(&mut line)
                    .ok()?;
                let header = line.strip_prefix(PREFIX)?.strip_suffix(",\n")?;
                serde_json::from_str(header).ok()
            })
            .collect()
    }

    pub(crate) fn append(self, audit: Value, details: Value) -> io::Result<()> {
        if let Some(dir) = Self::directory() {
            self.append_in(&dir, audit, details)?;
        }
        Ok(())
    }

    pub(crate) fn enqueue_append(self, audit: Value, details: Value) {
        if Self::directory().is_none() {
            return;
        }
        match self {
            Self::Mcp => {
                MCP_LOG_DIRTY.store(true, Ordering::Release);
                let _ = MCP_LOG_TX.send(McpLogCmd::Append { audit, details });
            }
            Self::Agent => {
                let _ = self.append(audit, details);
            }
        }
    }

    pub(crate) fn flush(self) {
        if Self::directory().is_none() {
            return;
        }
        if matches!(self, Self::Mcp) {
            if !MCP_LOG_DIRTY.swap(false, Ordering::AcqRel) {
                return;
            }
            let (ack_tx, ack_rx) = mpsc::sync_channel(1);
            if MCP_LOG_TX.send(McpLogCmd::Flush(ack_tx)).is_ok() {
                let _ = ack_rx.recv();
            }
        }
    }

    pub(crate) fn clear_ordered(self) -> io::Result<()> {
        if Self::directory().is_none() {
            return Ok(());
        }
        match self {
            Self::Mcp => {
                MCP_LOG_DIRTY.store(false, Ordering::Release);
                let (ack_tx, ack_rx) = mpsc::sync_channel(1);
                MCP_LOG_TX
                    .send(McpLogCmd::Clear(ack_tx))
                    .map_err(|_| io::Error::new(io::ErrorKind::BrokenPipe, "log writer closed"))?;
                ack_rx
                    .recv()
                    .map_err(|_| io::Error::new(io::ErrorKind::BrokenPipe, "log writer closed"))?
            }
            Self::Agent => self.clear(),
        }
    }

    fn append_in(self, dir: &Path, mut audit: Value, mut details: Value) -> io::Result<()> {
        scrub(&mut audit, 0);
        scrub(&mut details, 0);
        let _lock = WRITER.lock().unwrap_or_else(|e| e.into_inner());
        let mut builder = fs::DirBuilder::new();
        builder.recursive(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::DirBuilderExt;
            builder.mode(0o700);
        }
        builder.create(dir)?;
        let files = self.files(dir)?;
        // Recover an interrupted rotation before adding another record. If
        // deletion is no longer permitted, do not let the directory grow.
        for (_, old) in files.iter().skip(LIMIT) {
            fs::remove_file(old)?;
        }
        let now = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap_or_default()
            .as_millis() as u64;
        let id = files
            .first()
            .map_or(now, |(last, _)| now.max(last.saturating_add(1)));
        let path = dir.join(format!("{}{:020}.json", self.prefix(), id));
        let mut tmp = tempfile::NamedTempFile::new_in(dir)?;
        {
            let mut out = io::BufWriter::new(tmp.as_file_mut());
            writeln!(out, "{PREFIX}{audit},")?;
            write!(out, "\"details\":")?;
            serde_json::to_writer_pretty(&mut out, &details)?;
            writeln!(out, "}}")?;
            out.flush()?;
        }
        tmp.as_file().sync_data()?;
        tmp.persist_noclobber(path).map_err(|e| e.error)?;
        if let Some((_, old)) = files.get(LIMIT - 1) {
            fs::remove_file(old)?;
        }
        Ok(())
    }

    pub(crate) fn clear(self) -> io::Result<()> {
        let Some(dir) = Self::directory() else {
            return Ok(());
        };
        self.clear_in(&dir)
    }

    fn clear_in(self, dir: &Path) -> io::Result<()> {
        let _lock = WRITER.lock().unwrap_or_else(|e| e.into_inner());
        if dir.exists() {
            for (_, path) in self.files(dir)? {
                fs::remove_file(path)?;
            }
        }
        Ok(())
    }
}

const REDACTED: &str = "[redacted]";

// The same policy covers both processes, including tool arguments embedded as
// JSON strings and credential-bearing data echoed by a provider or terminal.
fn scrub(value: &mut Value, depth: u8) -> bool {
    if depth > 64 {
        *value = Value::String(REDACTED.into());
        return true;
    }
    let mut changed = false;
    match value {
        Value::Object(map) => {
            for (key, field) in map {
                let normalized: String = key
                    .chars()
                    .filter(char::is_ascii_alphanumeric)
                    .map(|c| c.to_ascii_lowercase())
                    .collect();
                if [
                    "password",
                    "passwd",
                    "passphrase",
                    "apikey",
                    "token",
                    "authorization",
                    "secret",
                    "secretkey",
                    "privatekey",
                    "cookie",
                    "signature",
                    "encryptedcontent",
                    "inlinedata",
                    "binarydata",
                    "imagedata",
                ]
                .iter()
                .any(|suffix| normalized.ends_with(suffix))
                    || matches!(
                        normalized.as_str(),
                        "key" | "credentials" | "auth" | "pwd" | "requirepass" | "masterauth"
                    )
                    || matches!(key.as_str(), "密码" | "口令" | "私钥" | "密钥" | "令牌")
                {
                    *field = Value::String(REDACTED.into());
                    changed = true;
                } else {
                    changed |= scrub(field, depth + 1);
                }
            }
        }
        Value::Array(list) => {
            let mut secret_argument = false;
            for item in list {
                if secret_argument {
                    *item = Value::String(REDACTED.into());
                    changed = true;
                    secret_argument = false;
                    continue;
                }
                secret_argument = matches!(
                    item.as_str(),
                    Some(
                        "--password"
                            | "--passwd"
                            | "--passphrase"
                            | "--token"
                            | "--api-key"
                            | "--secret"
                            | "--auth"
                            | "--user"
                    )
                );
                changed |= scrub(item, depth + 1);
            }
        }
        Value::String(text) => {
            let trimmed = text.trim_start();
            if trimmed.starts_with(['{', '[']) {
                if let Ok(mut nested) = serde_json::from_str::<Value>(trimmed) {
                    // A tool can return a JSON file as text. Keep its exact
                    // whitespace and field order unless redaction is needed.
                    if !scrub(&mut nested, depth + 1) {
                        return false;
                    }
                    *text = nested.to_string();
                    return true;
                }
            }
            let clean = scrub_text_cow(text);
            if let Cow::Owned(clean) = clean {
                if clean != *text {
                    *text = clean;
                    changed = true;
                }
            }
        }
        _ => {}
    }
    changed
}

pub(crate) fn scrub_text_cow(text: &str) -> Cow<'_, str> {
    static PATTERN: LazyLock<Regex> = LazyLock::new(|| {
        Regex::new(
        r#"(?ix)
        \b(?:bearer|basic)\s+[a-z0-9_./+=~-]+
        | \b(?:sk-|gh[pousr]_|github_pat_|AKIA|AIza)[a-z0-9_-]{12,}
        | (?:passphrase|passwd|password|pwd|secret|token|api[-_]?key|private[-_]?key|cookie|authorization|密码|口令|密钥|令牌)\\?["']?\s*[:=：]\s*[^\r\n]+
        | (?:--(?:password|passwd|passphrase|token|api-key|secret|auth)\b|sshpass\b|redis-cli\b[^\r\n]*\s-a\b|(?:mysql|mariadb)\b[^\r\n]*\s-p|curl\b[^\r\n]*\s(?:-u|--user)\b)\s*[^\r\n]+
        | (?s:-----BEGIN\s+[\w\s-]*?PRIVATE\s+KEY(?:\s+BLOCK)?-----.*?(?:-----END\s+[\w\s-]*?PRIVATE\s+KEY(?:\s+BLOCK)?-----|\z))
        | data:[^\s,]*;base64,[a-z0-9+/=]+
        "#).expect("valid call log redaction pattern")
    });
    match scrub_agent_output_cow(text) {
        Cow::Borrowed(s) => PATTERN.replace_all(s, REDACTED),
        Cow::Owned(s) => match PATTERN.replace_all(&s, REDACTED) {
            Cow::Borrowed(_) => Cow::Owned(s),
            Cow::Owned(clean) => Cow::Owned(clean),
        },
    }
}

pub(crate) fn scrub_text(text: &str) -> String {
    scrub_text_cow(text).into_owned()
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    use tempfile::tempdir;

    #[test]
    fn rolls_each_source_independently_and_restores_newest_first() {
        let root = tempdir().unwrap();
        let dir = root.path().join("logs");
        for n in 0..LIMIT + 4 {
            for log in [CallLog::Agent, CallLog::Mcp] {
                log.append_in(
                    &dir,
                    json!({"n": n}),
                    json!({
                        "request": { "input": n },
                        "response": { "text": format!("reply {n}") },
                    }),
                )
                .unwrap();
            }
        }
        for log in [CallLog::Agent, CallLog::Mcp] {
            let files = log.files(&dir).unwrap();
            assert_eq!(files.len(), LIMIT);
            let rows = log.recent_in::<Value>(&dir);
            assert_eq!(rows.len(), LIMIT);
            for (index, (_, file)) in files.iter().enumerate() {
                let value: Value = serde_json::from_slice(&fs::read(file).unwrap()).unwrap();
                let n = LIMIT + 3 - index;
                assert_eq!(value["audit"], rows[index]);
                assert_eq!(value["audit"]["n"], n);
                assert_eq!(value["details"]["request"]["input"], n);
                assert_eq!(value["details"]["response"]["text"], format!("reply {n}"));
                #[cfg(unix)]
                {
                    use std::os::unix::fs::PermissionsExt;
                    assert_eq!(fs::metadata(file).unwrap().permissions().mode() & 0o077, 0);
                }
            }
        }
        fs::write(dir.join("mcp-not-a-record.json"), "keep").unwrap();
        CallLog::Mcp.clear_in(&dir).unwrap();
        assert!(CallLog::Mcp.files(&dir).unwrap().is_empty());
        assert_eq!(CallLog::Agent.files(&dir).unwrap().len(), LIMIT);
        assert!(dir.join("mcp-not-a-record.json").is_file());
    }

    #[test]
    fn preserves_original_non_sensitive_json_documents_and_redacts_each_sibling() {
        let document = "  {\r\n    \"z\": 42,\r\n    \"a\": \"你好\"\r\n  }\r\n";
        let mut data = json!({
            "content": document,
            "edits": ["{\"token\":\"first\"}", "{\"password\":\"second\"}"],
        });
        assert!(scrub(&mut data, 0));
        assert_eq!(data["content"], document);
        assert!(!data.to_string().contains("first"));
        assert!(!data.to_string().contains("second"));
    }

    #[test]
    fn retains_long_text_and_skips_bad_headers_and_non_log_files() {
        let root = tempdir().unwrap();
        let dir = root.path();
        let content = format!("{}\n最后一行", "data ".repeat(20000));
        let log = CallLog::Agent;
        log.append_in(dir, json!({"status":"failed"}), json!({"content":content}))
            .unwrap();
        let stored: Value =
            serde_json::from_slice(&fs::read(&log.files(dir).unwrap()[0].1).unwrap()).unwrap();
        assert_eq!(stored["details"]["content"], content);
        fs::write(dir.join("agent-00000000000000000001.json"), "broken").unwrap();
        fs::write(
            dir.join("agent-00000000000000000002.json"),
            "x".repeat(50000),
        )
        .unwrap();
        fs::write(dir.join("agent-00000000000000000003.json.tmp"), "partial").unwrap();
        assert_eq!(
            log.recent_in::<Value>(dir),
            vec![json!({"status":"failed"})]
        );
    }

    #[test]
    fn masks_structured_arguments_and_secrets_in_transcripts_and_metadata() {
        let root = tempdir().unwrap();
        let dir = root.path();
        let log = CallLog::Mcp;
        let data = json!({
            "request": {
                "arguments": json!({"private_key":"hidden-one", "command":"echo hello"}).to_string(),
                "args": ["--token", "hidden-two"],
                "password": "hidden-three",
                "authToken":"hidden-four", "签名":{"密码":"hidden-five"},
                "thoughtSignature": "hidden-six", "api_key":"hidden-seven",
            },
            "response": [
                "from https://demo:hidden-eight@host/path",
                "Authorization: Bearer hidden-nine",
                "-----BEGIN OPENSSH PRIVATE KEY-----\nhidden-ten\n-----END OPENSSH PRIVATE KEY-----\nend",
                "redis-cli -a hidden-eleven status",
                "mysql -phidden-twelve", "curl -u user:hidden-thirteen https://host",
                "echo PGPASSWORD=hidden-fourteen", "token: hidden-fifteen",
                "sshpass -p hidden-sixteen ssh host",
                "data:text/plain;base64,YWJjZGVm", "ghp_abcdef1234567890",
            ],
        });
        log.append_in(dir, json!({"summary":"PASSWORD=hidden-summary"}), data)
            .unwrap();
        let text = fs::read_to_string(&log.files(dir).unwrap()[0].1).unwrap();
        assert!(!text.contains("hidden-"), "{text}");
        assert!(!text.contains("YWJjZGVm"));
        assert!(!text.contains("ghp_abcdef"));
        assert!(text.contains("echo hello"));
        assert!(text.contains(REDACTED));
    }

    #[cfg(unix)]
    #[test]
    fn refuses_to_write_through_a_symlinked_log_directory() {
        let root = tempdir().unwrap();
        let dir = root.path().join("logs");
        let target = tempdir().unwrap();
        std::os::unix::fs::symlink(target.path(), &dir).unwrap();
        assert!(CallLog::Agent
            .append_in(&dir, json!({}), json!({}))
            .is_err());
        assert!(fs::read_dir(target.path()).unwrap().next().is_none());
    }

    #[test]
    fn scrub_text_cow_borrows_clean_input_and_redacts_tokens() {
        let clean = "normal log line without secrets 12345";
        assert!(matches!(scrub_text_cow(clean), Cow::Borrowed(_)));

        let dirty = "Authorization: Bearer super_secret_token_999";
        let redacted = scrub_text_cow(dirty);
        assert!(matches!(redacted, Cow::Owned(_)));
        assert!(!redacted.contains("super_secret_token_999"));
        assert!(redacted.contains(REDACTED));
    }
}
