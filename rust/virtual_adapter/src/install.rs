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
    if bundled_hash != installed_hash {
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
        match fs::symlink_metadata(&active) {
            Ok(_) => platform::verify_installation_directory(&active)?,
            Err(err) if err.kind() == io::ErrorKind::NotFound => return Ok(()),
            Err(err) => return Err(err.into()),
        }
        // Only remove this application's copy. The OS driver can be shared.
        fs::remove_dir_all(&active)?;
        return Ok(());
    }

    platform::ensure_installation_root(&root)?;
    let exe = std::env::current_exe()?;
    let exe_dir = exe
        .parent()
        .context("missing executable parent directory")?;
    let staged = platform::stage_installation(&root)?;
    let _cleanup = StagedGuard(Some(staged.clone()));

    for asset in platform::installation_files() {
        copy_installation_file(&staged.join(asset), &exe_dir.join(asset))?;
    }

    // Probe from the protected copy so Windows resolves its adjacent driver.
    run_probe_subprocess(&staged)?;

    platform::finalize_staged_directory(&staged)?;
    activate_installation(&staged, &active)?;
    Ok(())
}

struct StagedGuard(Option<PathBuf>);

impl Drop for StagedGuard {
    fn drop(&mut self) {
        if let Some(path) = self.0.take() {
            let _ = fs::remove_dir_all(path);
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

    let deadline = Instant::now() + Duration::from_secs(25);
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

fn activate_installation(staged: &Path, active: &Path) -> Result<()> {
    match fs::symlink_metadata(active) {
        Err(err) if err.kind() == io::ErrorKind::NotFound => {
            fs::rename(staged, active)?;
            return Ok(());
        }
        Err(err) => return Err(err.into()),
        Ok(_) => {}
    }
    platform::verify_installation_directory(active)?;
    let mut backup = staged.as_os_str().to_os_string();
    backup.push("-previous");
    let backup = PathBuf::from(backup);
    fs::rename(active, &backup)?;
    if let Err(err) = fs::rename(staged, active) {
        let _ = fs::rename(&backup, active);
        return Err(err.into());
    }
    let _ = fs::remove_dir_all(backup);
    Ok(())
}
