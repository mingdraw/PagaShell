use std::fs::{self, File};
use std::io::{self, Read};
use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::{Duration, Instant};

use anyhow::{bail, Context, Result};
use serde::Serialize;
use sha2::{Digest, Sha256};

use crate::platform;
use crate::tun_device;

#[derive(Debug, Serialize)]
pub struct InstallationStatus {
    pub state: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub path: Option<String>,
}

pub fn inspect_installation() -> Result<InstallationStatus> {
    let root = platform::installation_root()?;
    let active = root.join("current");
    match fs::symlink_metadata(&active) {
        Err(err) if err.kind() == io::ErrorKind::NotFound => {
            return Ok(InstallationStatus {
                state: "notInstalled".to_string(),
                path: None,
            });
        }
        Err(err) => return Err(err.into()),
        Ok(_) => {}
    }
    platform::verify_installation_root(&root)?;
    platform::verify_installation_directory(&active)?;

    let exe = std::env::current_exe()?;
    let installed = active.join(platform::installed_helper_name());
    for file in platform::installation_files() {
        let target = active.join(file);
        match fs::symlink_metadata(&target) {
            Err(err) if err.kind() == io::ErrorKind::NotFound => {
                return Ok(InstallationStatus {
                    state: "updateRequired".to_string(),
                    path: None,
                });
            }
            Ok(meta) if !meta.file_type().is_file() => {
                return Ok(InstallationStatus {
                    state: "updateRequired".to_string(),
                    path: None,
                });
            }
            Err(err) => return Err(err.into()),
            Ok(_) => {}
        }
        platform::verify_installation_file(&target)?;
    }
    if !platform::installed_driver_matches(&active) {
        return Ok(InstallationStatus {
            state: "updateRequired".to_string(),
            path: None,
        });
    }
    let bundled_hash = installation_digest(&exe)?;
    let installed_hash = installation_digest(&installed)?;
    #[cfg(target_os = "macos")]
    let service_ready = crate::mac_service::installed()?;
    #[cfg(not(target_os = "macos"))]
    let service_ready = true;
    if bundled_hash != installed_hash || !service_ready {
        return Ok(InstallationStatus {
            state: "updateRequired".to_string(),
            path: None,
        });
    }
    Ok(InstallationStatus {
        state: "installed".to_string(),
        path: Some(installed.to_string_lossy().into_owned()),
    })
}

pub fn installation_digest(path: &Path) -> Result<[u8; 32]> {
    let mut file = File::open(path)?;
    let mut hasher = Sha256::new();
    let mut buf = [0u8; 16 * 1024];
    loop {
        let n = file.read(&mut buf)?;
        if n == 0 {
            break;
        }
        hasher.update(&buf[..n]);
    }
    let digest: [u8; 32] = hasher.finalize().into();
    Ok(digest)
}

pub fn change_installation(action: &str) -> Result<()> {
    if !platform::is_installation_administrator() {
        bail!("administrator authorization required");
    }
    let _lock = platform::lock_network()?;
    let root = platform::installation_root()?;
    let active = root.join("current");
    if action == "uninstall" {
        match fs::symlink_metadata(&root) {
            Err(err) if err.kind() == io::ErrorKind::NotFound => return Ok(()),
            Err(err) => return Err(err.into()),
            Ok(_) => {}
        }
        platform::verify_installation_root(&root)?;
        #[cfg(target_os = "macos")]
        let _usage = crate::mac_service::usage_lock(true)?;
        #[cfg(target_os = "macos")]
        {
            crate::mac_proxy::recover_exceptions(&_lock)?;
            crate::mac_service::unregister()?;
        }
        match fs::symlink_metadata(&active) {
            Ok(_) => platform::verify_installation_directory(&active)?,
            Err(err) if err.kind() == io::ErrorKind::NotFound => return Ok(()),
            Err(err) => return Err(err.into()),
        }
        // Only remove this application's copy. The OS driver can be shared.
        remove_installation_dir(&active)?;
        #[cfg(target_os = "macos")]
        crate::mac_service::cleanup(&root)?;
        return Ok(());
    }

    platform::ensure_installation_root(&root)?;
    #[cfg(target_os = "macos")]
    let _usage = crate::mac_service::usage_lock(true)?;
    #[cfg(target_os = "macos")]
    crate::mac_proxy::recover_exceptions(&_lock)?;
    let exe = std::env::current_exe()?;
    let exe_dir = exe
        .parent()
        .context("missing executable parent directory")?;
    let staged = platform::stage_installation(&root)?;
    let mut cleanup = StagedGuard(Some(staged.clone()));

    for asset in platform::installation_files() {
        copy_installation_file(&staged.join(asset), &exe_dir.join(asset))?;
    }
    #[cfg(target_os = "macos")]
    crate::mac_service::verify_staged(&staged)?;

    // A first proxy-only install on macOS must not open a utun device.
    // The built-in driver is checked when the adapter is actually requested.
    if action == "install" {
        run_probe_subprocess(&staged)?;
    }

    platform::finalize_staged_directory(&staged)?;
    activate_installation(&staged, &active)?;
    cleanup.disarm();
    Ok(())
}

struct StagedGuard(Option<PathBuf>);

impl StagedGuard {
    fn disarm(&mut self) {
        self.0 = None;
    }
}

impl Drop for StagedGuard {
    fn drop(&mut self) {
        if let Some(path) = self.0.take() {
            let _ = remove_installation_dir(&path);
        }
    }
}

fn run_probe_subprocess(staged: &Path) -> Result<()> {
    let mut cmd = Command::new(staged.join(platform::installed_helper_name()));
    cmd.arg("probe-installation")
        .current_dir(staged)
        .env_clear();
    for (k, v) in platform::installation_environment() {
        cmd.env(k, v);
    }
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        cmd.creation_flags(0x0800_0000);
    }
    let mut child = cmd
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::piped())
        .spawn()
        .context("failed to launch virtual adapter probe")?;

    let deadline = Instant::now() + Duration::from_secs(45);
    loop {
        if let Some(status) = child.try_wait()? {
            let output = child.wait_with_output()?;
            if !status.success() {
                let stderr = String::from_utf8_lossy(&output.stderr);
                let stdout = String::from_utf8_lossy(&output.stdout);
                bail!("virtual adapter probe failed: {status}: {stdout}{stderr}");
            }
            return Ok(());
        }
        if Instant::now() >= deadline {
            let _ = child.kill();
            let _ = child.wait();
            bail!("virtual adapter probe timed out");
        }
        std::thread::sleep(Duration::from_millis(50));
    }
}

pub fn probe_installation() -> Result<()> {
    if !platform::is_installation_administrator() {
        bail!("administrator authorization required");
    }
    let _driver = platform::verify_driver()?;
    let iface = platform::choose_interface("install")?;
    let device = tun_device::open_sync(&iface, 1500)?;
    drop(device);
    Ok(())
}

fn copy_installation_file(destination: &Path, source: &Path) -> Result<()> {
    let meta = fs::symlink_metadata(source).ok();
    if meta.is_none_or(|m| !m.file_type().is_file()) {
        let name = source
            .file_name()
            .map(|n| n.to_string_lossy().into_owned())
            .unwrap_or_default();
        bail!("missing or invalid adapter component {name}");
    }
    let mut input = File::open(source)?;
    let mut output = platform::create_installation_file(destination)?;
    io::copy(&mut input, &mut output)?;
    output.sync_all()?;
    Ok(())
}

fn is_retryable_fs_error(err: &io::Error) -> bool {
    if cfg!(windows) {
        err.kind() == io::ErrorKind::PermissionDenied || matches!(err.raw_os_error(), Some(5 | 32))
    } else {
        false
    }
}

fn rename_installation_dir(from: &Path, to: &Path) -> io::Result<()> {
    const MAX_ATTEMPTS: usize = 20;
    let mut attempt = 0;
    loop {
        match fs::rename(from, to) {
            Ok(()) => return Ok(()),
            Err(err) if is_retryable_fs_error(&err) && attempt + 1 < MAX_ATTEMPTS => {
                attempt += 1;
                std::thread::sleep(Duration::from_millis(100));
            }
            Err(err) => return Err(err),
        }
    }
}

fn remove_installation_dir(path: &Path) -> io::Result<()> {
    const MAX_ATTEMPTS: usize = 20;
    let mut attempt = 0;
    loop {
        match fs::remove_dir_all(path) {
            Ok(()) => return Ok(()),
            Err(err) if is_retryable_fs_error(&err) && attempt + 1 < MAX_ATTEMPTS => {
                attempt += 1;
                std::thread::sleep(Duration::from_millis(100));
            }
            Err(err) => return Err(err),
        }
    }
}

fn activate_installation(staged: &Path, active: &Path) -> Result<()> {
    let replace = match fs::symlink_metadata(active) {
        Err(err) if err.kind() == io::ErrorKind::NotFound => false,
        Err(err) => return Err(err.into()),
        Ok(_) => {
            platform::verify_installation_directory(active)?;
            true
        }
    };
    #[cfg(target_os = "macos")]
    let register = crate::mac_service::register;
    #[cfg(not(target_os = "macos"))]
    let register = || Ok(());
    let result = switch_directory(staged, active, replace, register);
    #[cfg(target_os = "macos")]
    if result.is_err() && replace {
        crate::mac_service::reload_previous();
    }
    result
}

fn switch_directory(
    staged: &Path,
    active: &Path,
    replace: bool,
    register: impl FnOnce() -> Result<()>,
) -> Result<()> {
    let mut backup = staged.as_os_str().to_os_string();
    backup.push("-previous");
    let backup = PathBuf::from(backup);
    if replace {
        rename_installation_dir(active, &backup)?;
    }
    if let Err(err) = rename_installation_dir(staged, active) {
        if replace {
            rename_installation_dir(&backup, active)?;
        }
        return Err(err.into());
    }
    if let Err(error) = register() {
        rename_installation_dir(active, staged)?;
        if replace {
            rename_installation_dir(&backup, active)?;
        }
        return Err(error);
    }
    if replace {
        let _ = remove_installation_dir(&backup);
    }
    Ok(())
}

#[cfg(all(test, target_os = "macos"))]
mod tests {
    use super::*;

    #[test]
    fn failed_registration_reverts_the_first_install_and_an_upgrade() {
        for replace in [false, true] {
            let root = tempfile::tempdir().unwrap();
            let active = root.path().join("current");
            let stage = root.path().join("stage");
            fs::create_dir(&stage).unwrap();
            fs::write(stage.join("helper"), "new").unwrap();
            if replace {
                fs::create_dir(&active).unwrap();
                fs::write(active.join("helper"), "old").unwrap();
            }
            assert!(switch_directory(&stage, &active, replace, || {
                assert_eq!(fs::read_to_string(active.join("helper"))?, "new");
                bail!("registration denied")
            })
            .is_err());
            assert_eq!(fs::read_to_string(stage.join("helper")).unwrap(), "new");
            assert_eq!(active.exists(), replace);
            if replace {
                assert_eq!(fs::read_to_string(active.join("helper")).unwrap(), "old");
            }
            switch_directory(&stage, &active, replace, || Ok(())).unwrap();
            assert_eq!(fs::read_to_string(active.join("helper")).unwrap(), "new");
            assert_eq!(root.path().read_dir().unwrap().count(), 1);
        }
    }
}
