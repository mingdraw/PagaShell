//! Independent SSH channels for Agent operations on an authenticated session.
use std::collections::HashMap;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{LazyLock, Mutex};
use std::time::Duration;

use anyhow::{anyhow, bail, ensure, Context, Result};
use russh::{ChannelMsg, Sig};
use sha2::{Digest, Sha256};
use tokio::time::{timeout, timeout_at, Instant};
use tokio_util::sync::CancellationToken;

use super::ssh::{
    check_text_bytes, open_agent_channel, read_only_exec, server_status_command, ReadOnlyExecPolicy,
};
use crate::frb_generated::StreamSink;

const FILE_LIMIT: usize = 2 * 1024 * 1024;
const EXEC_LIMIT: usize = 2 * 1024 * 1024;
const EXEC_FLUSH_BYTES: usize = 16 * 1024;
const EXEC_FLUSH_INTERVAL: Duration = Duration::from_millis(32);
const CLEANUP_TIMEOUT: Duration = Duration::from_secs(1);
const PROFILE_POLICY: ReadOnlyExecPolicy = ReadOnlyExecPolicy {
    overall_timeout: Some(Duration::from_secs(8)),
    closed: "SSH 会话已关闭",
    timeout: "服务器基线采集超时",
    connection: "无法采集服务器基线",
    denied: "此连接不允许服务器基线采集",
    too_large: "服务器基线输出过大",
    incomplete: "服务器基线采集未完成",
};

pub struct SshExecEvent {
    /// started, stdout, stderr, exit
    pub kind: String,
    pub data: String,
    pub exit_code: Option<i32>,
    pub timed_out: bool,
    pub cancelled: bool,
    pub truncated: bool,
}

impl SshExecEvent {
    fn new(kind: &str, data: String) -> Self {
        Self {
            kind: kind.into(),
            data,
            exit_code: None,
            timed_out: false,
            cancelled: false,
            truncated: false,
        }
    }
}

static NEXT_DAEMON_EXEC: AtomicU64 = AtomicU64::new(1);

#[derive(Clone, Copy, PartialEq, Eq, Hash)]
enum OperationId {
    Exec(u32),
    DaemonExec(u64),
    File(u64),
}

static ACTIVE_OPERATIONS: LazyLock<Mutex<HashMap<OperationId, (u32, CancellationToken)>>> =
    LazyLock::new(Mutex::default);
static NEXT_FILE_OP: AtomicU64 = AtomicU64::new(1);

struct ExecRegistration(OperationId);

impl ExecRegistration {
    fn register(session_id: u32, exec_id: u32) -> Result<(Self, CancellationToken)> {
        Self::register_operation(session_id, OperationId::Exec(exec_id))
    }

    fn register_operation(session_id: u32, id: OperationId) -> Result<(Self, CancellationToken)> {
        Self::register_operation_with_token(session_id, id, CancellationToken::new())
    }

    fn register_operation_with_token(
        session_id: u32,
        id: OperationId,
        cancellation: CancellationToken,
    ) -> Result<(Self, CancellationToken)> {
        let mut active = ACTIVE_OPERATIONS.lock().unwrap_or_else(|e| e.into_inner());
        ensure!(active.len() < 32, "SSH 后台命令过多");
        ensure!(!active.contains_key(&id), "SSH 后台任务编号重复");
        active.insert(id, (session_id, cancellation.clone()));
        Ok((Self(id), cancellation))
    }
}

impl Drop for ExecRegistration {
    fn drop(&mut self) {
        ACTIVE_OPERATIONS
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .remove(&self.0);
    }
}

pub(super) fn close_session(session_id: u32) {
    for (owner, cancellation) in ACTIVE_OPERATIONS
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .values()
    {
        if *owner == session_id {
            cancellation.cancel();
        }
    }
}

pub async fn ssh_exec_cancel(session_id: u32, exec_id: u32) {
    if let Some((owner, cancellation)) = ACTIVE_OPERATIONS
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .get(&OperationId::Exec(exec_id))
    {
        if *owner == session_id {
            cancellation.cancel();
        }
    }
}

// Keep at most three incomplete UTF-8 bytes between SSH packets. Discard an
// incomplete character when the byte limit cuts the stream in the middle of it.
struct Utf8Chunks(Vec<u8>);

impl Utf8Chunks {
    fn push_into(&mut self, bytes: &[u8], out: &mut String) {
        if bytes.is_empty() {
            return;
        }
        // Fast path: no buffered tail and packet is valid UTF-8 (zero extra copy).
        if self.0.is_empty() {
            if let Ok(valid) = std::str::from_utf8(bytes) {
                out.push_str(valid);
                return;
            }
        }
        self.0.extend_from_slice(bytes);
        let mut consumed = 0;
        while consumed < self.0.len() {
            match std::str::from_utf8(&self.0[consumed..]) {
                Ok(valid) => {
                    out.push_str(valid);
                    consumed = self.0.len();
                }
                Err(error) => {
                    let end = consumed + error.valid_up_to();
                    out.push_str(std::str::from_utf8(&self.0[consumed..end]).unwrap_or_default());
                    consumed = end;
                    if let Some(length) = error.error_len() {
                        out.push('\u{fffd}');
                        consumed += length;
                    } else {
                        break;
                    }
                }
            }
        }
        self.0.drain(..consumed);
    }
}

struct ExecBatcher<'a> {
    sink: &'a (dyn Fn(SshExecEvent) -> bool + Sync),
    decoders: [Utf8Chunks; 2],
    pending_stderr: Option<bool>,
    pending: String,
    remaining: usize,
    truncated: bool,
    last_flush: Instant,
}

impl<'a> ExecBatcher<'a> {
    fn new(sink: &'a (dyn Fn(SshExecEvent) -> bool + Sync)) -> Self {
        Self {
            sink,
            decoders: [Utf8Chunks(Vec::new()), Utf8Chunks(Vec::new())],
            pending_stderr: None,
            pending: String::new(),
            remaining: EXEC_LIMIT,
            truncated: false,
            last_flush: Instant::now(),
        }
    }

    fn has_pending(&self) -> bool {
        !self.pending.is_empty()
    }

    fn next_flush_at(&self) -> Instant {
        self.last_flush + EXEC_FLUSH_INTERVAL
    }

    fn flush(&mut self) -> bool {
        let Some(stderr) = self.pending_stderr.take() else {
            return true;
        };
        if self.pending.is_empty() {
            return true;
        }
        let data = std::mem::take(&mut self.pending);
        self.last_flush = Instant::now();
        (self.sink)(SshExecEvent::new(
            if stderr { "stderr" } else { "stdout" },
            data,
        ))
    }

    fn push(&mut self, stderr: bool, data: &[u8]) -> bool {
        if self.remaining == 0 {
            self.truncated |= !data.is_empty();
            return true;
        }
        let take = data.len().min(self.remaining);
        self.remaining -= take;
        self.truncated |= take < data.len();
        if take == 0 {
            return true;
        }
        if self.pending_stderr.is_some_and(|current| current != stderr) && !self.flush() {
            return false;
        }
        if self.pending_stderr.is_none() {
            self.pending_stderr = Some(stderr);
            self.last_flush = Instant::now();
        }
        self.decoders[usize::from(stderr)].push_into(&data[..take], &mut self.pending);
        if self.pending.len() >= EXEC_FLUSH_BYTES
            || self.last_flush.elapsed() >= EXEC_FLUSH_INTERVAL
        {
            return self.flush();
        }
        true
    }

    fn finish(&mut self) {
        let _ = self.flush();
        if !self.truncated {
            for (decoder, kind) in self.decoders.iter().zip(["stdout", "stderr"]) {
                if !decoder.0.is_empty() {
                    (self.sink)(SshExecEvent::new(
                        kind,
                        String::from_utf8_lossy(&decoder.0).into(),
                    ));
                }
            }
        }
    }
}

enum ChannelExit {
    Status(u32),
    Timeout,
    Cancelled,
    Error(anyhow::Error),
}

enum ChannelOutput<'a, 'sink> {
    Capture(&'a mut (dyn FnMut(bool, &[u8]) -> bool + Send)),
    Stream(&'a mut ExecBatcher<'sink>),
}

async fn run_channel(
    session_id: u32,
    command: String,
    input: &[u8],
    time_limit: Duration,
    cancellation: &CancellationToken,
    mut output: ChannelOutput<'_, '_>,
) -> ChannelExit {
    let deadline = Instant::now() + time_limit;
    let opened = tokio::select! {
        biased;
        _ = cancellation.cancelled() => return ChannelExit::Cancelled,
        result = timeout_at(deadline, open_agent_channel(session_id)) => result,
    };
    let mut channel = match opened {
        Ok(Ok(channel)) => channel,
        Ok(Err(error)) => return ChannelExit::Error(error),
        Err(_) => return ChannelExit::Timeout,
    };
    let result = tokio::select! {
        biased;
        _ = cancellation.cancelled() => ChannelExit::Cancelled,
        result = timeout_at(deadline, async {
            channel.exec(true, command).await?;
            // Fixed file scripts consume stdin before emitting any file data.
            // EOF is required even for commands with no input.
            if !input.is_empty() {
                channel.data(input).await?;
            }
            channel.eof().await?;
            let mut status = None;
            loop {
                let message = match &mut output {
                    ChannelOutput::Stream(batcher) if batcher.has_pending() => tokio::select! {
                        biased;
                        message = channel.wait() => message,
                        _ = tokio::time::sleep_until(batcher.next_flush_at()) => {
                            if !batcher.flush() {
                                return Ok(ChannelExit::Cancelled);
                            }
                            continue;
                        }
                    },
                    _ => channel.wait().await,
                };
                let (stderr, data) = match message {
                    Some(ChannelMsg::Data { data }) => (false, data),
                    Some(ChannelMsg::ExtendedData { data, ext: 1 }) => (true, data),
                    Some(ChannelMsg::ExitStatus { exit_status }) => {
                        status = Some(exit_status);
                        continue;
                    }
                    Some(ChannelMsg::Failure) => bail!("远端拒绝后台执行"),
                    Some(ChannelMsg::ExitSignal { .. }) => bail!("远端进程被信号终止"),
                    Some(ChannelMsg::Close) | None => break,
                    _ => continue,
                };
                let keep_reading = match &mut output {
                    ChannelOutput::Capture(on_data) => on_data(stderr, &data),
                    ChannelOutput::Stream(batcher) => batcher.push(stderr, &data),
                };
                if !keep_reading {
                    return Ok(ChannelExit::Cancelled);
                }
            }
            Ok(ChannelExit::Status(status.ok_or_else(|| anyhow!("SSH 后台命令未返回退出码"))?))
        }) => match result {
            Ok(Ok(exit)) => exit,
            Ok(Err(error)) => ChannelExit::Error(error),
            Err(_) => ChannelExit::Timeout,
        },
    };
    let _ = timeout(CLEANUP_TIMEOUT, async {
        if matches!(result, ChannelExit::Timeout | ChannelExit::Cancelled) {
            let _ = channel.signal(Sig::TERM).await;
        }
        channel.close().await
    })
    .await;
    result
}

/// Callers must bind the command to a current session and obtain any required
/// approval before opening this user-authorized command channel.
pub async fn ssh_exec_stream(
    session_id: u32,
    exec_id: u32,
    command: String,
    timeout_secs: u32,
    sink: StreamSink<SshExecEvent>,
) {
    stream_operation(session_id, exec_id, command, &[], timeout_secs, sink).await
}

static CODE_QUERY_COMMAND: LazyLock<String> = LazyLock::new(|| {
    // A fixed, isolated interpreter never imports modules from the project.
    // Paths and search patterns travel as JSON on stdin, never as shell text.
    format!(
        "PATH=/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin; export PATH; exec python3 -I -B -S -X utf8 -c {}",
        shell_word(&include_str!("agent_code_query.py").replace("\r\n", "\n"))
    )
});

fn code_query_command() -> String {
    CODE_QUERY_COMMAND.clone()
}

pub async fn ssh_code_query_stream(
    session_id: u32,
    exec_id: u32,
    query: String,
    sink: StreamSink<SshExecEvent>,
) {
    if query.len() > 32_768 {
        let _ = sink.add(SshExecEvent::new("exit", "查询参数过长".into()));
        return;
    }
    stream_operation(
        session_id,
        exec_id,
        code_query_command(),
        query.as_bytes(),
        25,
        sink,
    )
    .await
}

async fn stream_operation(
    session_id: u32,
    exec_id: u32,
    command: String,
    input: &[u8],
    timeout_secs: u32,
    sink: StreamSink<SshExecEvent>,
) {
    let mut terminal = SshExecEvent::new("exit", String::new());
    if command.trim().is_empty()
        || command.len() > 32_000
        || command
            .chars()
            .any(|c| c.is_control() && !matches!(c, '\t' | '\r' | '\n'))
    {
        terminal.data = "SSH 后台命令无效".into();
        let _ = sink.add(terminal);
        return;
    }
    let (_registration, cancellation) = match ExecRegistration::register(session_id, exec_id) {
        Ok(pair) => pair,
        Err(error) => {
            terminal.data = error.to_string();
            let _ = sink.add(terminal);
            return;
        }
    };
    if sink
        .add(SshExecEvent::new("started", String::new()))
        .is_err()
    {
        return;
    }
    let emit = |event| sink.add(event).is_ok();
    let mut batcher = ExecBatcher::new(&emit);
    let result = run_channel(
        session_id,
        command,
        input,
        Duration::from_secs(timeout_secs.clamp(1, 600).into()),
        &cancellation,
        ChannelOutput::Stream(&mut batcher),
    )
    .await;
    batcher.finish();
    terminal.truncated = batcher.truncated;
    match result {
        ChannelExit::Status(code) => terminal.exit_code = i32::try_from(code).ok(),
        ChannelExit::Timeout => terminal.timed_out = true,
        ChannelExit::Cancelled => terminal.cancelled = true,
        ChannelExit::Error(_) => terminal.data = "SSH 后台命令未完成，请检查连接".into(),
    }
    let _ = sink.add(terminal);
}

#[flutter_rust_bridge::frb(ignore)]
#[derive(Debug, Clone)]
pub(crate) struct CapturedExecOutput {
    pub stdout: String,
    pub stderr: String,
    pub exit_code: Option<i32>,
    pub timed_out: bool,
    pub cancelled: bool,
    pub truncated: bool,
    pub error_message: Option<String>,
}

#[flutter_rust_bridge::frb(ignore)]
pub(crate) async fn run_exec_capture(
    session_id: u32,
    command: String,
    timeout_secs: u32,
    cancel: &CancellationToken,
) -> CapturedExecOutput {
    capture_operation(session_id, command, &[], timeout_secs, EXEC_LIMIT, cancel).await
}

#[flutter_rust_bridge::frb(ignore)]
pub(crate) async fn run_code_query_capture(
    session_id: u32,
    query: String,
    cancel: &CancellationToken,
) -> CapturedExecOutput {
    if query.len() > 32_768 {
        return CapturedExecOutput {
            stdout: String::new(),
            stderr: String::new(),
            exit_code: None,
            timed_out: false,
            cancelled: false,
            truncated: false,
            error_message: Some("查询参数过长".into()),
        };
    }
    capture_operation(
        session_id,
        code_query_command(),
        query.as_bytes(),
        25,
        320 * 1024,
        cancel,
    )
    .await
}

async fn capture_operation(
    session_id: u32,
    command: String,
    input: &[u8],
    timeout_secs: u32,
    max_bytes: usize,
    cancel: &CancellationToken,
) -> CapturedExecOutput {
    let mut out = CapturedExecOutput {
        stdout: String::new(),
        stderr: String::new(),
        exit_code: None,
        timed_out: false,
        cancelled: false,
        truncated: false,
        error_message: None,
    };
    if command.trim().is_empty()
        || command.len() > 32_000
        || command
            .chars()
            .any(|c| c.is_control() && !matches!(c, '\t' | '\r' | '\n'))
    {
        out.error_message = Some("SSH 后台命令无效".into());
        return out;
    }
    let op_id = OperationId::DaemonExec(NEXT_DAEMON_EXEC.fetch_add(1, Ordering::Relaxed));
    let (_registration, cancellation) = match ExecRegistration::register_operation_with_token(
        session_id,
        op_id,
        cancel.child_token(),
    ) {
        Ok(pair) => pair,
        Err(error) => {
            out.error_message = Some(error.to_string());
            return out;
        }
    };

    let mut decoders = [Utf8Chunks(Vec::new()), Utf8Chunks(Vec::new())];
    let mut stdout_buf = String::new();
    let mut stderr_buf = String::new();
    let mut remaining = max_bytes;
    let mut truncated = false;
    let result = run_channel(
        session_id,
        command,
        input,
        Duration::from_secs(timeout_secs.clamp(1, 600).into()),
        &cancellation,
        ChannelOutput::Capture(&mut |stderr, data| {
            if remaining == 0 {
                truncated |= !data.is_empty();
                return true;
            }
            let take = data.len().min(remaining);
            remaining -= take;
            truncated |= take < data.len();
            if take == 0 {
                return true;
            }
            if stderr {
                decoders[1].push_into(&data[..take], &mut stderr_buf);
            } else {
                decoders[0].push_into(&data[..take], &mut stdout_buf);
            }
            true
        }),
    )
    .await;

    if !truncated {
        if !decoders[0].0.is_empty() {
            stdout_buf.push_str(&String::from_utf8_lossy(&decoders[0].0));
        }
        if !decoders[1].0.is_empty() {
            stderr_buf.push_str(&String::from_utf8_lossy(&decoders[1].0));
        }
    }

    out.stdout = stdout_buf;
    out.stderr = stderr_buf;
    out.truncated = truncated;
    match result {
        ChannelExit::Status(code) => out.exit_code = i32::try_from(code).ok(),
        ChannelExit::Timeout => out.timed_out = true,
        ChannelExit::Cancelled => out.cancelled = true,
        ChannelExit::Error(_) => out.error_message = Some("SSH 后台命令未完成，请检查连接".into()),
    }
    out
}

static AGENT_PROFILE_SCRIPT: LazyLock<String> =
    LazyLock::new(|| server_status_command(include_str!("agent_profile.sh")));

pub async fn ssh_read_server_profile(session_id: u32) -> Result<String> {
    let (bytes, code) = read_only_exec(
        session_id,
        AGENT_PROFILE_SCRIPT.clone(),
        &PROFILE_POLICY,
        512 * 1024,
    )
    .await?;
    ensure!(code == 0, "无法采集服务器基线");
    Ok(String::from_utf8_lossy(&bytes).into())
}

pub struct RemoteTextFile {
    pub text: String,
    pub sha256: String,
    pub modified_unix: Option<u32>,
    pub size_bytes: u32,
    pub used_sudo: bool,
    pub unchanged: bool,
}

pub struct RemoteWriteOutcome {
    pub backup_path: Option<String>,
    pub new_sha256: String,
    pub created_new: bool,
    pub used_sudo: bool,
}

fn secret_path(path: &str) -> bool {
    path.to_ascii_lowercase().split('/').any(|part| {
        matches!(
            part,
            ".ssh"
                | ".gnupg"
                | ".aws"
                | ".kube"
                | ".docker"
                | ".pypirc"
                | ".git-credentials"
                | ".git"
                | ".svn"
                | ".hg"
                | "shadow"
                | "gshadow"
                | "master.passwd"
                | "shadow-"
                | "gshadow-"
                | ".my.cnf"
                | ".pgpass"
                | "pgpass"
                | ".netrc"
                | ".npmrc"
                | "credentials"
                | "secrets"
                | "secret"
                | "login.keychain-db"
        ) || part.starts_with("id_rsa")
            || part.starts_with("id_ed25519")
            || part.starts_with("ssh_host_")
            || part == ".env"
            || part.starts_with(".env.")
            || [".key", ".pem", ".p12", ".pfx", ".kdbx", ".jks"]
                .iter()
                .any(|suffix| part.ends_with(suffix))
    })
}

fn validate_path(path: &str) -> Result<()> {
    ensure!(
        path.starts_with('/')
            && path.len() <= 3600
            && !path.chars().any(char::is_control)
            && path[1..]
                .split('/')
                .all(|part| !matches!(part, "" | "." | "..")),
        "INVALID_TARGET"
    );
    ensure!(!secret_path(path), "SENSITIVE_FILE");
    Ok(())
}

fn contains_ascii_ignore_case(haystack: &str, needle: &str) -> bool {
    let needle = needle.as_bytes();
    if needle.is_empty() {
        return true;
    }
    haystack
        .as_bytes()
        .windows(needle.len())
        .any(|window| window.eq_ignore_ascii_case(needle))
}

fn ends_with_ascii_ignore_case(value: &str, suffix: &str) -> bool {
    let value = value.as_bytes();
    let suffix = suffix.as_bytes();
    value.len() >= suffix.len() && value[value.len() - suffix.len()..].eq_ignore_ascii_case(suffix)
}

fn is_sensitive_key(key: &str) -> bool {
    const EXACT: &[&str] = &[
        "password",
        "passwd",
        "requirepass",
        "masterauth",
        "api_key",
        "apikey",
        "secret_key",
        "access_token",
        "client_secret",
        "token",
        "authorization",
        "sslpassword",
        "primary_conninfo",
    ];
    EXACT.iter().any(|name| key.eq_ignore_ascii_case(name))
        || ends_with_ascii_ignore_case(key, "_password")
        || ends_with_ascii_ignore_case(key, "_token")
        || ends_with_ascii_ignore_case(key, "_secret")
}

fn is_sensitive_line(raw: &str) -> bool {
    let line = raw.trim();
    if line.is_empty() {
        return false;
    }
    if line.contains("-----")
        && ((contains_ascii_ignore_case(line, "-----begin ")
            && contains_ascii_ignore_case(line, "private key-----"))
            || contains_ascii_ignore_case(line, "-----begin pgp private key block-----"))
    {
        return true;
    }
    if line.starts_with(['#', ';']) {
        return false;
    }
    let (key, value) = line.split_once(['=', ':', ' ', '\t']).unwrap_or((line, ""));
    let key = key.trim_matches(['\'', '"']);
    if !is_sensitive_key(key) {
        return false;
    }
    let value =
        value.trim_matches(|c: char| c.is_whitespace() || matches!(c, '=' | ':' | '"' | '\''));
    !value.is_empty()
}

fn validate_text(bytes: &[u8]) -> Result<&str> {
    let text = check_text_bytes(bytes)?;
    ensure!(!text.lines().any(is_sensitive_line), "SENSITIVE_FILE");
    Ok(text)
}

fn file_encoding(label: Option<&str>) -> Result<&'static encoding_rs::Encoding> {
    Ok(match label {
        None | Some("utf-8") => encoding_rs::UTF_8,
        Some("gb18030") => encoding_rs::GB18030,
        Some("big5") => encoding_rs::BIG5,
        Some("windows-1252") => encoding_rs::WINDOWS_1252,
        _ => bail!("INVALID_TARGET"),
    })
}

fn decode_file(bytes: &[u8], label: Option<&str>) -> Result<String> {
    let codec = file_encoding(label)?;
    if codec == encoding_rs::UTF_8 {
        return Ok(validate_text(bytes)?.to_owned());
    }
    let text = codec
        .decode_without_bom_handling_and_without_replacement(bytes)
        .ok_or_else(|| anyhow!("INVALID_ENCODING"))?;
    validate_text(text.as_bytes())?;
    // Reject ambiguous mappings that would change untouched bytes on save.
    let (roundtrip, _, errors) = codec.encode(&text);
    ensure!(!errors && roundtrip == bytes, "INVALID_ENCODING");
    Ok(text.into_owned())
}

fn encode_file<'a>(text: &'a str, label: Option<&str>) -> Result<std::borrow::Cow<'a, [u8]>> {
    validate_text(text.as_bytes())?;
    let codec = file_encoding(label)?;
    let (bytes, _, errors) = codec.encode(text);
    ensure!(!errors, "INVALID_ENCODING");
    ensure!(bytes.len() <= FILE_LIMIT, "FILE_TOO_LARGE");
    if codec != encoding_rs::UTF_8 {
        ensure!(decode_file(&bytes, label)? == text, "INVALID_ENCODING");
    }
    Ok(bytes)
}

/// Local preflight for all files in a remote edit, including legacy encodings.
pub fn ssh_validate_remote_text(content: String, encoding: String) -> Result<()> {
    encode_file(&content, Some(&encoding))?;
    Ok(())
}

fn hash(bytes: &[u8]) -> String {
    hex::encode(Sha256::digest(bytes))
}

fn validate_hash(hash: &str) -> Result<()> {
    ensure!(
        hash.len() == 64
            && hash
                .bytes()
                .all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase()),
        "INVALID_TARGET"
    );
    Ok(())
}

fn validate_suffix(suffix: &str) -> Result<()> {
    ensure!(
        (1..=64).contains(&suffix.len())
            && suffix
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b == b'-'),
        "INVALID_TARGET"
    );
    Ok(())
}

fn shell_word(word: &str) -> String {
    format!("'{}'", word.replace('\'', "'\\''"))
}

#[derive(Clone, Copy)]
enum AgentFileScript {
    Read,
    Write,
    Restore,
}

fn build_escaped_file_script(script: &str, sudo: bool) -> String {
    let combined = [include_str!("agent_file_common.sh"), script]
        .join("\n")
        .replace("\r\n", "\n");
    if sudo {
        // Isolate inner script exit status 1 from sudo -n's own exit 1 (auth required).
        let wrapped =
            format!("( {combined}\n); _rc=$?; [ \"$_rc\" -ne 1 ] || exit 74; exit \"$_rc\"");
        shell_word(&wrapped)
    } else {
        shell_word(&combined)
    }
}

fn escaped_file_script(script: AgentFileScript, sudo: bool) -> &'static str {
    static READ: LazyLock<(String, String)> = LazyLock::new(|| {
        let s = include_str!("agent_read_file.sh");
        (
            build_escaped_file_script(s, false),
            build_escaped_file_script(s, true),
        )
    });
    static WRITE: LazyLock<(String, String)> = LazyLock::new(|| {
        let s = include_str!("agent_write_file.sh");
        (
            build_escaped_file_script(s, false),
            build_escaped_file_script(s, true),
        )
    });
    static RESTORE: LazyLock<(String, String)> = LazyLock::new(|| {
        let s = include_str!("agent_restore_file.sh");
        (
            build_escaped_file_script(s, false),
            build_escaped_file_script(s, true),
        )
    });
    let pair = match script {
        AgentFileScript::Read => &*READ,
        AgentFileScript::Write => &*WRITE,
        AgentFileScript::Restore => &*RESTORE,
    };
    if sudo {
        &pair.1
    } else {
        &pair.0
    }
}

fn format_file_command(escaped: &str, arguments: &[&str], sudo: bool) -> String {
    let args = arguments
        .iter()
        .map(|s| shell_word(s))
        .collect::<Vec<_>>()
        .join(" ");
    if sudo {
        let command = format!("/bin/sh -c {escaped} pagashell 1 {args}");
        format!(
            "if [ \"$(/usr/bin/id -u)\" = 0 ]; then {command}; else sudo -n -- {command}; rc=$?; [ \"$rc\" -ne 1 ] || exit 77; exit \"$rc\"; fi"
        )
    } else {
        format!("/bin/sh -c {escaped} pagashell 0 {args}")
    }
}

fn file_command(script: AgentFileScript, arguments: &[&str], sudo: bool) -> String {
    format_file_command(escaped_file_script(script, sudo), arguments, sudo)
}

#[cfg(all(test, unix))]
fn file_command_raw(script: &str, arguments: &[&str], sudo: bool) -> String {
    format_file_command(&build_escaped_file_script(script, sudo), arguments, sudo)
}

async fn run_file_command(
    session_id: u32,
    script: AgentFileScript,
    arguments: &[&str],
    use_sudo: bool,
    input: &[u8],
    modifies: bool,
) -> Result<Vec<u8>> {
    let (_registration, cancellation) = ExecRegistration::register_operation(
        session_id,
        OperationId::File(NEXT_FILE_OP.fetch_add(1, Ordering::Relaxed)),
    )?;
    let mut output = Vec::new();
    let mut received = 0usize;
    let result = run_channel(
        session_id,
        file_command(script, arguments, use_sudo),
        input,
        Duration::from_secs(30),
        &cancellation,
        ChannelOutput::Capture(&mut |stderr, bytes| {
            received = received.saturating_add(bytes.len());
            if received > FILE_LIMIT + 1024 {
                return false;
            }
            if !stderr {
                output.extend_from_slice(bytes);
            }
            true
        }),
    )
    .await;
    ensure!(received <= FILE_LIMIT + 1024, "FILE_TOO_LARGE");
    match result {
        ChannelExit::Status(0) => Ok(output),
        ChannelExit::Status(66) => bail!("FILE_CONFLICT"),
        ChannelExit::Status(67) => bail!("FILE_NOT_FOUND"),
        ChannelExit::Status(68) => bail!("FILE_ALREADY_EXISTS"),
        ChannelExit::Status(75) => bail!("FILE_TOO_LARGE"),
        ChannelExit::Status(76) => bail!("SENSITIVE_FILE"),
        ChannelExit::Status(77) => bail!("SUDO_PASSWORD_REQUIRED"),
        ChannelExit::Status(78) => bail!("INVALID_TARGET"),
        ChannelExit::Status(_) => bail!("REMOTE_FILE_OPERATION_FAILED"),
        ChannelExit::Error(_) if modifies => bail!("REMOTE_FILE_OUTCOME_UNKNOWN"),
        ChannelExit::Error(error) => Err(error),
        ChannelExit::Timeout | ChannelExit::Cancelled => bail!("REMOTE_FILE_OUTCOME_UNKNOWN"),
    }
}

pub async fn ssh_read_remote_text(
    session_id: u32,
    path: String,
    use_sudo: bool,
    encoding: Option<String>,
    known_sha256: Option<String>,
) -> Result<RemoteTextFile> {
    validate_path(&path)?;
    if let Some(known) = &known_sha256 {
        validate_hash(known)?;
    }
    let bytes = run_file_command(
        session_id,
        AgentFileScript::Read,
        &[&path, known_sha256.as_deref().unwrap_or("")],
        use_sudo,
        &[],
        false,
    )
    .await?;
    if bytes == b"unchanged\n" {
        return Ok(RemoteTextFile {
            text: String::new(),
            sha256: known_sha256.context("INVALID_TARGET")?,
            modified_unix: None,
            size_bytes: 0,
            used_sudo: use_sudo,
            unchanged: true,
        });
    }
    let separator = bytes
        .iter()
        .position(|b| *b == b'\n')
        .ok_or_else(|| anyhow!("INVALID_TARGET"))?;
    let modified_unix = std::str::from_utf8(&bytes[..separator])
        .ok()
        .and_then(|s| s.parse().ok());
    let content = &bytes[separator + 1..];
    ensure!(content.len() <= FILE_LIMIT, "FILE_TOO_LARGE");
    Ok(RemoteTextFile {
        text: decode_file(content, encoding.as_deref())?,
        sha256: hash(content),
        modified_unix,
        size_bytes: content.len() as u32,
        used_sudo: use_sudo,
        unchanged: false,
    })
}

pub struct RemoteWriteRequest {
    pub path: String,
    pub content: String,
    pub expected_sha256: Option<String>,
    pub create_if_missing: bool,
    pub create_parent_dirs: bool,
    pub backup_suffix: String,
    pub use_sudo: bool,
    pub encoding: Option<String>,
}

pub async fn ssh_write_remote_text(
    session_id: u32,
    request: RemoteWriteRequest,
) -> Result<RemoteWriteOutcome> {
    validate_path(&request.path)?;
    let content = encode_file(&request.content, request.encoding.as_deref())?;
    validate_suffix(&request.backup_suffix)?;
    if let Some(expected) = &request.expected_sha256 {
        validate_hash(expected)?;
    }
    let new_sha256 = hash(&content);
    run_file_command(
        session_id,
        AgentFileScript::Write,
        &[
            &request.path,
            request.expected_sha256.as_deref().unwrap_or(""),
            if request.create_if_missing { "1" } else { "0" },
            if request.create_parent_dirs { "1" } else { "0" },
            &request.backup_suffix,
            &new_sha256,
        ],
        request.use_sudo,
        &content,
        true,
    )
    .await?;
    let created_new = request.expected_sha256.is_none();
    Ok(RemoteWriteOutcome {
        backup_path: (!created_new)
            .then(|| format!("{}.pagashell.bak.{}", request.path, request.backup_suffix)),
        new_sha256,
        created_new,
        used_sudo: request.use_sudo,
    })
}

pub async fn ssh_restore_remote_backup(
    session_id: u32,
    path: String,
    backup_path: Option<String>,
    expected_current_sha256: String,
    expected_backup_sha256: Option<String>,
    use_sudo: bool,
) -> Result<()> {
    validate_path(&path)?;
    validate_hash(&expected_current_sha256)?;
    let (suffix, original) = match (backup_path, expected_backup_sha256) {
        (Some(backup), Some(original)) => {
            let suffix = backup
                .strip_prefix(&format!("{path}.pagashell.bak."))
                .ok_or_else(|| anyhow!("INVALID_TARGET"))?;
            validate_suffix(suffix)?;
            validate_hash(&original)?;
            (suffix.to_owned(), original)
        }
        (None, None) => (String::new(), String::new()),
        _ => bail!("INVALID_TARGET"),
    };
    run_file_command(
        session_id,
        AgentFileScript::Restore,
        &[&path, &expected_current_sha256, &suffix, &original],
        use_sudo,
        &[],
        true,
    )
    .await?;
    Ok(())
}

#[cfg(all(test, unix))]
#[path = "agent_ops_tests.rs"]
mod tests;
