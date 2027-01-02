//! Loopback fixtures use temporary configs, generated keys and disposable tokens.
use super::*;
use crate::{
    api::page::PageGateway,
    daemon::{ipc_server::LocalUiSession, protocol::IpcMessage, state::ProjectBackend},
    page::GoRelay,
};
use std::{
    fs,
    io::Write,
    net::TcpListener,
    process::{Command, Stdio},
};
use tokio::sync::{mpsc, oneshot};

const NODE: &str = "node_0123456789abcdefg";
const PROJECT: &str = "proj_0123456789abcdefg";

fn project() -> SyncedCodeProject {
    SyncedCodeProject {
        id: PROJECT.into(),
        name: "Native".into(),
        backend: ProjectBackend::Node,
        node_id: NODE.into(),
        address: "Development".into(),
        selector: "demo".into(),
        access: "code".into(),
        writable: true,
        ..Default::default()
    }
}

fn direct(port: u16) -> SyncedCodeNode {
    SyncedCodeNode {
        id: NODE.into(),
        name: "Development".into(),
        mode: CodeNodeMode::Direct,
        hostname: "127.0.0.1".into(),
        port,
        gateway_id: None,
        secret_ref: format!("pagacode.node.{NODE}"),
    }
}

fn page_gateway(page: &PageGateway) -> SyncedHost {
    SyncedHost {
        id: "via".into(),
        name: "Page".into(),
        hostname: page.server_host.clone(),
        port: page.server_port,
        is_gateway: true,
        gateway_type: "page".into(),
        page_client_id: page.client_id.clone(),
        page_server_fingerprint: page.server_fingerprint.clone(),
        ..Default::default()
    }
}

fn certificate(hostname: &str, port: u16, fingerprint: &str) -> SyncedKnownHost {
    SyncedKnownHost {
        protocol: "pagacode".into(),
        hostname: hostname.into(),
        port,
        key_type: KEY_TYPE.into(),
        fingerprint: fingerprint.into(),
    }
}

async fn setup(
    node: SyncedCodeNode,
    token: &str,
    gateway: Option<SyncedHost>,
    known: Vec<SyncedKnownHost>,
) -> Arc<DaemonHub> {
    let hub = DaemonHub::new(oneshot::channel().0);
    {
        let mut state = hub.state.write().await;
        state.secrets.apply_updates(
            [
                (node.secret_ref.clone(), Some(token.into())),
                ("sec-host-via".into(), Some("access".into())),
            ]
            .into(),
        );
        state.settings.code_nodes = vec![node];
        for row in known {
            state.record_known_host(row);
        }
        if let Some(gw) = gateway {
            state.gateways.insert(gw.id.clone(), gw);
        }
    }
    hub.projects.sync(true, vec![project()]).await;
    hub
}

async fn attach(hub: &Arc<DaemonHub>) -> (Arc<LocalUiSession>, mpsc::Receiver<IpcMessage>) {
    let (ui, rx, _) = hub.open_local_ui_session().await;
    ui.request("ui.attach", json!({})).await.unwrap();
    (ui, rx)
}

async fn review(ui: &LocalUiSession, rx: &mut mpsc::Receiver<IpcMessage>, changed: bool) -> Value {
    review_for(ui, rx, changed, PROJECT).await
}

async fn review_for(
    ui: &LocalUiSession,
    rx: &mut mpsc::Receiver<IpcMessage>,
    changed: bool,
    key: &str,
) -> Value {
    timeout(Duration::from_secs(5), async {
        while let Some(msg) = rx.recv().await {
            if let IpcMessage::Callback { id, method, params } = msg {
                assert_eq!(method, "ssh.host_key_review");
                assert_eq!(params["protocol"], "pagacode");
                assert_eq!(params["changed"], changed);
                assert_eq!(params["keyType"], KEY_TYPE);
                assert_eq!(params["projectId"], key);
                // Even a stale UI approval must not overrule a changed certificate.
                ui.reply_callback(id, Some(json!({"approved":true})), None)
                    .await
                    .unwrap();
                return params;
            }
        }
        panic!("missing review")
    })
    .await
    .unwrap()
}

#[test]
fn pagacode_trust_preserves_case_sensitive_page_ids() {
    let mut state = DaemonState::default();
    for host in [
        "Work@relay.test",
        "work@relay.test",
        "Work/127.0.0.1",
        "work/127.0.0.1",
    ] {
        state.record_known_host(certificate(host, 9443, "leaf"));
    }
    for (upper, lower) in [
        ("Work@relay.test", "work@relay.test"),
        ("Work/127.0.0.1", "work/127.0.0.1"),
    ] {
        assert!(state.remove_known_host_if_matches("pagacode", upper, 9443, KEY_TYPE, "leaf"));
        assert!(state.find_known_host("pagacode", upper, 9443).is_none());
        assert!(state.find_known_host("pagacode", lower, 9443).is_some());
    }
}

#[test]
fn legacy_projects_are_ssh_and_invalid_bindings_fail_closed() {
    let mut old = json!({"id":PROJECT,"name":"demo","address":"user@localhost","hostId":"h","selector":"demo"});
    let p: SyncedCodeProject = serde_json::from_value(old.clone()).unwrap();
    assert_eq!(p.backend, ProjectBackend::Ssh);
    p.validate().unwrap();
    old["backend"] = json!("node");
    assert!(serde_json::from_value::<SyncedCodeProject>(old)
        .unwrap()
        .validate()
        .is_err());
    let mut node = direct(9443);
    assert!(node.valid());
    node.secret_ref = "sec-host-via".into();
    assert!(!node.valid());
    let mut raw = serde_json::to_value(node).unwrap();
    raw["token"] = json!("never-sync-here");
    assert!(serde_json::from_value::<SyncedCodeNode>(raw).is_err());
}

#[tokio::test]
async fn gateway_scope_and_type_are_enforced_without_fallback() {
    let mut node = direct(9443);
    node.gateway_id = Some("via".into());
    let mut gw = SyncedHost {
        id: "via".into(),
        hostname: "::1".into(),
        port: 22,
        gateway_type: "ssh".into(),
        service_type: "ssh".into(),
        ..Default::default()
    };
    let hub = setup(node.clone(), "dummy", Some(gw.clone()), vec![]).await;
    let mut state = hub.state.write().await;
    assert_eq!(
        Route::resolve(&state, NODE).unwrap().endpoint(),
        ("ssh-via/127.0.0.1".into(), 9443)
    );
    node.mode = CodeNodeMode::PageForward;
    state.settings.code_nodes = vec![node.clone()];
    assert_eq!(
        Route::resolve(&state, NODE).err(),
        Some("page_gateway_unavailable")
    );
    gw.gateway_type = "page".into();
    gw.page_client_id = "win-office".into();
    gw.port = 7443;
    state.gateways.insert("via".into(), gw);
    assert_eq!(
        Route::resolve(&state, NODE).unwrap().endpoint(),
        ("win-office/127.0.0.1".into(), 9443)
    );
    node.mode = CodeNodeMode::PageReverse;
    node.hostname.clear();
    state.settings.code_nodes = vec![node];
    assert_eq!(
        Route::resolve(&state, NODE).unwrap().endpoint(),
        ("win-office@--1".into(), 7443)
    );
    state.gateways.clear();
    drop(state);
    assert_eq!(
        hub.projects.connect(PROJECT, false).await.unwrap_err(),
        "page_gateway_unavailable"
    );
}

fn local_tls(alpn: &[u8]) -> (tokio_rustls::TlsAcceptor, String) {
    let key = rcgen::KeyPair::generate().unwrap();
    let cert = rcgen::CertificateParams::new(vec!["pagacode.local".into()])
        .unwrap()
        .self_signed(&key)
        .unwrap();
    let fingerprint = format!("SHA256:{}", hex::encode(Sha256::digest(cert.der())));
    let mut tls = rustls::ServerConfig::builder_with_provider(Arc::new(
        rustls::crypto::aws_lc_rs::default_provider(),
    ))
    .with_protocol_versions(&[&rustls::version::TLS13])
    .unwrap()
    .with_no_client_auth()
    .with_single_cert(
        vec![cert.der().clone()],
        rustls::pki_types::PrivatePkcs8KeyDer::from(key.serialize_der()).into(),
    )
    .unwrap();
    if !alpn.is_empty() {
        tls.alpn_protocols = vec![alpn.to_vec()];
    }
    (tokio_rustls::TlsAcceptor::from(Arc::new(tls)), fingerprint)
}

#[tokio::test]
async fn strict_mcp_and_changed_leaf_never_receive_a_token_even_after_review() {
    for (alpn, changed, reason) in [
        (ALPN, false, UNTRUSTED),
        (ALPN, true, CHANGED),
        (&b""[..], false, INVALID),
    ] {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = listener.local_addr().unwrap().port();
        let (acceptor, fp) = local_tls(alpn);
        let peer = tokio::spawn(async move {
            let (tcp, _) = listener.accept().await.unwrap();
            let mut server = acceptor.accept(tcp).await.unwrap();
            let mut bytes = vec![];
            let _ = server.read_to_end(&mut bytes).await;
            assert!(bytes.is_empty());
        });
        let known = if changed {
            vec![certificate("127.0.0.1", port, "old")]
        } else {
            vec![]
        };
        let hub = setup(direct(port), "token", None, known).await;
        let (ui, mut rx) = attach(&hub).await;
        if changed {
            let (result, prompt) = tokio::join!(
                hub.projects.connect(PROJECT, true),
                review(&ui, &mut rx, true)
            );
            assert_eq!(prompt["previousFingerprint"], "old");
            assert_eq!(prompt["fingerprint"], fp);
            assert_eq!(result.unwrap_err(), reason);
        } else {
            let result = hub
                .projects
                .call(PROJECT, "project_status", Map::new(), "mcp")
                .await;
            assert_eq!(result.unwrap_err(), reason);
            while let Ok(m) = rx.try_recv() {
                assert!(!matches!(m, IpcMessage::Callback { .. }));
            }
        }
        peer.await.unwrap();
    }
}

#[tokio::test]
async fn node_test_confirms_identity_without_binding_or_sending_the_node_secret() {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let (tls, fp) = local_tls(ALPN);
    let peer = tokio::spawn(async move {
        for _ in 0..2 {
            let (tcp, _) = listener.accept().await.unwrap();
            let mut server = tls.accept(tcp).await.unwrap();
            let mut bytes = Vec::new();
            let _ = server.read_to_end(&mut bytes).await;
            assert!(bytes.is_empty());
        }
    });
    let hub = setup(direct(port), "dummy", None, vec![]).await;
    hub.projects.sync(true, vec![]).await;
    let (ui, mut rx) = attach(&hub).await;
    let callback = format!("node:{NODE}");
    let (result, prompt) = tokio::join!(
        ui.request("projects.verify_node", json!({"nodeId":NODE})),
        review_for(&ui, &mut rx, false, &callback)
    );
    assert_eq!(prompt["fingerprint"], fp);
    assert_eq!(result.unwrap(), json!({"verified":true}));
    peer.await.unwrap();
    assert_eq!(hub.projects.status_snapshot().await["clients"], json!([]));
    assert_eq!(
        hub.state
            .read()
            .await
            .find_known_host("pagacode", "127.0.0.1", port)
            .unwrap()
            .fingerprint,
        fp
    );
    hub.projects.sync(false, vec![]).await;
    assert_eq!(
        hub.projects.verify_node(NODE).await.unwrap_err(),
        "disconnected"
    );
}

#[tokio::test]
async fn a_new_leaf_after_first_approval_receives_no_hello() {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let (first, initial) = local_tls(ALPN);
    let (second, changed) = local_tls(ALPN);
    let peer = tokio::spawn(async move {
        for accept in [first, second] {
            let (tcp, _) = listener.accept().await.unwrap();
            let mut server = accept.accept(tcp).await.unwrap();
            let mut bytes = Vec::new();
            let _ = server.read_to_end(&mut bytes).await;
            assert!(bytes.is_empty());
        }
    });
    let hub = setup(direct(port), "token", None, vec![]).await;
    let (ui, mut rx) = attach(&hub).await;
    let (result, ()) = tokio::join!(hub.projects.connect(PROJECT, true), async {
        assert_eq!(review(&ui, &mut rx, false).await["fingerprint"], initial);
        let warning = review(&ui, &mut rx, true).await;
        assert_eq!(warning["previousFingerprint"], initial);
        assert_eq!(warning["fingerprint"], changed);
    });
    assert_eq!(result.unwrap_err(), CHANGED);
    peer.await.unwrap();
}

fn port() -> u16 {
    TcpListener::bind("127.0.0.1:0")
        .unwrap()
        .local_addr()
        .unwrap()
        .port()
}

struct Development {
    dir: tempfile::TempDir,
    port: u16,
    token: String,
    fingerprint: String,
}

impl Development {
    fn command(&self) -> Command {
        let mut cmd = Command::new(std::env::var("PAGACODE_BIN").expect("PAGACODE_BIN"));
        cmd.current_dir(self.dir.path())
            .env("PAGACODE_CONFIG", self.dir.path().join("cfg/projects.json"));
        cmd
    }
    fn run(&self, args: &[&str], input: Option<&str>) -> String {
        let mut child = self
            .command()
            .args(args)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .unwrap();
        if let Some(line) = input {
            writeln!(child.stdin.take().unwrap(), "{line}").unwrap();
        }
        let out = child.wait_with_output().unwrap();
        assert!(
            out.status.success(),
            "{args:?} {}",
            String::from_utf8_lossy(&out.stderr)
        );
        String::from_utf8(out.stdout).unwrap()
    }
    fn start(relay: Option<&PageGateway>) -> Self {
        let mut dev = Self {
            dir: tempfile::tempdir().unwrap(),
            port: port(),
            token: String::new(),
            fingerprint: String::new(),
        };
        let repo = dev.dir.path().join("demo");
        fs::create_dir(&repo).unwrap();
        fs::write(repo.join("test.txt"), "hello pagacode\n").unwrap();
        dev.run(
            &[
                "register",
                "demo",
                repo.to_str().unwrap(),
                "--code",
                "--write",
            ],
            None,
        );
        let output = if let Some(gw) = relay {
            let address = format!("127.0.0.1:{}", gw.server_port);
            let mut args = vec![
                "daemon",
                "init",
                "--relay",
                &address,
                "--client-id",
                &gw.client_id,
            ];
            if !gw.server_fingerprint.is_empty() {
                args.extend(["--relay-fingerprint", &gw.server_fingerprint]);
            }
            dev.run(&args, Some("client"))
        } else {
            dev.run(
                &[
                    "daemon",
                    "init",
                    "--listen",
                    &format!("127.0.0.1:{}", dev.port),
                ],
                None,
            )
        };
        let field = |s: &str| {
            output
                .split_once(s)
                .unwrap()
                .1
                .split_whitespace()
                .next()
                .unwrap()
                .to_owned()
        };
        dev.token = field("Access Token:");
        dev.fingerprint = field("Fingerprint :");
        dev.run(&["daemon", "start"], None);
        if relay.is_some() {
            let state: Value =
                serde_json::from_slice(&fs::read(dev.dir.path().join("cfg/daemon.state")).unwrap())
                    .unwrap();
            assert!(state["listen"].is_null() && state["control"].is_null());
        }
        dev
    }
}

impl Drop for Development {
    fn drop(&mut self) {
        let _ = self.command().args(["daemon", "stop"]).output();
    }
}

async fn run_project(hub: &DaemonHub) {
    let status = hub.projects.connect(PROJECT, false).await.unwrap();
    assert_eq!(status["clients"][0]["connected"], true);
    let args = json!({"files":[{"path":"test.txt"}]})
        .as_object()
        .unwrap()
        .clone();
    let result = hub
        .projects
        .call(PROJECT, "project_read", args, "desktop")
        .await
        .unwrap();
    assert!(result.to_string().contains("hello pagacode"), "{result}");
    hub.projects.disconnect(PROJECT).await;
}

struct RelayServer {
    dir: tempfile::TempDir,
    page: PageGateway,
}

impl RelayServer {
    fn command(&self, op: &str) -> Command {
        let mut cmd = Command::new(std::env::var("PAGAGATEWAY_BIN").expect("PAGAGATEWAY_BIN"));
        cmd.current_dir(self.dir.path())
            .env("HOME", self.dir.path())
            .env("APPDATA", self.dir.path())
            .args(["server", op, "-pidfile"])
            .arg(self.dir.path().join("server.pid"));
        cmd
    }
    fn run(&self, op: &str) -> String {
        let mut cmd = self.command(op);
        if op == "start" {
            cmd.arg("-config").arg(self.dir.path().join("server.json"));
        }
        if op == "clients" {
            cmd.arg("-json");
        }
        let out = cmd.output().unwrap();
        assert!(
            out.status.success(),
            "{op} {}",
            String::from_utf8_lossy(&out.stderr)
        );
        String::from_utf8(out.stdout).unwrap()
    }
    fn start(tls: bool) -> Self {
        let dir = tempfile::tempdir().unwrap();
        let port = port();
        let mut config = json!({
            "listen":format!("127.0.0.1:{port}"),
            "routes":[{"id":"workstation","client_token":"client","access_token":"access"}]
        });
        let mut fp = String::new();
        if tls {
            let key = rcgen::KeyPair::generate().unwrap();
            let cert = rcgen::CertificateParams::new(vec!["127.0.0.1".into()])
                .unwrap()
                .self_signed(&key)
                .unwrap();
            let crt = dir.path().join("server.crt");
            let pem = dir.path().join("server.key");
            fs::write(&crt, cert.pem()).unwrap();
            fs::write(&pem, key.serialize_pem()).unwrap();
            config["cert_file"] = json!(crt);
            config["key_file"] = json!(pem);
            fp = format!("SHA256:{}", hex::encode(Sha256::digest(cert.der())));
        }
        fs::write(dir.path().join("server.json"), config.to_string()).unwrap();
        let server = Self {
            dir,
            page: PageGateway {
                server_host: "127.0.0.1".into(),
                server_port: port,
                client_id: "workstation".into(),
                token: "access".into(),
                server_fingerprint: fp,
            },
        };
        server.run("start");
        server
    }
    async fn wait_online(&self) {
        let deadline = Instant::now() + Duration::from_secs(16);
        loop {
            let rows: Value = serde_json::from_str(&self.run("clients")).unwrap();
            if rows[0]["client_version"]
                .as_str()
                .is_some_and(|s| s.starts_with("pagacode-"))
            {
                assert_eq!(rows[0]["max_tunnels"], 16);
                return;
            }
            assert!(
                Instant::now() < deadline,
                "PagaCode did not register: {rows}"
            );
            tokio::time::sleep(Duration::from_millis(150)).await;
        }
    }
}
impl Drop for RelayServer {
    fn drop(&mut self) {
        let _ = self.command("stop").output();
    }
}

#[tokio::test]
#[ignore = "requires PAGACODE_BIN and PAGAGATEWAY_BIN"]
async fn real_page_reverse_tls_and_tcp_restrict_targets_and_reconnect_on_restart() {
    for tls in [true, false] {
        let server = RelayServer::start(tls);
        let mut node = direct(9443);
        node.mode = CodeNodeMode::PageReverse;
        node.gateway_id = Some("via".into());
        node.hostname.clear();
        let page = &server.page;
        let gw = page_gateway(page);
        let offline = setup(node.clone(), "unused", Some(gw.clone()), vec![]).await;
        assert_eq!(
            offline.projects.connect(PROJECT, false).await.unwrap_err(),
            "page_client_offline"
        );
        let dev = Development::start(Some(page));
        server.wait_online().await;
        for (host, port) in [("127.0.0.1", 9443), ("pagacode.page", 22)] {
            let rejected = crate::page::connect(page.clone(), host, port, Instant::now() + CONNECT)
                .await
                .err()
                .unwrap();
            assert_eq!(
                rejected.downcast_ref::<PageRejection>().unwrap().code,
                "page_target_denied"
            );
        }
        let hub = setup(
            node,
            &dev.token,
            Some(gw),
            vec![certificate(
                "workstation@127.0.0.1",
                page.server_port,
                &dev.fingerprint,
            )],
        )
        .await;
        run_project(&hub).await;
        server.run("restart");
        server.wait_online().await;
        run_project(&hub).await;
        dev.run(&["daemon", "restart"], None);
        server.wait_online().await;
        run_project(&hub).await;
    }
}

#[tokio::test]
#[ignore = "requires PAGACODE_BIN and two real keepalive intervals"]
async fn idle_ping_survives_then_invalidates_only_the_lost_transport() {
    let dev = Development::start(None);
    let hub = setup(
        direct(dev.port),
        &dev.token,
        None,
        vec![certificate("127.0.0.1", dev.port, &dev.fingerprint)],
    )
    .await;
    hub.projects.connect(PROJECT, false).await.unwrap();
    let mcp = hub.projects.connect_mcp(PROJECT).await.unwrap();
    tokio::time::sleep(IDLE + Duration::from_secs(1)).await;
    assert_eq!(
        hub.projects.status_snapshot().await["clients"][0]["connected"],
        true
    );
    dev.run(&["daemon", "restart"], None);
    timeout(IDLE + HANDSHAKE + Duration::from_secs(2), async {
        while hub.projects.status_snapshot().await["clients"][0]["connected"] == true {
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
    })
    .await
    .unwrap();
    assert!(!mcp.closed.is_cancelled());
    assert_eq!(
        hub.projects.status_snapshot().await["clients"][0]["connected"],
        false
    );
    let response = hub
        .projects
        .call(PROJECT, "project_status", Map::new(), "mcp")
        .await
        .unwrap();
    assert_eq!(response["project"], "demo");
    assert_eq!(
        hub.projects.status_snapshot().await["clients"][0]["connected"],
        true
    );
    hub.projects.disconnect(PROJECT).await;
    assert!(mcp.closed.is_cancelled());
}

#[tokio::test]
#[ignore = "requires PAGACODE_BIN"]
async fn real_direct_tofu_credentials_and_revocation() {
    let dev = Development::start(None);
    let node = direct(dev.port);
    let hub = setup(node.clone(), &dev.token, None, vec![]).await;
    let (ui, mut rx) = attach(&hub).await;
    let (result, prompt) = tokio::join!(
        hub.projects.connect(PROJECT, true),
        review(&ui, &mut rx, false)
    );
    assert_eq!(prompt["fingerprint"], dev.fingerprint);
    assert_eq!(result.unwrap()["clients"][0]["connected"], true);
    ui.request(
        "sync.secrets",
        json!({"entries":{(node.secret_ref.clone()):"bad"}}),
    )
    .await
    .unwrap();
    assert_eq!(hub.projects.status_snapshot().await["clients"], json!([]));
    assert_eq!(
        hub.projects.connect(PROJECT, false).await.unwrap_err(),
        "unauthorized"
    );
    ui.request(
        "sync.secrets",
        json!({"entries":{(node.secret_ref.clone()):dev.token}}),
    )
    .await
    .unwrap();
    run_project(&hub).await;
    hub.projects.connect(PROJECT, false).await.unwrap();
    hub.state.write().await.known_hosts = Default::default();
    hub.projects.reconcile_hosts().await;
    assert_eq!(hub.projects.status_snapshot().await["clients"], json!([]));
    assert_eq!(
        hub.projects.connect(PROJECT, false).await.unwrap_err(),
        UNTRUSTED
    );
}

#[tokio::test]
#[ignore = "requires PAGACODE_BIN and PAGAGATEWAY_BIN"]
async fn real_page_forward() {
    let dev = Development::start(None);
    let relay = GoRelay::start(&[dev.port], true).await;
    let mut node = direct(dev.port);
    node.mode = CodeNodeMode::PageForward;
    node.gateway_id = Some("via".into());
    let hub = setup(
        node,
        &dev.token,
        Some(page_gateway(&relay.gateway)),
        vec![certificate("test/127.0.0.1", dev.port, &dev.fingerprint)],
    )
    .await;
    run_project(&hub).await;
    // This address is directly reachable. Rejecting it must never fall back to direct TCP.
    hub.state
        .write()
        .await
        .secrets
        .apply_updates([("sec-host-via".into(), Some("wrong".into()))].into());
    assert_eq!(
        hub.projects.connect(PROJECT, false).await.unwrap_err(),
        "page_unauthorized"
    );
}

#[tokio::test]
#[ignore = "requires PAGACODE_BIN"]
async fn real_ssh_jump_to_daemon() {
    let dev = Development::start(None);
    let (port, fp, mut requests, task) =
        crate::api::ssh::tests::gateway_server_for(dev.port, true, 43, "internal.test", 9443).await;
    let gw = SyncedHost {
        id: "via".into(),
        hostname: "127.0.0.1".into(),
        username: "ops".into(),
        port,
        is_gateway: true,
        gateway_type: "ssh".into(),
        service_type: "ssh".into(),
        ..Default::default()
    };
    let mut node = direct(9443);
    node.hostname = "internal.test".into();
    node.gateway_id = Some("via".into());
    let hub = setup(
        node,
        &dev.token,
        Some(gw),
        vec![
            SyncedKnownHost {
                protocol: "ssh".into(),
                hostname: "127.0.0.1".into(),
                port,
                key_type: "ssh-ed25519".into(),
                fingerprint: fp,
            },
            certificate("internal.test", 9443, &dev.fingerprint),
        ],
    )
    .await;
    run_project(&hub).await;
    assert_eq!(
        requests.recv().await.unwrap(),
        ("internal.test".into(), 9443)
    );
    timeout(Duration::from_secs(5), task)
        .await
        .expect("jump was not closed")
        .unwrap();
}
