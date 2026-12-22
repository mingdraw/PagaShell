//! Runtime paths, single-instance locking, and per-user auth token storage for the daemon.
use std::{
    fmt::Write as _,
    fs::{self, OpenOptions},
    io::{self, Write as _},
    path::{Path, PathBuf},
};

use anyhow::{anyhow, Context, Result};
use sha2::{Digest, Sha256};

#[cfg(unix)]
use std::fs::File;
#[cfg(unix)]
use std::os::unix::fs::{MetadataExt, OpenOptionsExt, PermissionsExt};
#[cfg(unix)]
use std::os::unix::io::AsRawFd;

#[cfg(windows)]
use std::os::windows::io::{FromRawHandle, OwnedHandle};

#[cfg(unix)]
const UNIX_SUN_PATH_SAFE_LEN: usize = 100;

#[derive(Clone, Debug)]
pub(crate) struct DaemonPaths {
    pub runtime_dir: PathBuf,
    pub endpoint: String,
    pub token_file: PathBuf,
    #[cfg_attr(windows, allow(dead_code))]
    pub lock_file: PathBuf,
}

#[derive(Debug)]
pub(crate) enum LockError {
    AlreadyRunning,
    Other(anyhow::Error),
}

pub(crate) struct DaemonLock {
    #[cfg(unix)]
    _file: File,
    #[cfg(windows)]
    _mutex: OwnedHandle,
}

impl DaemonPaths {
    pub(crate) fn resolve() -> Result<Self> {
        let runtime_dir = resolve_runtime_dir()?;
        let endpoint = resolve_endpoint(&runtime_dir)?;
        let token_file = runtime_dir.join("daemon.token");
        let lock_file = runtime_dir.join("daemon.lock");
        Ok(Self {
            runtime_dir,
            endpoint,
            token_file,
            lock_file,
        })
    }

    pub(crate) fn ensure_secure_dir(&self) -> Result<()> {
        fs::create_dir_all(&self.runtime_dir).context("无法创建守护进程运行目录")?;
        #[cfg(unix)]
        {
            let meta = fs::symlink_metadata(&self.runtime_dir).context("无法校验守护进程目录")?;
            anyhow::ensure!(
                !meta.file_type().is_symlink(),
                "守护进程运行目录不能为符号链接"
            );
            anyhow::ensure!(meta.is_dir(), "守护进程运行路径必须为目录");
            let uid = unsafe { libc::geteuid() };
            anyhow::ensure!(meta.uid() == uid, "守护进程运行目录归属异常");
            fs::set_permissions(&self.runtime_dir, fs::Permissions::from_mode(0o700))
                .context("无法设置守护进程运行目录权限")?;
        }
        Ok(())
    }

    pub(crate) fn acquire_lock(&self) -> std::result::Result<DaemonLock, LockError> {
        if let Err(err) = self.ensure_secure_dir() {
            return Err(LockError::Other(err));
        }
        #[cfg(unix)]
        {
            acquire_unix_lock(&self.lock_file)
        }
        #[cfg(windows)]
        {
            acquire_windows_lock(&self.runtime_dir)
        }
    }

    pub(crate) fn write_auth_token(&self) -> Result<String> {
        self.ensure_secure_dir()?;
        let mut raw = [0u8; 32];
        getrandom::fill(&mut raw).map_err(|_| anyhow!("无法生成守护进程认证令牌"))?;
        let token = hex_encode(&raw);
        let pid = std::process::id();
        let tmp = self.runtime_dir.join(format!("daemon.token.tmp.{pid}"));
        let _ = fs::remove_file(&tmp);
        let write_result = (|| -> Result<()> {
            let mut opts = OpenOptions::new();
            opts.create_new(true).write(true);
            #[cfg(unix)]
            opts.mode(0o600);
            let mut file = opts.open(&tmp).context("无法创建守护进程令牌文件")?;
            file.write_all(token.as_bytes())
                .context("无法写入守护进程令牌")?;
            file.flush().context("无法刷盘守护进程令牌")?;
            #[cfg(unix)]
            fs::set_permissions(&tmp, fs::Permissions::from_mode(0o600))
                .context("无法设置守护进程令牌权限")?;
            fs::rename(&tmp, &self.token_file).context("无法提交守护进程令牌")?;
            Ok(())
        })();
        if write_result.is_err() {
            let _ = fs::remove_file(&tmp);
        }
        write_result?;
        Ok(token)
    }

    pub(crate) fn read_auth_token(&self) -> Result<String> {
        #[cfg(unix)]
        {
            let meta = fs::symlink_metadata(&self.token_file).context("守护进程令牌不存在")?;
            anyhow::ensure!(!meta.file_type().is_symlink(), "守护进程令牌不能为符号链接");
            let uid = unsafe { libc::geteuid() };
            anyhow::ensure!(meta.uid() == uid, "守护进程令牌归属异常");
        }
        let token = fs::read_to_string(&self.token_file).context("无法读取守护进程令牌")?;
        let trimmed = token.trim().to_owned();
        anyhow::ensure!(
            trimmed.len() == 64 && trimmed.bytes().all(|b| b.is_ascii_hexdigit()),
            "守护进程令牌格式无效"
        );
        Ok(trimmed)
    }

    pub(crate) fn cleanup_runtime_files(&self) {
        let _ = fs::remove_file(&self.token_file);
        #[cfg(unix)]
        let _ = fs::remove_file(&self.endpoint);
    }
}

// MCP clients often launch commands with a different temporary directory
// or a reduced environment. Keep the daemon location stable for this user.
#[cfg(target_os = "macos")]
fn macos_user_temp_dir() -> PathBuf {
    use std::{ffi::OsStr, os::unix::ffi::OsStrExt};

    let mut path = [0u8; libc::PATH_MAX as usize];
    // confstr includes the terminating NUL in its returned byte count.
    let len = unsafe {
        libc::confstr(
            libc::_CS_DARWIN_USER_TEMP_DIR,
            path.as_mut_ptr().cast(),
            path.len(),
        )
    };
    if len > 1 && len <= path.len() {
        return PathBuf::from(OsStr::from_bytes(&path[..len - 1]));
    }
    std::env::temp_dir()
}

fn resolve_runtime_dir() -> Result<PathBuf> {
    if let Some(custom) = std::env::var_os("PAGASHELL_DAEMON_DIR") {
        let path = PathBuf::from(custom);
        if !path.as_os_str().is_empty() {
            return Ok(path);
        }
    }
    #[cfg(target_os = "macos")]
    {
        let uid = unsafe { libc::geteuid() };
        let preferred = macos_user_temp_dir().join(format!("ps-{uid}"));
        let sock = preferred.join("d.sock");
        if sock.as_os_str().len() < UNIX_SUN_PATH_SAFE_LEN {
            return Ok(preferred);
        }
        Ok(PathBuf::from(format!("/tmp/ps-{uid}")))
    }
    #[cfg(target_os = "linux")]
    {
        let uid = unsafe { libc::geteuid() };
        let base = std::env::var_os("XDG_RUNTIME_DIR")
            .filter(|p| !p.is_empty())
            .map(PathBuf::from)
            .or_else(|| {
                let dir = PathBuf::from(format!("/run/user/{uid}"));
                let meta = fs::symlink_metadata(&dir).ok()?;
                (meta.is_dir() && meta.uid() == uid).then_some(dir)
            });
        if let Some(base) = base {
            let candidate = base.join("pagashell");
            if candidate.join("d.sock").as_os_str().len() < UNIX_SUN_PATH_SAFE_LEN {
                return Ok(candidate);
            }
        }
        Ok(PathBuf::from(format!("/tmp/ps-{uid}")))
    }
    #[cfg(target_os = "windows")]
    {
        let local = std::env::var_os("LOCALAPPDATA")
            .filter(|p| !p.is_empty())
            .map(PathBuf::from)
            .or_else(|| std::env::home_dir().map(|p| p.join("AppData").join("Local")));
        if let Some(base) = local {
            return Ok(base
                .join("io.github.zhongxuming")
                .join("PagaShell")
                .join("runtime"));
        }
        Ok(std::env::temp_dir().join("pagashell-runtime"))
    }
}

fn resolve_endpoint(runtime_dir: &Path) -> Result<String> {
    #[cfg(unix)]
    {
        let sock = runtime_dir.join("d.sock");
        let s = sock
            .to_str()
            .context("守护进程套接字路径包含非 UTF-8 字符")?
            .to_owned();
        anyhow::ensure!(
            s.len() < 104,
            "守护进程套接字路径过长（{} 字节），请缩短 PAGASHELL_DAEMON_DIR",
            s.len()
        );
        Ok(s)
    }
    #[cfg(windows)]
    {
        let hex16 = runtime_digest_hex16(runtime_dir);
        Ok(format!(r"\\.\pipe\pagashell.{hex16}.daemon"))
    }
}

#[allow(dead_code)]
pub(crate) fn runtime_digest_hex16(runtime_dir: &Path) -> String {
    let mut normalized = runtime_dir.to_string_lossy().replace('/', r"\");
    normalized.make_ascii_lowercase();
    let digest = Sha256::digest(normalized.as_bytes());
    hex_encode(&digest[..8])
}

fn hex_encode(bytes: &[u8]) -> String {
    let mut out = String::with_capacity(bytes.len() * 2);
    for b in bytes {
        let _ = write!(&mut out, "{b:02x}");
    }
    out
}

pub(crate) fn spawn_detached_self(arg: &str, label: &str) -> Result<()> {
    let exe = std::env::current_exe().with_context(|| format!("无法定位 {label}"))?;
    if exe.file_stem().is_some_and(|s| s == "flutter_tester") {
        anyhow::bail!("测试宿主无法启动独立进程: {label}");
    }
    let mut cmd = std::process::Command::new(exe);
    cmd.arg(arg)
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null());
    #[cfg(unix)]
    unsafe {
        use std::os::unix::process::CommandExt;
        cmd.pre_exec(|| {
            libc::setsid();
            Ok(())
        });
    }
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        const CREATE_NO_WINDOW: u32 = 0x0800_0000;
        const DETACHED_PROCESS: u32 = 0x0000_0008;
        cmd.creation_flags(CREATE_NO_WINDOW | DETACHED_PROCESS);
    }
    cmd.spawn().with_context(|| format!("无法启动 {label}"))?;
    Ok(())
}

#[cfg(unix)]
fn acquire_unix_lock(lock_file: &Path) -> std::result::Result<DaemonLock, LockError> {
    if let Ok(meta) = fs::symlink_metadata(lock_file) {
        if meta.file_type().is_symlink() {
            return Err(LockError::Other(anyhow!("守护进程锁文件不能为符号链接")));
        }
    }
    let file = OpenOptions::new()
        .create(true)
        .truncate(false)
        .read(true)
        .write(true)
        .mode(0o600)
        .open(lock_file)
        .map_err(|e| LockError::Other(anyhow::Error::new(e).context("无法打开守护进程锁文件")))?;
    let rc = unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) };
    if rc < 0 {
        let err = io::Error::last_os_error();
        if err
            .raw_os_error()
            .is_some_and(|code| code == libc::EWOULDBLOCK || code == libc::EAGAIN)
        {
            return Err(LockError::AlreadyRunning);
        }
        return Err(LockError::Other(
            anyhow::Error::new(err).context("无法锁定守护进程"),
        ));
    }
    Ok(DaemonLock { _file: file })
}

#[cfg(windows)]
fn acquire_windows_lock(runtime_dir: &Path) -> std::result::Result<DaemonLock, LockError> {
    use windows_sys::Win32::Foundation::{GetLastError, ERROR_ALREADY_EXISTS};
    use windows_sys::Win32::System::Threading::CreateMutexW;

    let name = format!(
        r"Local\PagaShell.Daemon.{}",
        runtime_digest_hex16(runtime_dir)
    );
    let wide: Vec<u16> = name.encode_utf16().chain(std::iter::once(0)).collect();
    let handle = unsafe { CreateMutexW(std::ptr::null(), 0, wide.as_ptr()) };
    if handle.is_null() {
        return Err(LockError::Other(
            anyhow::Error::new(io::Error::last_os_error()).context("无法创建守护进程互斥锁"),
        ));
    }
    let owned = unsafe { OwnedHandle::from_raw_handle(handle) };
    if unsafe { GetLastError() } == ERROR_ALREADY_EXISTS {
        return Err(LockError::AlreadyRunning);
    }
    Ok(DaemonLock { _mutex: owned })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[cfg(target_os = "macos")]
    #[test]
    fn mcp_and_desktop_share_the_user_runtime_with_different_tmpdirs() {
        const EXPECTED: &str = "PAGASHELL_TEST_EXPECTED_RUNTIME";
        if let Some(expected) = std::env::var_os(EXPECTED) {
            assert_eq!(resolve_runtime_dir().unwrap(), PathBuf::from(expected));
            return;
        }
        if std::env::var_os("PAGASHELL_DAEMON_DIR").is_some() {
            return; // An explicit isolated runtime always takes precedence.
        }
        // Exercise the real OS directory lookup in a fresh process without
        // changing the environment of other tests or connecting to the daemon.
        let tmp = tempfile::tempdir().unwrap();
        let result = std::process::Command::new(std::env::current_exe().unwrap())
            .args(["--exact", "daemon::paths::tests::mcp_and_desktop_share_the_user_runtime_with_different_tmpdirs"])
            .env_clear()
            .env("TMPDIR", tmp.path())
            .env(EXPECTED, resolve_runtime_dir().unwrap())
            .output().unwrap();
        assert!(
            result.status.success(),
            "{}",
            String::from_utf8_lossy(&result.stdout)
        );
    }

    #[test]
    fn custom_daemon_dir_isolates_paths_and_tokens() {
        let temp = tempfile::tempdir().unwrap();
        let dir = temp.path().join("rt");
        let paths = DaemonPaths {
            runtime_dir: dir.clone(),
            endpoint: dir.join("d.sock").to_string_lossy().into_owned(),
            token_file: dir.join("daemon.token"),
            lock_file: dir.join("daemon.lock"),
        };
        let _lock = paths.acquire_lock().expect("first lock should succeed");
        assert!(matches!(
            paths.acquire_lock(),
            Err(LockError::AlreadyRunning)
        ));

        let token = paths.write_auth_token().unwrap();
        assert_eq!(token.len(), 64);
        assert_eq!(paths.read_auth_token().unwrap(), token);

        #[cfg(unix)]
        {
            let dir_mode = fs::metadata(&paths.runtime_dir)
                .unwrap()
                .permissions()
                .mode()
                & 0o777;
            let token_mode = fs::metadata(&paths.token_file)
                .unwrap()
                .permissions()
                .mode()
                & 0o777;
            assert_eq!(dir_mode, 0o700);
            assert_eq!(token_mode, 0o600);
        }

        paths.cleanup_runtime_files();
        assert!(!paths.token_file.exists());
    }
}
