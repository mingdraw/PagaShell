//! The GUI connects directly to a launchd-owned socket. Only installation and
//! removal run launchctl. No command, executable path or environment comes from IPC.
use std::ffi::{CStr, CString};
use std::fs::{self, File, OpenOptions};
use std::io::{self, Write};
use std::os::fd::{AsRawFd, FromRawFd};
use std::os::unix::fs::{FileTypeExt, MetadataExt, OpenOptionsExt, PermissionsExt};
use std::path::Path;
use std::process::Command;
use std::time::Duration;

use anyhow::{ensure, Context, Result};
use serde::Deserialize;
use tokio::io::{AsyncWriteExt, BufReader};
use tokio::net::{UnixListener, UnixStream};
use tokio::sync::Mutex;
use tokio::task::JoinSet;
use tokio::time::{sleep, timeout};
use tokio_util::sync::CancellationToken;

use crate::{mac_proxy, platform, read_bounded_line};

const PLIST: &str = "/Library/LaunchDaemons/io.github.zhongxuming.pagashell.network.plist";
const JOB: &str = "system/io.github.zhongxuming.pagashell.network";
const TIMEOUT: Duration = Duration::from_secs(5);

unsafe extern "C" {
    fn pagashell_staged_matches(path: *const libc::c_char) -> i32;
    fn pagashell_client_hash(path: *const libc::c_char, verify: u8) -> *mut libc::c_char;
    fn pagashell_client_allowed(fd: i32, hash: *const libc::c_char) -> i32;
    fn launch_activate_socket(
        name: *const libc::c_char,
        fds: *mut *mut i32,
        count: *mut usize,
    ) -> i32;
}

pub fn verify_staged(staged: &Path) -> Result<()> {
    let target = staged.join(platform::installed_helper_name());
    let path = CString::new(target.as_os_str().as_encoded_bytes())?;
    // SAFETY: the path points to the staged, root-owned copy during this call.
    ensure!(
        unsafe { pagashell_staged_matches(path.as_ptr()) } == 1,
        "invalid staged helper"
    );
    Ok(())
}

fn valid_hash(hash: &str) -> bool {
    hash.len() == 40 && hash.bytes().all(|b| b.is_ascii_hexdigit())
}

fn console_uid() -> Result<u32> {
    let uid = fs::metadata("/dev/console")?.uid();
    ensure!(uid != 0, "no console user");
    Ok(uid)
}

fn manifest(uid: u32, hash: &str) -> Result<String> {
    ensure!(uid != 0 && valid_hash(hash));
    Ok(include_str!("mac_network.plist.in")
        .replace("@UID@", &uid.to_string())
        .replace("@CDHASH@", hash))
}

fn bundled_manifest(verify: bool) -> Result<String> {
    let exe = std::env::current_exe()?;
    ensure!(exe.ends_with("Contents/Helpers/pagashell-tun-helper"));
    let app = exe.ancestors().nth(3).context("missing GUI bundle")?;
    let path = CString::new(app.as_os_str().as_encoded_bytes())?;
    // SAFETY: Swift only borrows path and returns a new strdup allocation.
    let hash = unsafe {
        let raw = pagashell_client_hash(path.as_ptr(), u8::from(verify));
        ensure!(!raw.is_null(), "cannot verify PagaShell");
        let text = CStr::from_ptr(raw).to_owned();
        libc::free(raw.cast());
        text
    };
    manifest(console_uid()?, hash.to_str()?)
}

pub fn installed() -> Result<bool> {
    let file = Path::new(PLIST);
    if !file.try_exists()? {
        return Ok(false);
    }
    platform::verify_installation_file(file)?;
    Ok(fs::read_to_string(file)? == bundled_manifest(false)?)
}

// The TUN lock also protects its recovery journal. Use a separate shared
// installation lock so an active proxy-only lease blocks removal as well.
pub struct UsageLock(File);

impl Drop for UsageLock {
    fn drop(&mut self) {
        // A concurrent child process can temporarily inherit the open file
        // description between fork and exec. Release our lease explicitly.
        let _ = self.0.unlock();
    }
}

pub fn usage_lock(exclusive: bool) -> Result<UsageLock> {
    let root = platform::installation_root()?;
    platform::verify_installation_root(&root)?;
    lock_in(&root, exclusive)
}

fn lock_in(root: &Path, exclusive: bool) -> Result<UsageLock> {
    let file = OpenOptions::new()
        .create(true)
        .truncate(false)
        .read(true)
        .write(true)
        .mode(0o600)
        .custom_flags(libc::O_NOFOLLOW)
        .open(root.join("network.lock"))?;
    if exclusive {
        file.try_lock()?;
    } else {
        file.try_lock_shared()?;
    }
    Ok(UsageLock(file))
}

fn launchctl(args: &[&str]) -> Result<bool> {
    Ok(Command::new("/bin/launchctl")
        .env_clear()
        .args(args)
        .output()?
        .status
        .success())
}

fn unload() -> Result<()> {
    if launchctl(&["print", JOB])? {
        ensure!(
            launchctl(&["bootout", JOB])?,
            "cannot unload network helper"
        );
    }
    Ok(())
}

fn publish(text: &str) -> Result<()> {
    let file = Path::new(PLIST);
    let dir = file.parent().unwrap();
    platform::verify_installation_root(dir)?;
    let mut pending = tempfile::NamedTempFile::new_in(dir)?;
    pending.write_all(text.as_bytes())?;
    pending
        .as_file()
        .set_permissions(fs::Permissions::from_mode(0o644))?;
    pending.as_file().sync_all()?;
    pending.persist(file)?;
    Ok(())
}

/// Called while the previous helper directory can still be rolled back.
pub fn register() -> Result<()> {
    let text = bundled_manifest(true)?;
    let previous = if Path::new(PLIST).try_exists()? {
        platform::verify_installation_file(Path::new(PLIST))?;
        Some(fs::read_to_string(PLIST)?)
    } else {
        None
    };
    unload()?;
    let result = (|| {
        publish(&text)?;
        ensure!(
            launchctl(&["bootstrap", "system", PLIST])?,
            "cannot register network helper"
        );
        Ok(())
    })();
    if result.is_err() {
        if let Some(previous) = previous {
            publish(&previous)?;
        } else if Path::new(PLIST).try_exists()? {
            fs::remove_file(PLIST)?;
        }
    }
    result
}

pub fn reload_previous() {
    if Path::new(PLIST).is_file() {
        let _ = launchctl(&["bootstrap", "system", PLIST]);
    }
}

pub fn unregister() -> Result<()> {
    let file = Path::new(PLIST);
    platform::verify_installation_root(file.parent().unwrap())?;
    unload()?;
    if file.try_exists()? {
        platform::verify_installation_file(file)?;
        fs::remove_file(file)?;
    }
    Ok(())
}

/// bootout releases the listener but can leave the socket node behind. The
/// caller still owns both the install lock and the exclusive network lock.
pub fn cleanup(root: &Path) -> Result<()> {
    let socket = root.join("network.sock");
    match fs::symlink_metadata(&socket) {
        Ok(meta) if meta.file_type().is_socket() => fs::remove_file(socket)?,
        Err(error) if error.kind() != io::ErrorKind::NotFound => return Err(error.into()),
        _ => {}
    }
    fs::remove_file(root.join("network.lock"))?;
    match fs::remove_dir(root) {
        Ok(()) => Ok(()),
        Err(error) if error.kind() == io::ErrorKind::DirectoryNotEmpty => Ok(()),
        Err(error) => Err(error.into()),
    }
}

fn activate_socket() -> Result<UnixListener> {
    let mut fds = std::ptr::null_mut();
    let mut count = 0;
    // SAFETY: launchd returns an allocated array of owned descriptors. Take
    // ownership of all of them before freeing the array, even on a bad count.
    let mut sockets = unsafe {
        let status = launch_activate_socket(c"Network".as_ptr(), &mut fds, &mut count);
        if status != 0 {
            return Err(io::Error::from_raw_os_error(status).into());
        }
        ensure!(!fds.is_null());
        let sockets = std::slice::from_raw_parts(fds, count)
            .iter()
            .map(|&fd| std::os::unix::net::UnixListener::from_raw_fd(fd))
            .collect::<Vec<_>>();
        libc::free(fds.cast());
        sockets
    };
    ensure!(sockets.len() == 1);
    let socket = sockets.pop().unwrap();
    socket.set_nonblocking(true)?;
    Ok(UnixListener::from_std(socket)?)
}

#[derive(Deserialize)]
#[serde(rename_all = "lowercase")]
enum Request {
    Proxy(mac_proxy::ProxyOptions),
    Tun([String; 2]),
}

async fn request(stream: UnixStream) -> Result<(UnixStream, Request)> {
    let mut reader = BufReader::new(stream);
    let mut line = String::new();
    ensure!(read_bounded_line(&mut reader, &mut line, 1024).await?);
    ensure!(reader.buffer().is_empty());
    let action: Request = serde_json::from_str(&line)?;
    match &action {
        Request::Proxy(options) => options.validate()?,
        Request::Tun(tokens) => ensure!(tokens.iter().all(|value| crate::is_valid_token(value))),
    }
    Ok((reader.into_inner(), action))
}

static PROXY: Mutex<()> = Mutex::const_new(());
static ADAPTER: Mutex<()> = Mutex::const_new(());

async fn handle(stream: UnixStream, stop: CancellationToken) -> Result<()> {
    let _usage = usage_lock(false)?;
    let (mut stream, action) = timeout(TIMEOUT, request(stream)).await??;
    match action {
        Request::Proxy(options) => {
            let Ok(_proxy) = timeout(Duration::from_millis(500), PROXY.lock()).await else {
                stream.write_all(b"proxy_conflict\n").await?;
                return Ok(());
            };
            // During a hot toggle the active adapter already owns the network
            // lock and has withdrawn its temporary exceptions. Do not replay
            // its recovery journal as if it were a crashed adapter.
            let adapter_active = ADAPTER.try_lock().is_err();
            mac_proxy::run_session(stream, options, adapter_active, stop).await
        }
        Request::Tun([worker, app]) => {
            // The prior session may still be undoing routes after a lost socket.
            let _adapter = timeout(Duration::from_secs(12), ADAPTER.lock()).await?;
            crate::run_connection(stream, &worker, &app, stop).await
        }
    }
}

pub async fn run(args: &[String]) -> Result<()> {
    ensure!(platform::is_installation_administrator() && args.len() == 2);
    let uid: u32 = args[0].parse()?;
    ensure!(uid != 0 && valid_hash(&args[1]));
    let hash = CString::new(args[1].as_bytes())?;
    let listener = activate_socket()?;
    let signal = CancellationToken::new();
    crate::spawn_signal_watcher(signal.clone());
    let mut tasks = JoinSet::new();
    loop {
        tokio::select! {
            biased;
            _ = signal.cancelled() => break,
            _ = tasks.join_next(), if !tasks.is_empty() => {},
            incoming = listener.accept(), if tasks.len() < 8 => {
                let Ok((stream, _)) = incoming else {
                    // A transient accept failure must not abort live leases.
                    sleep(Duration::from_millis(200)).await;
                    continue;
                };
                if !stream.peer_cred().is_ok_and(|peer| peer.uid() == uid) || console_uid().ok() != Some(uid) {
                    continue;
                }
                // SAFETY: both the connected descriptor and hash stay live for
                // the synchronous code-signature check, before reading any data.
                if unsafe { pagashell_client_allowed(stream.as_raw_fd(), hash.as_ptr()) } != 1 {
                    continue;
                }
                tasks.spawn(handle(stream, signal.child_token()));
            }
            // launchd retains the socket across idle process exits.
            _ = sleep(Duration::from_secs(30)), if tasks.is_empty() => break,
        }
    }
    while tasks.join_next().await.is_some() {}
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn service_is_on_demand_and_bound_to_one_user_and_one_signed_app() {
        let digest = "ab".repeat(20);
        assert!(manifest(0, &digest).is_err());
        assert!(manifest(501, "abcd").is_err());
        assert!(manifest(501, &"<".repeat(40)).is_err());
        let xml = manifest(501, &digest).unwrap();
        let mut plist = tempfile::NamedTempFile::new().unwrap();
        plist.write_all(xml.as_bytes()).unwrap();
        let output = Command::new("/usr/bin/plutil")
            .args(["-convert", "json", "-o", "-"])
            .arg(plist.path())
            .output()
            .unwrap();
        assert!(output.status.success());
        let job: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
        assert_eq!(job["Label"], JOB.strip_prefix("system/").unwrap());
        assert!(job.get("RunAtLoad").is_none() && job.get("KeepAlive").is_none());
        let root = platform::installation_root().unwrap();
        assert_eq!(
            job["ProgramArguments"],
            serde_json::json!([
                root.join("current").join(platform::installed_helper_name()),
                "mac-service",
                "501",
                digest
            ])
        );
        let endpoint = &job["Sockets"]["Network"];
        assert_eq!(
            endpoint["SockPathName"],
            root.join("network.sock").to_str().unwrap()
        );
        assert_eq!(endpoint["SockPathOwner"], 501);
        assert_eq!(endpoint["SockPathMode"], 0o600);
    }

    #[test]
    fn only_the_running_installer_can_be_staged() {
        let stage = tempfile::tempdir().unwrap();
        let path = stage.path().join(platform::installed_helper_name());
        fs::copy(std::env::current_exe().unwrap(), &path).unwrap();
        verify_staged(stage.path()).unwrap();
        fs::copy("/usr/bin/true", path).unwrap();
        assert!(verify_staged(stage.path()).is_err());
    }

    #[test]
    fn live_proxy_or_adapter_blocks_updates_and_uninstalls() {
        let root = tempfile::tempdir().unwrap();
        let proxy = lock_in(root.path(), false).unwrap();
        let adapter = lock_in(root.path(), false).unwrap();
        assert!(lock_in(root.path(), true).is_err());
        drop(adapter);
        assert!(lock_in(root.path(), true).is_err());
        drop(proxy);
        let update = lock_in(root.path(), true).unwrap();
        assert!(lock_in(root.path(), false).is_err());
        drop(update);
        assert!(lock_in(root.path(), false).is_ok());
    }

    #[test]
    fn uninstall_removes_stale_socket_but_preserves_unrelated_files() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().join("helper");
        fs::create_dir(&root).unwrap();
        let path = root.join("network.sock");
        let keep = root.join("other");
        fs::write(&keep, "data").unwrap();
        drop(std::os::unix::net::UnixListener::bind(&path).unwrap());
        let usage = lock_in(&root, true).unwrap();
        cleanup(&root).unwrap();
        drop(usage);
        assert!(!path.exists() && !root.join("network.lock").exists());
        assert_eq!(fs::read(&keep).unwrap(), b"data");
        fs::remove_file(keep).unwrap();
        let _usage = lock_in(&root, true).unwrap();
        cleanup(&root).unwrap();
        assert!(!root.exists());
    }

    #[tokio::test]
    async fn only_bounded_proxy_or_tun_requests_are_accepted() {
        async fn accepts(line: &str) -> bool {
            let (mut gui, helper) = UnixStream::pair().unwrap();
            gui.write_all(format!("{line}\n").as_bytes()).await.unwrap();
            request(helper).await.is_ok()
        }
        let proxy = r#"{"proxy":{"httpPort":0,"httpsPort":0,"socksPort":1080,"chainExisting":true,"withTun":false}}"#;
        assert!(accepts(proxy).await);
        assert!(
            accepts(&serde_json::json!({"tun": ["a".repeat(48), "b".repeat(48)]}).to_string())
                .await
        );
        for bad in [
            r#"{"install":true}"#.into(),
            r#"{"tun":["bad","tokens"]}"#.into(),
            proxy.replace("1080", "0"),
            proxy.replace("1080", "65536"),
            proxy.replace("1080", r#"1080,"host":"other.example""#),
            format!("{proxy}\napply"),
            "x".repeat(1024),
        ] {
            assert!(!accepts(&bad).await);
        }
    }
}
