use super::*;
use std::fs;
use std::io::Write;
use std::os::unix::fs::{symlink, PermissionsExt};
use std::process::{Command, Output, Stdio};

use russh::keys::ssh_key::private::{Ed25519Keypair, KeypairData};
use russh::keys::PrivateKey;
use russh::server;
use serde_json::{json, Value};
use std::sync::Arc;

use crate::api::ssh::{key_ops_exec, ssh_authenticate, ssh_disconnect, ssh_handshake};

fn file_op(script: &str, arguments: &[&str], input: &[u8]) -> Output {
    let remote_command = file_command_raw(script, arguments, false);
    if !input.is_empty() {
        assert!(!remote_command.contains(&format!("'{}'", String::from_utf8_lossy(input))));
    }
    let mut child = Command::new("/bin/sh")
        .args(["-c", &remote_command])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    let _ = child.stdin.take().unwrap().write_all(input);
    child.wait_with_output().unwrap()
}

const READ: &str = include_str!("agent_read_file.sh");
const WRITE: &str = include_str!("agent_write_file.sh");
const RESTORE: &str = include_str!("agent_restore_file.sh");

fn query(input: &Value) -> Value {
    let command = code_query_command();
    assert!(command.len() <= 32_000);
    let mut child = Command::new("/bin/sh")
        .args(["-c", &command])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    serde_json::to_writer(child.stdin.take().unwrap(), input).unwrap();
    let result = child.wait_with_output().unwrap();
    assert!(result.status.success(), "{result:?}");
    serde_json::from_slice(&result.stdout).unwrap()
}

#[test]
fn project_queries_handle_unicode_globs_exclusions_and_search_modes() {
    let directory = tempfile::tempdir().unwrap();
    let root = directory.path().join("项目 a'b $(unexpanded)");
    for name in ["src/nested", "dev", "build", ".git", ".ssh", "test"] {
        fs::create_dir_all(root.join(name)).unwrap();
    }
    fs::write(root.join("main.rs"), "fn main() {}\n").unwrap();
    fs::write(
        root.join("src/nested/引号'.rs"),
        "\u{feff}一\r\n  App::new();\r\nDB_PASSWORD=omit-me\r\napp::test();\r\n结束\n",
    )
    .unwrap();
    for name in [
        "dev/pkg.rs",
        "build/output.rs",
        ".ssh/key.rs",
        ".git/hidden.rs",
        "test/a.rs",
    ] {
        fs::write(root.join(name), "hello\n").unwrap();
    }
    symlink(root.join("main.rs"), root.join("link.rs")).unwrap();
    symlink(root.join("src"), root.join("outside")).unwrap();
    let mut find = json!({"root":root, "op":"find", "offset":0, "globs":["**/*.rs", "!test/**"]});
    let result = query(&find);
    let paths: Vec<_> = result["rows"]
        .as_array()
        .unwrap()
        .iter()
        .map(|row| row["path"].as_str().unwrap())
        .collect();
    assert_eq!(paths, ["main.rs", "dev/pkg.rs", "src/nested/引号'.rs"]);
    find["offset"] = json!(1);
    find["include_generated"] = json!(true);
    assert_eq!(query(&find)["rows"][0]["path"], "build/output.rs");
    let mut search = json!({"root":root,"op":"search","offset":0, "pattern":"app::",
        "globs":["src/**/*.rs"], "context":1, "ignore_case":true});
    let result = query(&search);
    assert_eq!(result["rows"][0]["line"], 2);
    assert_eq!(result["rows"][0]["column"], 3);
    assert_eq!(result["rows"][0]["context"], json!([[1, "一"]]));
    assert_eq!(result["rows"][1]["context"], json!([[5, "结束"]]));
    assert!(!result.to_string().contains("omit-me"));
    search["mode"] = json!("count");
    search["regex"] = json!(true);
    search["pattern"] = json!("app::[a-z]+");
    assert_eq!(
        query(&search)["rows"],
        json!([{"path":"src/nested/引号'.rs", "lines":2}])
    );
    search["mode"] = json!("files");
    assert_eq!(
        query(&search)["rows"],
        json!([{"path":"src/nested/引号'.rs"}])
    );
    search["pattern"] = json!("(");
    assert_eq!(query(&search)["error"], "invalid_regex");
    find["root"] = json!(root.join("outside"));
    assert_eq!(query(&find)["error"], "invalid_or_protected_root");
}

#[test]
fn search_windows_are_bounded_and_omit_private_files_and_binary_data() {
    let directory = tempfile::tempdir().unwrap();
    let root = directory.path();
    for name in [
        ".env.local",
        "client.pem",
        "id_ed25519",
        "old.pagashell.bak.123",
    ] {
        fs::write(root.join(name), "match\n").unwrap();
    }
    fs::write(root.join("a.dat"), "match\0").unwrap();
    fs::write(root.join("b"), "-----BEGIN PRIVATE KEY-----\nmatch\n").unwrap();
    fs::write(root.join("test.txt"), "match\n".repeat(1005)).unwrap();
    let mut args = json!({"root":root,"op":"search","offset":0,"pattern":"match"});
    let first = query(&args);
    assert_eq!(first["skipped"], 2);
    assert_eq!(first["more"], true);
    assert_eq!(first["rows"].as_array().unwrap().len(), 1000);
    args["offset"] = json!(1000);
    let next = query(&args);
    assert_eq!(next["rows"][0]["line"], 1001);
    assert_eq!(next["rows"].as_array().unwrap().len(), 5);
    assert_eq!(next["more"], false);
}

#[test]
fn code_files_revalidate_raw_bytes_and_round_trip_legacy_encodings() {
    let directory = tempfile::tempdir().unwrap();
    let root = directory.path();
    let file = root.join("价格与单引号's.txt");
    let path = file.to_str().unwrap();
    for (label, text) in [
        ("gb18030", "价格=五元\r\n"),
        ("big5", "繁體中文\n"),
        ("windows-1252", "prix=3€\r\n"),
        ("utf-8", "\u{feff}中文🙂\n"),
    ] {
        let bytes = encode_file(text, Some(label)).unwrap();
        assert_eq!(decode_file(&bytes, Some(label)).unwrap(), text);
        assert_eq!(hash(&bytes), hash(&encode_file(text, Some(label)).unwrap()));
    }
    assert!(encode_file("测试", Some("windows-1252")).is_err());
    assert!(decode_file(b"\xff", Some("utf-8")).is_err());
    assert!(decode_file(b"\x81", Some("gb18030")).is_err());
    assert!(encode_file("ok", Some("auto")).is_err());
    let label = Some("gb18030");
    let original = encode_file("价格=五元\r\n", label).unwrap();
    let updated = encode_file("价格=十元\r\n", label).unwrap();
    fs::write(&file, &original).unwrap();
    let digest = hash(&original);
    let cached = file_op(READ, &[path, &digest], &[]);
    assert!(cached.status.success());
    assert_eq!(cached.stdout, b"unchanged\n");
    let matched =
        query(&json!({"root":root,"op":"search","pattern":"五元","encoding":"gb18030","offset":0}));
    assert_eq!(matched["rows"][0]["text"], "价格=五元");
    let applied = file_op(
        WRITE,
        &[path, &digest, "0", "0", "test-enc", &hash(&updated)],
        &updated,
    );
    assert!(applied.status.success(), "{applied:?}");
    assert_eq!(fs::read(&file).unwrap(), updated.as_ref());
    assert_eq!(
        fs::read(format!("{path}.pagashell.bak.test-enc")).unwrap(),
        original.as_ref()
    );
    let refreshed = file_op(READ, &[path, &digest], &[]);
    assert!(refreshed.status.success());
    assert!(refreshed.stdout.ends_with(&updated));
}

#[test]
fn preserves_mode_and_refuses_to_overwrite_external_changes() {
    let directory = tempfile::tempdir().unwrap();
    let file = directory.path().join("db config's.conf");
    let path = file.to_str().unwrap();
    let backup = format!("{path}.pagashell.bak.test-1");
    fs::write(&file, b"old\n").unwrap();
    fs::set_permissions(&file, fs::Permissions::from_mode(0o640)).unwrap();
    let before = hash(b"old\n");
    let after = hash(b"new\n");
    let bad_write = file_op(WRITE, &[path, &after, "0", "0", "test-1", &after], b"new\n");
    assert_eq!(bad_write.status.code(), Some(66));
    assert!(!std::path::Path::new(&backup).exists());

    let write = file_op(
        WRITE,
        &[path, &before, "0", "0", "test-1", &after],
        b"new\n",
    );
    assert!(write.status.success(), "{write:?}");
    assert_eq!(fs::read(&file).unwrap(), b"new\n");
    assert_eq!(fs::read(&backup).unwrap(), b"old\n");
    assert_eq!(
        fs::metadata(&file).unwrap().permissions().mode() & 0o777,
        0o640
    );
    let read = file_op(READ, &[path], &[]);
    assert!(read.status.success(), "{read:?}");
    assert!(read.stdout.ends_with(b"\nnew\n"));

    assert_eq!(
        file_op(RESTORE, &[path, &before, "test-1", &before], &[])
            .status
            .code(),
        Some(66)
    );
    let restore = file_op(RESTORE, &[path, &after, "test-1", &before], &[]);
    assert!(restore.status.success(), "{restore:?}");
    assert_eq!(fs::read(&file).unwrap(), b"old\n");
}

#[test]
fn creation_requires_complete_stdin_and_does_not_overwrite_an_existing_file() {
    let directory = tempfile::tempdir().unwrap();
    let file = directory.path().join("new/nested/service.conf");
    let path = file.to_str().unwrap();
    let digest = hash(b"feature=on\n");
    let args = [path, "", "1", "1", "new", &digest];
    assert_eq!(file_op(READ, &[path], &[]).status.code(), Some(67));
    assert_eq!(file_op(WRITE, &args, b"feature").status.code(), Some(66));
    assert!(!file.exists());
    let create = file_op(WRITE, &args, b"feature=on\n");
    assert!(create.status.success(), "{create:?}");
    assert_eq!(
        file_op(WRITE, &args, b"feature=on\n").status.code(),
        Some(68)
    );
    assert!(file_op(RESTORE, &[path, &digest, "", ""], &[])
        .status
        .success());
    assert!(!file.exists());
}

#[test]
fn rejects_sensitive_files_and_symbolic_links() {
    let directory = tempfile::tempdir().unwrap();
    let secret = directory.path().join(".ssh");
    fs::create_dir(&secret).unwrap();
    fs::write(secret.join("custom"), "credential").unwrap();
    let link = directory.path().join("public-dir");
    symlink(&secret, &link).unwrap();
    assert_eq!(
        file_op(READ, &[link.join("custom").to_str().unwrap()], &[])
            .status
            .code(),
        Some(76)
    );
    let final_link = directory.path().join("not-a-config");
    symlink(secret.join("custom"), &final_link).unwrap();
    assert_eq!(
        file_op(READ, &[final_link.to_str().unwrap()], &[])
            .status
            .code(),
        Some(78)
    );
    for path in [
        "/etc/../etc/shadow",
        "/etc/shadow",
        "/home/me/.docker/config.json",
        "/home/me/.pypirc",
        "/home/me/.git-credentials",
        "/home/me/.git/config",
        "/home/me/.ssh/key",
        "/etc/cert.pem",
    ] {
        assert!(validate_path(path).is_err());
    }
    let docker = directory.path().join(".docker");
    fs::create_dir(&docker).unwrap();
    fs::write(docker.join("config.json"), "{}").unwrap();
    let alias = directory.path().join("visible");
    symlink(&docker, &alias).unwrap();
    let denied = file_op(READ, &[alias.join("config.json").to_str().unwrap()], &[]);
    assert_eq!(denied.status.code(), Some(76));
    for bytes in [
        b"-----BEGIN OPENSSH PRIVATE KEY-----".as_slice(),
        b"-----begin rsa private key-----",
        b"requirepass example",
        b"password = example",
        b"DB_PASSWORD=secret",
        b"\"Api_Key\": \"abc\"",
        b"auth_token: xyz",
    ] {
        assert!(validate_text(bytes).is_err());
    }
    for bytes in [
        b"# password = ignored comment\ninnodb_buffer_pool_size = 4G\n".as_slice(),
        b"; requirepass commented\nmax_connections = 500\n",
        b"password =\n",
    ] {
        assert!(validate_text(bytes).is_ok());
    }
}

#[test]
fn local_profile_returns_versioned_section_fields() {
    let profile = Command::new("/bin/sh")
        .args(["-c", include_str!("agent_profile.sh")])
        .output()
        .unwrap();
    assert!(profile.status.success(), "{profile:?}");
    let output = String::from_utf8(profile.stdout).unwrap();
    assert!(output.lines().any(|line| line.starts_with("system=")));
    assert!(output.lines().any(|line| line.starts_with("privilege=")));
}

#[tokio::test]
async fn cancellation_is_scoped_and_registration_is_released() {
    let (guard, token) = ExecRegistration::register(333, 222).unwrap();
    let (_other, other) = ExecRegistration::register(334, 223).unwrap();
    let (_file, file) = ExecRegistration::register_operation(333, OperationId::File(222)).unwrap();
    ssh_exec_cancel(334, 222).await;
    assert!(!token.is_cancelled());
    close_session(333);
    assert!(token.is_cancelled());
    assert!(file.is_cancelled());
    assert!(!other.is_cancelled());
    drop(guard);
    assert!(ExecRegistration::register(333, 222).is_ok());
}

#[test]
fn utf8_packets_join_without_corrupting_multibyte_output() {
    let mut decoder = Utf8Chunks(Vec::new());
    let mut output = String::new();
    let text = "你好".as_bytes();
    decoder.push_into(&text[..1], &mut output);
    assert!(output.is_empty());
    decoder.push_into(&text[1..4], &mut output);
    assert_eq!(output, "你");
    decoder.push_into(&text[4..], &mut output);
    assert_eq!(output, "你好");
    decoder.push_into(&[255, b'!'], &mut output);
    assert_eq!(output, "你好�!");
}

struct LoopbackExec {
    channels: HashMap<russh::ChannelId, (bool, Vec<u8>)>,
    ready: tokio::sync::mpsc::UnboundedSender<()>,
    project: Option<ProjectPipe>,
    project_channel: Option<russh::ChannelId>,
    fixture_secret: Option<String>,
}

struct ProjectPipe {
    child: tokio::process::Child,
    output: tokio::io::BufReader<tokio::process::ChildStdout>,
}

impl server::Handler for LoopbackExec {
    type Error = russh::Error;

    async fn auth_password(
        &mut self,
        user: &str,
        password: &str,
    ) -> Result<server::Auth, Self::Error> {
        if let Some(secret) = &self.fixture_secret {
            if user != "fixture" || password != secret {
                return Ok(server::Auth::reject());
            }
        }
        Ok(server::Auth::Accept)
    }

    async fn channel_open_session(
        &mut self,
        _: russh::Channel<server::Msg>,
        reply: server::ChannelOpenHandle,
        _: &mut server::Session,
    ) -> Result<(), Self::Error> {
        reply.accept().await;
        Ok(())
    }

    async fn exec_request(
        &mut self,
        channel: russh::ChannelId,
        command: &[u8],
        session: &mut server::Session,
    ) -> Result<(), Self::Error> {
        if command == b"pagacode serve" {
            self.project_channel = Some(channel);
            session.channel_success(channel)?;
            return Ok(());
        }
        if self.fixture_secret.is_some() {
            // Deterministic response for the packaged MCP background-exec test.
            if command == b"uptime" {
                session.channel_success(channel)?;
                session.data(channel, b"fixture uptime\n".to_vec())?;
                session.exit_status_request(channel, 0)?;
                session.eof(channel)?;
                session.close(channel)?;
                return Ok(());
            }
            session.channel_failure(channel)?;
            session.close(channel)?;
            return Ok(());
        }
        if command == b"bounded" {
            session.channel_success(channel)?;
            session.data(channel, b"out".to_vec())?;
            session.extended_data(channel, 1, b"err".to_vec())?;
            session.extended_data(channel, 2, b"other".to_vec())?;
            session.exit_status_request(channel, 7)?;
            session.eof(channel)?;
            session.close(channel)?;
            return Ok(());
        }
        self.channels
            .insert(channel, (command == b"fixture", Vec::new()));
        session.channel_success(channel)?;
        Ok(())
    }

    async fn data(
        &mut self,
        channel: russh::ChannelId,
        data: &[u8],
        session: &mut server::Session,
    ) -> Result<(), Self::Error> {
        if self.project_channel == Some(channel) {
            if let Some(pipe) = &mut self.project {
                use tokio::io::{AsyncBufReadExt, AsyncWriteExt};
                pipe.child
                    .stdin
                    .as_mut()
                    .unwrap()
                    .write_all(data)
                    .await
                    .unwrap();
                if data.ends_with(b"\n") {
                    let mut reply = Vec::new();
                    pipe.output.read_until(b'\n', &mut reply).await.unwrap();
                    assert!(!reply.is_empty());
                    session.data(channel, reply)?;
                }
            } else {
                session.data(channel, data.to_vec())?;
            }
            return Ok(());
        }
        self.channels
            .get_mut(&channel)
            .unwrap()
            .1
            .extend_from_slice(data);
        Ok(())
    }

    async fn channel_eof(
        &mut self,
        channel: russh::ChannelId,
        session: &mut server::Session,
    ) -> Result<(), Self::Error> {
        if self.project_channel == Some(channel) {
            self.project_channel = None;
            if let Some(mut pipe) = self.project.take() {
                drop(pipe.child.stdin.take());
                let _ = pipe.child.wait().await;
            }
            session.eof(channel)?;
            session.close(channel)?;
            return Ok(());
        }
        let (reply, input) = self.channels.remove(&channel).unwrap();
        if reply {
            session.data(channel, input)?;
            session.extended_data(channel, 1, b"fixture stderr".to_vec())?;
            session.exit_status_request(channel, 7)?;
            session.eof(channel)?;
            session.close(channel)?;
        } else {
            session.data(channel, b"waiting".to_vec())?;
            let _ = self.ready.send(());
        }
        Ok(())
    }

    async fn pty_request(
        &mut self,
        _: russh::ChannelId,
        _: &str,
        _: u32,
        _: u32,
        _: u32,
        _: u32,
        _: &[(russh::Pty, u32)],
        _: &mut server::Session,
    ) -> Result<(), Self::Error> {
        panic!("Agent exec must not allocate a terminal");
    }
}

async fn loopback_exec() -> (
    u32,
    tokio::sync::mpsc::UnboundedReceiver<()>,
    tokio::task::JoinHandle<()>,
) {
    loopback_with_project(None).await
}

async fn loopback_with_project(
    project: Option<ProjectPipe>,
) -> (
    u32,
    tokio::sync::mpsc::UnboundedReceiver<()>,
    tokio::task::JoinHandle<()>,
) {
    let (port, started, server) = start_loopback(project, None).await;
    let handshake = ssh_handshake("127.0.0.1".into(), port).await.unwrap();
    let session = ssh_authenticate(
        handshake.session_id,
        handshake.fingerprint,
        "fixture".into(),
        "fixture".into(),
    )
    .await
    .unwrap();
    (session, started, server)
}

async fn start_loopback(
    project: Option<ProjectPipe>,
    fixture_secret: Option<String>,
) -> (
    u16,
    tokio::sync::mpsc::UnboundedReceiver<()>,
    tokio::task::JoinHandle<()>,
) {
    let (ready, started) = tokio::sync::mpsc::unbounded_channel();
    let listener = tokio::net::TcpListener::bind(("127.0.0.1", 0))
        .await
        .unwrap();
    let port = listener.local_addr().unwrap().port();
    let server = tokio::spawn(async move {
        let mut seed = [84; 32];
        if fixture_secret.is_some() {
            getrandom::fill(&mut seed).unwrap();
        }
        let key = PrivateKey::new(
            KeypairData::Ed25519(Ed25519Keypair::from_seed(&seed)),
            "loopback fixture",
        )
        .unwrap();
        if fixture_secret.is_some() {
            let fingerprint = key
                .public_key()
                .fingerprint(russh::keys::ssh_key::HashAlg::Sha256);
            println!("PROJECT_FIXTURE {port} {fingerprint}");
            std::io::stdout().flush().unwrap();
        }
        let config = Arc::new(crate::api::ssh::test_server_config(key));
        let (socket, _) = listener.accept().await.unwrap();
        let channel = server::run_stream(
            config,
            socket,
            LoopbackExec {
                channels: HashMap::new(),
                ready,
                project,
                project_channel: None,
                fixture_secret,
            },
        )
        .await
        .unwrap();
        let _ = channel.await;
    });
    (port, started, server)
}

// One disposable connection for project_mcp_lifecycle_test.dart. Only test
// builds include this entry point. Cargo relays the ephemeral port and host
// fingerprint on stdout. The secret is never printed or passed to PagaCode.
#[tokio::test]
#[ignore = "started by the optional Flutter MCP + SSH integration test"]
async fn flutter_project_ssh_fixture() {
    let secret = std::env::var("PAGASHELL_PROJECT_FIXTURE_SECRET").unwrap();
    assert!(secret.len() >= 32);
    let config = std::env::var_os("PAGACODE_CONFIG").unwrap();
    let mut child = tokio::process::Command::new(std::env::var_os("PAGACODE_BIN").unwrap())
        .arg("serve")
        .env("PAGACODE_CONFIG", config)
        .env_remove("PAGASHELL_PROJECT_FIXTURE_SECRET")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .kill_on_drop(true)
        .spawn()
        .unwrap();
    let output = tokio::io::BufReader::new(child.stdout.take().unwrap());
    let (_, _, server) = start_loopback(Some(ProjectPipe { child, output }), Some(secret)).await;
    timeout(Duration::from_secs(45), server)
        .await
        .unwrap()
        .unwrap();
}

#[tokio::test]
async fn pagacode_loopback_roundtrips_frames_on_one_channel() {
    use crate::api::paga_code::*;
    let (session, _, server) = loopback_exec().await;
    let id = paga_code_open(session).await.unwrap();
    for input in ["数据".repeat(12000), "second".into()] {
        let frame = json!({"id":1,"args":{"text":input}}).to_string();
        assert_eq!(
            paga_code_request(session, id, frame.clone()).await.unwrap(),
            frame
        );
    }
    ssh_disconnect(session).await.unwrap();
    assert!(paga_code_request(session, id, "{}".into()).await.is_err());
    server.abort();
}

#[tokio::test]
#[ignore = "set PAGACODE_BIN to the local PagaCode executable"]
async fn pagacode_native_ssh_smoke() {
    use crate::api::paga_code::*;
    let bin = std::env::var_os("PAGACODE_BIN").expect("PAGACODE_BIN");
    let tmp = tempfile::tempdir().unwrap();
    let root = tmp.path().join("project");
    fs::create_dir(&root).unwrap();
    let file = root.join("demo.rs");
    fs::write(&file, "fn hello() { /* 中文 */ }\n").unwrap();
    // Use the normal registration path, including macOS /var -> /private/var.
    let config = tmp.path().join("policy/projects.json");
    let registered = tokio::process::Command::new(&bin)
        .args(["register", "demo"])
        .arg(&root)
        .args(["--code", "--write", "--fts"])
        .env("PAGACODE_CONFIG", &config)
        .output()
        .await
        .unwrap();
    assert!(registered.status.success());
    let mut child = tokio::process::Command::new(bin)
        .arg("serve")
        .env("PAGACODE_CONFIG", &config)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .kill_on_drop(true)
        .spawn()
        .unwrap();
    let output = tokio::io::BufReader::new(child.stdout.take().unwrap());
    let (session, _, server) = loopback_with_project(Some(ProjectPipe { child, output })).await;
    let id = paga_code_open(session).await.unwrap();
    let rpc = |n: u32, op: &'static str, args: Value| async move {
        let frame = json!({"id":n,"op":op,"args":args}).to_string();
        let raw = paga_code_request(session, id, frame).await.unwrap();
        let result: Value = serde_json::from_str(&raw).unwrap();
        assert_eq!(result["id"], n);
        assert!(result["error"].is_null(), "{result}");
        result["result"].clone()
    };
    assert_eq!(
        rpc(
            1,
            "hello",
            json!({"project":"demo","protocol":1,"access":"code","writable":true})
        )
        .await["protocol"],
        1
    );
    assert_eq!(
        rpc(2, "search", json!({"kind":"symbol","query":"hello"})).await["rows"][0]["line"],
        1
    );
    let read = rpc(
        3,
        "read",
        json!({"files":[{"path":"demo.rs","symbol":"hello"}]}),
    )
    .await;
    assert!(read["files"][0]["content"]
        .as_str()
        .unwrap()
        .contains("中文"));
    let preview = rpc(
        4,
        "preview",
        json!({"files":[{"path":"demo.rs","edits":[{"old_text":"hello","new_text":"bye"}]}]}),
    )
    .await;
    let change = json!({"change_id":preview["change_id"]});
    assert_eq!(rpc(5, "apply", change.clone()).await["count"], 1);
    assert!(fs::read_to_string(&file).unwrap().contains("bye"));
    assert_eq!(rpc(6, "rollback", change).await["count"], 1);
    assert!(fs::read_to_string(file).unwrap().contains("hello"));
    paga_code_close(session, id).await;
    ssh_disconnect(session).await.unwrap();
    server.abort();
}

#[tokio::test]
async fn bounded_channels_count_all_streams_and_preserve_exit_and_errors() {
    let (session, _, server) = loopback_exec().await;
    let keys = |limit| key_ops_exec(session, "bounded".into(), Duration::from_secs(2), limit);
    let profile = |limit| read_only_exec(session, "bounded".into(), &PROFILE_POLICY, limit);
    let captured = keys(11).await.unwrap();
    assert_eq!(captured.stdout, b"out");
    assert_eq!(captured.stderr, b"err");
    assert_eq!(captured.exit_code, 7);
    assert_eq!(profile(11).await.unwrap(), (b"out".to_vec(), 7));
    assert_eq!(
        keys(10).await.err().unwrap().to_string(),
        "远端返回数据过大，已中止操作"
    );
    assert_eq!(
        profile(10).await.unwrap_err().to_string(),
        PROFILE_POLICY.too_large
    );
    let timeout = key_ops_exec(session, "no reply".into(), Duration::from_millis(100), 11);
    assert_eq!(timeout.await.err().unwrap().to_string(), "远端密钥操作超时");
    assert_eq!(keys(11).await.unwrap().stdout, b"out");
    ssh_disconnect(session).await.unwrap();
    server.abort();
}

#[tokio::test]
async fn streaming_flushes_before_exit_and_stops_on_closed_sink() {
    let (session, _, server) = loopback_exec().await;
    let events = Mutex::new(Vec::new());
    let emit = |event: SshExecEvent| {
        events.lock().unwrap().push((event.kind, event.data));
        false
    };
    let mut batcher = ExecBatcher::new(&emit);
    let result = run_channel(
        session,
        "fixture waits".into(),
        &[],
        Duration::from_secs(2),
        &CancellationToken::new(),
        ChannelOutput::Stream(&mut batcher),
    )
    .await;
    assert!(matches!(result, ChannelExit::Cancelled));
    assert_eq!(
        *events.lock().unwrap(),
        [("stdout".into(), "waiting".into())]
    );
    ssh_disconnect(session).await.unwrap();
    server.abort();
}

#[tokio::test]
async fn ssh_exec_delivers_stdin_streams_and_exit_and_cancels_only_its_channel() {
    let (session, mut started, server) = loopback_exec().await;
    let (registered, token) = ExecRegistration::register(session, 456).unwrap();
    let hanging = tokio::spawn(async move {
        run_channel(
            session,
            "fixture waits".into(),
            &[],
            Duration::from_secs(8),
            &token,
            ChannelOutput::Capture(&mut |_, _| true),
        )
        .await
    });
    timeout(Duration::from_secs(2), started.recv())
        .await
        .unwrap()
        .unwrap();
    ssh_exec_cancel(session, 456).await;
    assert!(matches!(
        timeout(Duration::from_secs(2), hanging)
            .await
            .unwrap()
            .unwrap(),
        ChannelExit::Cancelled
    ));
    drop(registered);

    // A second SSH channel on the same authenticated connection still works.
    let mut output = [Vec::new(), Vec::new()];
    let result = run_channel(
        session,
        "fixture".into(),
        "测试 stdin\n".as_bytes(),
        Duration::from_secs(2),
        &CancellationToken::new(),
        ChannelOutput::Capture(&mut |stderr, bytes| {
            output[usize::from(stderr)].extend_from_slice(bytes);
            true
        }),
    )
    .await;
    assert!(matches!(result, ChannelExit::Status(7)));
    assert_eq!(output[0], "测试 stdin\n".as_bytes());
    assert_eq!(output[1], b"fixture stderr");

    let timeout_result = run_channel(
        session,
        "fixture waits".into(),
        &[],
        Duration::from_millis(100),
        &CancellationToken::new(),
        ChannelOutput::Capture(&mut |_, _| true),
    )
    .await;
    assert!(matches!(timeout_result, ChannelExit::Timeout));
    ssh_disconnect(session).await.unwrap();
    server.abort();
}

#[test]
fn sudo_file_command_distinguishes_script_exit_1_from_sudo_rejection() {
    // Exercise the same non-root branch even on CI running as root.
    let run = |sudo: &str, script: &str| {
        let cmd = file_command_raw(script, &[], true).replace("/usr/bin/id -u", "printf 1000");
        Command::new("/bin/sh")
            .args(["-c", &format!("sudo() {{ {sudo}; }}\n{cmd}")])
            .env("PATH", "")
            .output()
            .unwrap()
            .status
            .code()
    };
    let allow = r#"shift 2; "$@""#;
    assert_eq!(run(allow, "exit 1"), Some(74));
    assert_eq!(run(allow, "exit 66"), Some(66));
    assert_eq!(run("return 1", "exit 0"), Some(77));
}
