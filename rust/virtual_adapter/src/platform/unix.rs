use std::collections::HashMap;
use std::ffi::{CStr, CString};
use std::fs::{self, File, OpenOptions};
use std::io;
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr};
use std::os::fd::RawFd;
use std::os::unix::fs::{MetadataExt, OpenOptionsExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use anyhow::{bail, Result};

use super::NetInterface;

pub fn reset_signal_state() {
    // Elevated launchers (such as macOS authtrampoline/XPC) can exec this helper
    // with signals like SIGCHLD/SIGTERM masked or SIGCHLD set to SIG_IGN.
    // Restore default disposition for child/termination signals and clear the mask
    // before spawning any runtime threads (leaving SIGPIPE untouched).
    unsafe {
        let mut empty: libc::sigset_t = std::mem::zeroed();
        libc::sigemptyset(&mut empty);
        let _ = libc::pthread_sigmask(libc::SIG_SETMASK, &empty, std::ptr::null_mut());

        for sig in [libc::SIGCHLD, libc::SIGINT, libc::SIGTERM] {
            let mut act: libc::sigaction = std::mem::zeroed();
            act.sa_sigaction = libc::SIG_DFL;
            libc::sigemptyset(&mut act.sa_mask);
            let _ = libc::sigaction(sig, &act, std::ptr::null_mut());
        }
    }
}

pub struct NetworkLock {
    fd: RawFd,
}

impl Drop for NetworkLock {
    fn drop(&mut self) {
        unsafe {
            let _ = libc::flock(self.fd, libc::LOCK_UN);
            libc::close(self.fd);
        }
    }
}

pub fn lock_network() -> Result<NetworkLock> {
    if unsafe { libc::geteuid() } != 0 {
        bail!("TUN helper requires administrative privileges");
    }
    lock_network_at(Path::new("/var/run/pagashell-tun.lock"))
}

fn lock_network_at(path: &Path) -> Result<NetworkLock> {
    let c_path = CString::new(path.as_os_str().as_encoded_bytes())?;
    let fd = unsafe {
        libc::open(
            c_path.as_ptr(),
            libc::O_CREAT | libc::O_RDWR | libc::O_NOFOLLOW | libc::O_CLOEXEC,
            0o600,
        )
    };
    if fd < 0 {
        return Err(io::Error::last_os_error().into());
    }
    if unsafe { libc::flock(fd, libc::LOCK_EX | libc::LOCK_NB) } != 0 {
        let err = io::Error::last_os_error();
        unsafe {
            libc::close(fd);
        }
        return Err(err.into());
    }
    Ok(NetworkLock { fd })
}

pub struct DriverGuard;

impl Drop for DriverGuard {
    fn drop(&mut self) {}
}

pub fn verify_driver() -> Result<DriverGuard> {
    Ok(DriverGuard)
}

pub fn list_interfaces() -> Result<Vec<NetInterface>> {
    let mut addrs_ptr: *mut libc::ifaddrs = std::ptr::null_mut();
    if unsafe { libc::getifaddrs(&mut addrs_ptr) } != 0 {
        return Err(io::Error::last_os_error().into());
    }
    struct Guard(*mut libc::ifaddrs);
    impl Drop for Guard {
        fn drop(&mut self) {
            unsafe {
                libc::freeifaddrs(self.0);
            }
        }
    }
    let _guard = Guard(addrs_ptr);

    let mut by_name: HashMap<String, NetInterface> = HashMap::new();
    let mut cur = addrs_ptr;
    while !cur.is_null() {
        let ifa = unsafe { &*cur };
        cur = ifa.ifa_next;
        if ifa.ifa_name.is_null() {
            continue;
        }
        let name = unsafe { CStr::from_ptr(ifa.ifa_name) }
            .to_string_lossy()
            .into_owned();
        let index = unsafe { libc::if_nametoindex(ifa.ifa_name) };
        let flags = ifa.ifa_flags as i32;
        let up = (flags & libc::IFF_UP) != 0;
        let loopback = (flags & libc::IFF_LOOPBACK) != 0;

        let entry = by_name.entry(name.clone()).or_insert_with(|| NetInterface {
            name,
            index,
            up,
            loopback,
            addrs: Vec::new(),
        });
        entry.up |= up;
        entry.loopback |= loopback;
        if entry.index == 0 {
            entry.index = index;
        }

        if !ifa.ifa_addr.is_null() {
            let sa_family = unsafe { (*ifa.ifa_addr).sa_family as i32 };
            match sa_family {
                libc::AF_INET => {
                    let sin = unsafe { &*(ifa.ifa_addr as *const libc::sockaddr_in) };
                    let ip = Ipv4Addr::from(u32::from_be(sin.sin_addr.s_addr));
                    entry.addrs.push(IpAddr::V4(ip));
                }
                libc::AF_INET6 => {
                    let sin6 = unsafe { &*(ifa.ifa_addr as *const libc::sockaddr_in6) };
                    let ip = Ipv6Addr::from(sin6.sin6_addr.s6_addr);
                    entry.addrs.push(IpAddr::V6(ip));
                }
                _ => {}
            }
        }
    }
    Ok(by_name.into_values().collect())
}

pub async fn route_interfaces(
    addresses: &[String],
    limit: Duration,
) -> Result<HashMap<String, String>> {
    let deadline = Instant::now() + limit;
    let mut result = HashMap::with_capacity(addresses.len());
    for address in addresses {
        let Some(remaining) = deadline.checked_duration_since(Instant::now()) else {
            bail!("route lookup timed out");
        };
        if let Ok(iface) = super::route_interface(address, remaining).await {
            result.insert(address.clone(), iface);
        }
    }
    Ok(result)
}

pub fn installation_root() -> Result<PathBuf> {
    if cfg!(target_os = "macos") {
        Ok(PathBuf::from(
            "/Library/Application Support/PagaShell Virtual Adapter",
        ))
    } else {
        Ok(PathBuf::from("/usr/local/lib/pagashell-virtual-adapter"))
    }
}

pub fn installed_helper_name() -> &'static str {
    "pagashell-tun-helper"
}

pub fn installation_files() -> &'static [&'static str] {
    &["pagashell-tun-helper"]
}

pub fn is_installation_administrator() -> bool {
    unsafe { libc::geteuid() == 0 }
}

pub fn ensure_installation_root(dir: &Path) -> Result<()> {
    let parent = dir
        .parent()
        .ok_or_else(|| anyhow::anyhow!("missing parent directory"))?;
    verify_installation_root(parent)?;
    match fs::create_dir(dir) {
        Ok(()) => {}
        Err(err) if err.kind() == io::ErrorKind::AlreadyExists => {
            verify_installation_directory(dir)?;
        }
        Err(err) => return Err(err.into()),
    }
    fs::set_permissions(dir, fs::Permissions::from_mode(0o755))?;
    verify_installation_root(dir)
}

pub fn verify_installation_root(dir: &Path) -> Result<()> {
    let mut cur = dir;
    loop {
        verify_installation_directory(cur)?;
        match cur.parent() {
            Some(parent) if parent != cur => cur = parent,
            _ => return Ok(()),
        }
    }
}

pub fn verify_installation_directory(path: &Path) -> Result<()> {
    verify_unix_installation_path(path, true)
}

pub fn verify_installation_file(path: &Path) -> Result<()> {
    verify_unix_installation_path(path, false)
}

fn verify_unix_installation_path(path: &Path, directory: bool) -> Result<()> {
    let meta = fs::symlink_metadata(path)?;
    let kind_ok = if directory {
        meta.file_type().is_dir()
    } else {
        meta.file_type().is_file()
    };
    if meta.uid() != 0 || (meta.mode() & 0o022) != 0 || !kind_ok {
        bail!(
            "unsafe virtual adapter installation path {}",
            path.display()
        );
    }
    Ok(())
}

pub fn stage_installation(root: &Path) -> Result<PathBuf> {
    let dir = tempfile::Builder::new().prefix("stage-").tempdir_in(root)?;
    Ok(dir.keep())
}

pub fn create_installation_file(path: &Path) -> Result<File> {
    let file = OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o755)
        .open(path)?;
    Ok(file)
}

pub fn finalize_staged_directory(staged: &Path) -> Result<()> {
    fs::set_permissions(staged, fs::Permissions::from_mode(0o755))?;
    Ok(())
}

pub fn installed_driver_matches(_dir: &Path) -> bool {
    true
}

pub fn installation_environment() -> Vec<(&'static str, String)> {
    vec![
        ("PATH", "/usr/sbin:/usr/bin:/sbin:/bin".to_string()),
        ("LC_ALL", "C".to_string()),
    ]
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::process::{Command, Stdio};

    #[test]
    fn network_lock_sets_cloexec_and_unlocks_on_drop() {
        let dir = tempfile::tempdir().unwrap();
        let lock_path = dir.path().join("pagashell-tun.lock");

        let lock = lock_network_at(&lock_path).unwrap();
        let fd_flags = unsafe { libc::fcntl(lock.fd, libc::F_GETFD) };
        assert_ne!(fd_flags, -1);
        assert_ne!(
            fd_flags & libc::FD_CLOEXEC,
            0,
            "lock fd must set FD_CLOEXEC"
        );

        assert!(
            lock_network_at(&lock_path).is_err(),
            "second lock attempt should fail while lock is held"
        );

        let mut child = Command::new("/bin/sleep")
            .arg("5")
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .unwrap();

        // Dropping the lock while the child process is still running must release
        // the flock immediately because O_CLOEXEC closed it across exec and Drop calls LOCK_UN.
        drop(lock);
        let reacquired = lock_network_at(&lock_path);
        let _ = child.kill();
        let _ = child.wait();
        assert!(
            reacquired.is_ok(),
            "lock should be acquirable after Drop even while child spawned earlier is alive"
        );
    }
}
