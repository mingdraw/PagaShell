//! The service serializes proxy leases independently of the adapter lifetime.
use std::ffi::{CStr, CString};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex as StdMutex};
use std::time::Duration;

use anyhow::{bail, ensure, Result};
use serde::Deserialize;
use tokio::io::{AsyncBufRead, AsyncWriteExt, BufReader};
use tokio::net::UnixStream;
use tokio::sync::{mpsc, Notify};
use tokio::time::{sleep, timeout};
use tokio_util::sync::CancellationToken;

use crate::read_bounded_line;

const IO_LIMIT: Duration = Duration::from_secs(5);

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct ProxyOptions {
    http_port: u16,
    https_port: u16,
    socks_port: u16,
    chain_existing: bool,
    with_tun: bool,
}

impl ProxyOptions {
    pub fn validate(&self) -> Result<()> {
        // CONNECT is required for TUN, but a standalone proxy can be SOCKS-only.
        ensure!(self.http_port != 0 || self.https_port != 0 || self.socks_port != 0);
        ensure!(!self.with_tun || self.https_port != 0);
        Ok(())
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

static PROXY_NOTIFY: StdMutex<Option<Arc<Notify>>> = StdMutex::new(None);

extern "C" fn proxy_changed() {
    let target = PROXY_NOTIFY
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .clone();
    if let Some(notify) = target {
        notify.notify_one();
    }
}

fn install_proxy_notify() -> Arc<Notify> {
    let notify = Arc::new(Notify::new());
    *PROXY_NOTIFY
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner) = Some(notify.clone());
    notify
}

fn clear_proxy_notify(notify: &Arc<Notify>) {
    let mut slot = PROXY_NOTIFY
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner);
    if slot.as_ref().is_some_and(|cur| Arc::ptr_eq(cur, notify)) {
        *slot = None;
    }
}

pub fn watch_proxy(tx: mpsc::Sender<crate::ControlCmd>, stop: CancellationToken) {
    let notify = install_proxy_notify();
    // SAFETY: the callback and PROXY_NOTIFY both live for the process lifetime.
    if unsafe { pagashell_proxy_watch(proxy_changed) } != 0 {
        clear_proxy_notify(&notify);
        eprintln!("proxy changes cannot be observed");
        return;
    }
    tokio::spawn(async move {
        stop.run_until_cancelled(forward_changes(&notify, &tx))
            .await;
        clear_proxy_notify(&notify);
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
    #[cfg(test)]
    if let Some(result) = crate::route_tests::set_exceptions(entries) {
        return result;
    }
    let file = journal_path()?;
    let json = CString::new(serde_json::to_vec(entries)?)?;
    for retry in 0..3 {
        // SAFETY: Swift only borrows these strings during each synchronous
        // call. The control loop owns the network lock across these attempts.
        match proxy_call(|| unsafe { pagashell_proxy_exceptions(file.as_ptr(), json.as_ptr()) }) {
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
            // Preferences were committed but configd still advertises a
            // withdrawn exception. A second empty update cannot verify it.
            3 => break,
            _ if retry < 2 => sleep(Duration::from_millis(100)).await,
            _ => break,
        }
    }
    bail!("proxy exceptions unavailable")
}

struct ProxyLease {
    restored: AtomicBool,
}

// Keep synchronous preferences calls inside the lifetime of mac_service's
// PROXY lock. A detached spawn_blocking could restore a later session on abort.
fn proxy_call<T>(call: impl FnOnce() -> T) -> T {
    if tokio::runtime::Handle::try_current().is_ok_and(|h| {
        matches!(
            h.runtime_flavor(),
            tokio::runtime::RuntimeFlavor::MultiThread
        )
    }) {
        tokio::task::block_in_place(call)
    } else {
        call()
    }
}

impl ProxyLease {
    fn new() -> Self {
        Self {
            restored: AtomicBool::new(false),
        }
    }

    fn prepare(&self, options: ProxyOptions, adapter_active: bool) -> Result<String> {
        if !adapter_active {
            let Ok(lock) = crate::platform::lock_network() else {
                return Ok("proxy_conflict".to_owned());
            };
            if recover_exceptions(&lock).is_err() {
                return Ok("proxy_failed".to_owned());
            }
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
            |retry| proxy_call(|| unsafe { pagashell_proxy_apply(u8::from(retry)) }),
            || proxy_call(|| unsafe { pagashell_proxy_effective() == 1 }),
        )
        .await
    }

    fn restore(&self) -> bool {
        if self.restored.load(Ordering::Acquire) {
            return true;
        }
        // SAFETY: serialized with activate, idempotent for unowned settings.
        let ok = proxy_call(|| unsafe { pagashell_proxy_restore() == 0 });
        if ok {
            self.restored.store(true, Ordering::Release);
        }
        ok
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
        // Covers cancellation during startup, a failed reply and lost owners.
        if !self.restore() {
            proxy_call(|| std::thread::sleep(Duration::from_millis(200)));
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
    response: String,
    activate: impl FnOnce() -> F,
    mut restore: impl FnMut() -> bool,
) -> Result<()> {
    let (read, mut write) = stream.into_split();
    let mut reader = BufReader::new(read);
    let mut pending = response.starts_with('{').then_some(activate);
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
        } else if line == "apply" {
            // A combined startup waits for the independent TUN socket's ready.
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

pub async fn run_session(
    stream: UnixStream,
    options: ProxyOptions,
    adapter_active: bool,
    signal: CancellationToken,
) -> Result<()> {
    let lease = ProxyLease::new();
    let response = proxy_call(|| lease.prepare(options, adapter_active))?;
    tokio::select! {
        _ = signal.cancelled() => Ok(()),
        result = serve(stream, response, || lease.activate(), || lease.restore()) => result,
    }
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

    const PORTS: &str = r#"{"httpPort":18080,"httpsPort":18080,"socksPort":1080,"chainExisting":true,"withTun":true}"#;

    #[test]
    fn requires_connect_and_preserves_optional_listener_ports() {
        let valid = |line: &str| {
            serde_json::from_str::<ProxyOptions>(line).is_ok_and(|p| p.validate().is_ok())
        };
        assert!(valid(PORTS));
        assert!(valid(&PORTS.replacen("18080", "0", 1)));
        assert!(valid(&PORTS.replacen("18080", "18081", 1)));
        assert!(valid(&PORTS.replace("1080", "18080")));
        let standalone = PORTS.replace("true", "false");
        assert!(valid(&standalone.replace("18080", "0")));
        assert!(valid(
            &standalone.replace(r#""httpsPort":18080"#, r#""httpsPort":0"#)
        ));
        for invalid in [
            standalone.replace("18080", "0").replace("1080", "0"),
            PORTS.replace("18080", "0"),
            PORTS.replace(r#""httpsPort":18080"#, r#""httpsPort":0"#),
            PORTS.replace("1080", "65536"),
            PORTS.replace('}', r#","host":"other"}"#),
        ] {
            assert!(!valid(&invalid));
        }
    }

    #[tokio::test]
    async fn one_session_defers_apply_and_retries_proxy_restore() {
        let (helper, gui) = UnixStream::pair().unwrap();
        let mut attempts = 0;
        let applied = std::cell::Cell::new(false);
        let server = serve(
            helper,
            "{}".into(),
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
            assert_eq!(read_command(&mut reader).await.unwrap(), "{}");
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

    #[tokio::test]
    async fn proxy_notify_does_not_leak_permits_across_sessions() {
        let first = install_proxy_notify();
        clear_proxy_notify(&first);
        // Notification between sessions must not buffer a permit for the next session.
        proxy_changed();

        let second = install_proxy_notify();
        assert!(
            timeout(Duration::from_millis(20), second.notified())
                .await
                .is_err(),
            "stale notification leaked into new session"
        );

        proxy_changed();
        assert!(timeout(Duration::from_millis(20), second.notified())
            .await
            .is_ok());
        clear_proxy_notify(&second);
    }
}
