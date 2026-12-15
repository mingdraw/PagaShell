//! One elevation, two independent lifetimes. The GUI can stop the adapter
//! before restoring the proxy, or turn either setting off while the other runs.
use std::ffi::{CStr, CString};
use std::os::unix::fs::{FileTypeExt, MetadataExt};
use std::path::Path;
use std::time::Duration;

use anyhow::{bail, ensure, Result};
use serde::Deserialize;
use tokio::io::{AsyncBufRead, AsyncWriteExt, BufReader};
use tokio::net::UnixStream;
use tokio::sync::{mpsc, oneshot, Notify};
use tokio::time::{sleep, timeout};
use tokio_util::sync::CancellationToken;

use crate::{is_valid_token, read_bounded_line, spawn_signal_watcher};

const IO_LIMIT: Duration = Duration::from_secs(5);

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct ProxyOptions {
    http_port: u16,
    https_port: u16,
    socks_port: u16,
    chain_existing: bool,
}

impl ProxyOptions {
    fn parse(line: &str) -> Result<Self> {
        let options: Self = serde_json::from_str(line)?;
        // CONNECT is required for TUN. Other protocols may be disabled or
        // share a listener, as in the proxy engine's collect_ports.
        ensure!(options.https_port != 0);
        Ok(options)
    }
}

unsafe extern "C" {
    fn pagashell_proxy_prepare(http: u16, https: u16, socks: u16, chain: u8) -> *mut libc::c_char;
    fn pagashell_proxy_apply(retry: u8) -> i32;
    fn pagashell_proxy_effective() -> i32;
    fn pagashell_proxy_restore() -> i32;
    fn pagashell_proxy_exceptions(path: *const libc::c_char, entries: *const libc::c_char) -> i32;
    fn pagashell_proxy_exceptions_effective(entries: *const libc::c_char) -> i32;
    fn pagashell_proxy_watch(callback: extern "C" fn()) -> i32;
}

static PROXY_CHANGE: Notify = Notify::const_new();

extern "C" fn proxy_changed() {
    PROXY_CHANGE.notify_one();
}

pub fn watch_proxy(tx: mpsc::Sender<crate::ControlCmd>, stop: CancellationToken) {
    // SAFETY: the callback and Notify both live for the process lifetime.
    if unsafe { pagashell_proxy_watch(proxy_changed) } != 0 {
        eprintln!("proxy changes cannot be observed");
        return;
    }
    tokio::spawn(async move {
        stop.run_until_cancelled(forward_changes(&PROXY_CHANGE, &tx))
            .await;
    });
}

async fn forward_changes(changes: &Notify, tx: &mpsc::Sender<crate::ControlCmd>) {
    // A single network change can publish IPv4, IPv6 and proxy settings in
    // separate notifications. Only act after a short quiet period. Stop trying
    // if another client keeps undoing our changes until a new burst starts.
    let mut burst = 0;
    let mut reset = tokio::time::Instant::now();
    loop {
        changes.notified().await;
        if tokio::time::Instant::now() >= reset {
            burst = 0;
        }
        while timeout(Duration::from_millis(400), changes.notified())
            .await
            .is_ok()
        {}
        reset = tokio::time::Instant::now() + Duration::from_secs(3);
        if burst == 4 {
            continue;
        }
        burst += 1;
        if tx.send(crate::ControlCmd::RefreshProxy).await.is_err() {
            return;
        }
    }
}

fn proxy_exceptions(plan: &crate::Plan) -> Vec<String> {
    if plan.global || !plan.standalone_rules {
        return Vec::new();
    }
    let mut entries = plan.exact.clone();
    for domain in &plan.suffix {
        entries.push(domain.clone());
        entries.push(format!("*.{domain}"));
    }
    for route in crate::prefixes(&plan.routes) {
        if route.prefix_len() == route.max_prefix_len() {
            entries.push(route.addr().to_string());
        } else {
            entries.push(route.to_string());
        }
    }
    entries
}

pub async fn sync_exceptions(plan: &crate::Plan) -> Result<()> {
    set_exceptions(&proxy_exceptions(plan)).await
}

pub async fn clear_exceptions() -> Result<()> {
    set_exceptions(&[]).await
}

// The exclusive network lock covers every writer, including recovery and
// uninstall. A single journal also survives the loss of the GUI's lease ID.
fn journal_path() -> Result<CString> {
    let root = crate::platform::installation_root()?;
    crate::platform::verify_installation_root(&root)?;
    let file = root.join("proxy-exceptions.json");
    if file.try_exists()? {
        crate::platform::verify_installation_file(&file)?;
    }
    Ok(CString::new(file.as_os_str().as_encoded_bytes())?)
}

// Called before taking an upstream snapshot or changing the installation.
// A competing helper must never cause a live session's exceptions to be removed.
pub fn recover_exceptions(_lock: &crate::NetworkLock) -> Result<()> {
    let file = journal_path()?;
    // SAFETY: the Swift bridge only borrows these two strings during the call.
    ensure!(unsafe { pagashell_proxy_exceptions(file.as_ptr(), c"[]".as_ptr()) } == 0);
    Ok(())
}

async fn set_exceptions(entries: &[String]) -> Result<()> {
    let file = journal_path()?;
    let json = CString::new(serde_json::to_vec(entries)?)?;
    for retry in 0..3 {
        // SAFETY: Swift only borrows these strings during each synchronous
        // call. The control loop owns the network lock across these attempts.
        match unsafe { pagashell_proxy_exceptions(file.as_ptr(), json.as_ptr()) } {
            0 => return Ok(()),
            2 => {
                for _ in 0..15 {
                    if unsafe { pagashell_proxy_exceptions_effective(json.as_ptr()) } == 1 {
                        return Ok(());
                    }
                    sleep(Duration::from_millis(100)).await;
                }
                break;
            }
            _ if retry < 2 => sleep(Duration::from_millis(100)).await,
            _ => break,
        }
    }
    bail!("proxy exceptions unavailable")
}

struct ProxyLease;
impl ProxyLease {
    fn prepare(&self, options: ProxyOptions) -> Result<String> {
        let Ok(lock) = crate::platform::lock_network() else {
            return Ok("proxy_conflict".to_owned());
        };
        if recover_exceptions(&lock).is_err() {
            return Ok("proxy_failed".to_owned());
        }
        // SAFETY: Swift returns a fresh strdup allocation, never a borrowed
        // reference to the snapshot. Only this control task calls the bridge.
        unsafe {
            let result = pagashell_proxy_prepare(
                options.http_port,
                options.https_port,
                options.socks_port,
                u8::from(options.chain_existing),
            );
            ensure!(!result.is_null());
            let response = CStr::from_ptr(result).to_str().map(str::to_owned);
            libc::free(result.cast());
            Ok(response?)
        }
    }

    async fn activate(&self) -> &'static str {
        // SAFETY: the control task serializes these calls with prepare and restore.
        apply_and_verify(
            |retry| unsafe { pagashell_proxy_apply(u8::from(retry)) },
            || unsafe { pagashell_proxy_effective() == 1 },
        )
        .await
    }

    fn restore(&self) -> bool {
        // SAFETY: serialized with activate, idempotent for unowned settings.
        unsafe { pagashell_proxy_restore() == 0 }
    }
}

async fn apply_and_verify(
    mut apply: impl FnMut(bool) -> i32,
    mut effective: impl FnMut() -> bool,
) -> &'static str {
    for retry in [false, true] {
        match apply(retry) {
            0 => {}
            2 => return "proxy_changed",
            _ => return "proxy_failed",
        }
        // configd publishes asynchronously. Require consecutive matches so a
        // brief change during utun/DNS setup is not mistaken for success.
        let mut matches = 0;
        for _ in 0..8 {
            sleep(Duration::from_millis(200)).await;
            matches = if effective() { matches + 1 } else { 0 };
            if matches >= 4 {
                return "applied";
            }
        }
    }
    "proxy_inactive"
}

impl Drop for ProxyLease {
    fn drop(&mut self) {
        // Covers an interrupted startup, a failed reply or a lost owner.
        if !self.restore() {
            std::thread::sleep(Duration::from_millis(200));
            self.restore();
        }
    }
}

async fn read_command(reader: &mut (impl AsyncBufRead + Unpin)) -> Result<String> {
    let mut line = String::new();
    ensure!(read_bounded_line(reader, &mut line, 1024).await?);
    Ok(line.trim_end().to_owned())
}

async fn serve<F: std::future::Future<Output = &'static str>>(
    stream: UnixStream,
    token: &str,
    start: oneshot::Sender<[String; 3]>,
    prepare: impl FnOnce(ProxyOptions) -> Result<String>,
    activate: impl FnOnce() -> F,
    mut restore: impl FnMut() -> bool,
) -> Result<()> {
    let (read, mut write) = stream.into_split();
    let mut reader = BufReader::new(read);
    timeout(IO_LIMIT, write.write_all(format!("{token}\n").as_bytes())).await??;
    let options = ProxyOptions::parse(&timeout(IO_LIMIT, read_command(&mut reader)).await??)?;
    let response = prepare(options)?;
    let mut start = response.starts_with('{').then_some((start, activate));
    let mut pending = None;
    timeout(
        IO_LIMIT,
        write.write_all(format!("{response}\n").as_bytes()),
    )
    .await??;
    loop {
        let line = read_command(&mut reader).await?;
        if line == "restore" {
            if restore() {
                timeout(IO_LIMIT, write.write_all(b"restored\n")).await??;
                return Ok(());
            }
            timeout(IO_LIMIT, write.write_all(b"restore-failed\n")).await??;
        } else if let Some(payload) = line.strip_prefix("tun ") {
            // Only the existing authenticated adapter protocol is accepted.
            let args: [String; 3] = serde_json::from_str(payload)?;
            ensure!(
                args[0].parse::<u16>()? != 0
                    && is_valid_token(&args[1])
                    && is_valid_token(&args[2])
            );
            let (tx, activate) = start
                .take()
                .ok_or_else(|| anyhow::anyhow!("unexpected tun"))?;
            ensure!(tx.send(args).is_ok());
            pending = Some(activate);
        } else if line == "apply" {
            // Sent only once, after the GUI has received ready on the TUN socket.
            let activate = pending
                .take()
                .ok_or_else(|| anyhow::anyhow!("unexpected apply"))?;
            let status = activate().await;
            timeout(IO_LIMIT, write.write_all(format!("{status}\n").as_bytes())).await??;
        } else {
            bail!("invalid network session command");
        }
    }
}

pub async fn run_combined(args: &[String]) -> Result<()> {
    ensure!(
        args.len() == 2
            && is_valid_token(&args[1])
            && crate::platform::is_installation_administrator()
    );
    // An owner-only temporary directory limits access to this one GUI session.
    let path = Path::new(&args[0]);
    ensure!(path.is_absolute());
    let dir = std::fs::symlink_metadata(
        path.parent()
            .ok_or_else(|| anyhow::anyhow!("invalid socket path"))?,
    )?;
    let socket = std::fs::symlink_metadata(path)?;
    ensure!(dir.is_dir() && dir.mode() & 0o077 == 0);
    ensure!(socket.file_type().is_socket() && socket.uid() == dir.uid());
    let stream = timeout(IO_LIMIT, UnixStream::connect(path)).await??;
    ensure!(stream.peer_cred()?.uid() == dir.uid());
    let signal = CancellationToken::new();
    spawn_signal_watcher(signal.clone());
    let (tx, rx) = oneshot::channel();
    let proxy = async {
        let lease = ProxyLease;
        tokio::select! {
            _ = signal.cancelled() => Ok(()),
            result = serve(stream, &args[1], tx, |options| lease.prepare(options), || lease.activate(), || lease.restore()) => result,
        }
    };
    let adapter = async {
        match rx.await {
            Ok(args) => crate::run(&args).await,
            Err(_) => Ok(()),
        }
    };
    let (proxy, adapter) = tokio::join!(proxy, adapter);
    proxy.and(adapter)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test(start_paused = true)]
    async fn proxy_changes_settle_before_refresh_and_do_not_fight_another_proxy() {
        use tokio::time::advance;
        let (tx, mut rx) = mpsc::channel(8);
        let changes = Notify::new();
        let events = async {
            for _ in 0..5 {
                changes.notify_one();
                sleep(Duration::from_millis(100)).await;
                assert!(rx.try_recv().is_err());
            }
            assert!(matches!(
                rx.recv().await,
                Some(crate::ControlCmd::RefreshProxy)
            ));
            for _ in 0..3 {
                changes.notify_one();
                assert!(matches!(
                    rx.recv().await,
                    Some(crate::ControlCmd::RefreshProxy)
                ));
            }
            changes.notify_one();
            sleep(Duration::from_secs(1)).await;
            assert!(rx.try_recv().is_err());
            advance(Duration::from_secs(4)).await;
            changes.notify_one();
            assert!(matches!(
                rx.recv().await,
                Some(crate::ControlCmd::RefreshProxy)
            ));
        };
        tokio::select! {
            _ = forward_changes(&changes, &tx) => panic!("unexpected early return"),
            _ = events => {}
            _ = sleep(Duration::from_secs(10)) => panic!("missing proxy notification"),
        }
    }

    #[test]
    fn bypass_is_scoped_to_current_rules_and_never_applies_to_combined_mode() {
        let mut plan = crate::Plan {
            id: "ab".repeat(24),
            port: 18080,
            standalone_rules: true,
            suffix: vec!["office.test".into()],
            routes: vec![
                "10.0.1.5/32".into(),
                "10.4.1.0/24".into(),
                "2001:db8::a/128".into(),
            ],
            ..Default::default()
        };
        plan.validate(false).unwrap();
        assert_eq!(
            proxy_exceptions(&plan),
            [
                "office.test",
                "*.office.test",
                "10.0.1.5",
                "10.4.1.0/24",
                "2001:db8::a"
            ]
        );
        plan.standalone_rules = false;
        assert!(proxy_exceptions(&plan).is_empty());
        plan.standalone_rules = true;
        plan.global = true;
        assert!(proxy_exceptions(&plan).is_empty());
        plan.global = false;
        plan.suffix.clear();
        plan.routes.clear();
        assert!(proxy_exceptions(&plan).is_empty());
    }

    const PORTS: &str =
        r#"{"httpPort":18080,"httpsPort":18080,"socksPort":1080,"chainExisting":true}"#;

    #[test]
    fn requires_connect_and_preserves_optional_listener_ports() {
        assert!(ProxyOptions::parse(PORTS).is_ok());
        assert!(ProxyOptions::parse(&PORTS.replacen("18080", "0", 1)).is_ok());
        assert!(ProxyOptions::parse(&PORTS.replacen("18080", "18081", 1)).is_ok());
        assert!(ProxyOptions::parse(&PORTS.replace("1080", "18080")).is_ok());
        for invalid in [
            PORTS.replace("18080", "0"),
            PORTS.replace(r#""httpsPort":18080"#, r#""httpsPort":0"#),
            PORTS.replace("1080", "65536"),
            PORTS.replace('}', r#","host":"other"}"#),
        ] {
            assert!(ProxyOptions::parse(&invalid).is_err());
        }
    }

    #[tokio::test]
    async fn one_session_accepts_one_adapter_and_retries_proxy_restore() {
        let (helper, gui) = UnixStream::pair().unwrap();
        let (tx, rx) = oneshot::channel();
        let mut attempts = 0;
        let applied = std::cell::Cell::new(false);
        let server = serve(
            helper,
            "test",
            tx,
            |options| {
                assert!(options.chain_existing);
                Ok("{}".into())
            },
            || async {
                applied.set(true);
                "applied"
            },
            || {
                attempts += 1;
                attempts == 2
            },
        );
        let client = async {
            let (read, mut write) = gui.into_split();
            let mut reader = BufReader::new(read);
            assert_eq!(read_command(&mut reader).await.unwrap(), "test");
            write
                .write_all(format!("{PORTS}\n").as_bytes())
                .await
                .unwrap();
            assert_eq!(read_command(&mut reader).await.unwrap(), "{}");
            let args = ["48123".to_owned(), "a".repeat(48), "b".repeat(48)];
            let start = format!("tun {}\n", serde_json::to_string(&args).unwrap());
            write.write_all(start.as_bytes()).await.unwrap();
            assert_eq!(rx.await.unwrap(), args);
            assert!(!applied.get());
            write.write_all(b"apply\n").await.unwrap();
            assert_eq!(read_command(&mut reader).await.unwrap(), "applied");
            assert!(applied.get());
            write.write_all(b"restore\n").await.unwrap();
            assert_eq!(read_command(&mut reader).await.unwrap(), "restore-failed");
            write.write_all(b"restore\n").await.unwrap();
            assert_eq!(read_command(&mut reader).await.unwrap(), "restored");
        };
        let (result, ()) = tokio::join!(server, client);
        result.unwrap();
        assert_eq!(attempts, 2);
    }

    #[tokio::test(start_paused = true)]
    async fn waits_for_stable_publication_and_retries_only_once() {
        let mut calls = vec![];
        let mut checks = 0;
        let result = apply_and_verify(
            |retry| {
                calls.push(retry);
                0
            },
            || {
                checks += 1;
                checks <= 2 || checks >= 10
            },
        )
        .await;
        assert_eq!(result, "applied");
        assert_eq!(calls, [false, true]);
        assert_eq!(checks, 13);
        calls.clear();
        let failed = apply_and_verify(
            |retry| {
                calls.push(retry);
                0
            },
            || false,
        )
        .await;
        assert_eq!(failed, "proxy_inactive");
        assert_eq!(calls, [false, true]);
        let changed = apply_and_verify(|retry| if retry { 2 } else { 0 }, || false).await;
        assert_eq!(changed, "proxy_changed");
    }
}
