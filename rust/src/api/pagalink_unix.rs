use std::{
    fs, io,
    os::unix::fs::{FileTypeExt, MetadataExt},
    path::{Path, PathBuf},
};
use tokio::net::UnixStream;

fn uid() -> u32 {
    // SAFETY: geteuid has no preconditions.
    unsafe { libc::geteuid() }
}

fn directory() -> PathBuf {
    PathBuf::from(format!("/tmp/pagalink-ssh-{}", uid()))
}

fn check_directory(dir: &Path) -> io::Result<()> {
    let meta = fs::symlink_metadata(dir)?;
    if !meta.is_dir() || meta.uid() != uid() || meta.mode() & 0o077 != 0 {
        return Err(io::ErrorKind::PermissionDenied.into());
    }
    Ok(())
}

#[cfg(target_os = "macos")]
fn image(pid: i32) -> io::Result<PathBuf> {
    use std::{ffi::OsStr, os::unix::ffi::OsStrExt};
    let mut buf = [0u8; libc::PROC_PIDPATHINFO_MAXSIZE as usize];
    // SAFETY: the fixed buffer remains valid for its exact byte length.
    let n = unsafe { libc::proc_pidpath(pid, buf.as_mut_ptr().cast(), buf.len() as u32) };
    if n <= 0 || n as usize >= buf.len() {
        return Err(io::ErrorKind::PermissionDenied.into());
    }
    Ok(PathBuf::from(OsStr::from_bytes(&buf[..n as usize])))
}

#[cfg(target_os = "linux")]
fn image(pid: i32) -> io::Result<PathBuf> {
    fs::read_link(format!("/proc/{pid}/exe"))
}

fn verify(stream: &UnixStream, #[cfg(test)] fixture: Option<u32>) -> io::Result<()> {
    let denied = io::ErrorKind::PermissionDenied;
    let cred = stream.peer_cred()?;
    let pid = cred.pid().filter(|pid| *pid > 0).ok_or(denied)?;
    if cred.uid() != uid() {
        return Err(denied.into());
    }
    #[cfg(test)]
    if let Some(expected) = fixture {
        return if expected == pid as u32 {
            Ok(())
        } else {
            Err(denied.into())
        };
    }
    let path = image(pid)?;
    let name = path.file_name().and_then(|v| v.to_str()).ok_or(denied)?;
    let meta = fs::symlink_metadata(&path)?;
    if !(name.eq_ignore_ascii_case("PagaLink") || name == "pagalink-desktop")
        || !meta.is_file()
        || meta.mode() & 0o002 != 0
        || (meta.uid() != 0 && meta.uid() != uid())
    {
        return Err(denied.into());
    }
    Ok(())
}

pub(super) type Stream = UnixStream;

#[cfg(test)]
tokio::task_local! {
    pub(in crate::api::ssh) static FIXTURE: (PathBuf, u32);
}

// A killed desktop can leave a socket inode behind. Only an unlocked,
// private server lock establishes that no PagaLink listener owns it. Do
// not remove its files, and never infer absence from a bad peer or timeout.
fn abandoned(dir: &Path) -> bool {
    use std::os::unix::fs::OpenOptionsExt;
    let Ok(lock) = fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(dir.join("v1.lock"))
    else {
        return false;
    };
    lock.metadata()
        .is_ok_and(|m| m.is_file() && m.uid() == uid() && m.mode() & 0o077 == 0)
        && lock.try_lock_shared().is_ok()
}

pub(super) async fn connect() -> io::Result<Option<Stream>> {
    #[cfg(test)]
    let fixture = FIXTURE.try_with(Clone::clone).ok();
    #[cfg(test)]
    let dir = fixture
        .as_ref()
        .map(|pair| pair.0.clone())
        .unwrap_or_else(directory);
    #[cfg(not(test))]
    let dir = directory();

    match check_directory(&dir) {
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(None),
        result => result?,
    }
    let path = dir.join("v1.sock");
    match fs::symlink_metadata(&path) {
        Err(e) if e.kind() == io::ErrorKind::NotFound => {
            // If the listener still owns its lock, a socket disappearing
            // during startup or shutdown is not permission to use local DNS.
            if !abandoned(&dir) {
                return Err(io::ErrorKind::NotConnected.into());
            }
            return Ok(None);
        }
        Ok(m) if m.file_type().is_socket() && m.uid() == uid() => {}
        Err(e) => return Err(e),
        _ => return Err(io::ErrorKind::PermissionDenied.into()),
    }
    let stream = match UnixStream::connect(path).await {
        Err(e)
            if matches!(
                e.kind(),
                io::ErrorKind::ConnectionRefused | io::ErrorKind::NotFound
            ) && abandoned(&dir) =>
        {
            return Ok(None)
        }
        other => other?,
    };
    verify(
        &stream,
        #[cfg(test)]
        fixture.map(|pair| pair.1),
    )?;
    // Darwin defaults to 8 KiB. Size only this verified SSH stream, in
    // both directions. A smaller OS limit remains usable.
    #[cfg(target_os = "macos")]
    {
        use rustix::net::sockopt;
        let _ = sockopt::set_socket_send_buffer_size(&stream, 512 * 1024);
        let _ = sockopt::set_socket_recv_buffer_size(&stream, 512 * 1024);
    }
    Ok(Some(stream))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt};

    #[test]
    fn pagalink_peer_identity_resolves_the_actual_executable() {
        let path = image(std::process::id() as i32).unwrap();
        let actual = fs::symlink_metadata(path).unwrap();
        let expected = fs::metadata(std::env::current_exe().unwrap()).unwrap();
        assert!(actual.is_file());
        assert_eq!(
            (actual.dev(), actual.ino()),
            (expected.dev(), expected.ino())
        );
    }

    #[tokio::test]
    async fn pagalink_absence_requires_a_released_lock_after_a_crash() {
        let tmp = tempfile::tempdir().unwrap();
        let dir = tmp.path().join("private");
        fs::DirBuilder::new().mode(0o700).create(&dir).unwrap();
        let path = dir.join("v1.sock");
        let lock = fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(dir.join("v1.lock"))
            .unwrap();
        lock.try_lock().unwrap();
        FIXTURE
            .scope((dir, std::process::id()), async {
                // Missing during startup, and stale after a crash.
                assert!(connect().await.is_err());
                drop(tokio::net::UnixListener::bind(&path).unwrap());
                assert!(connect().await.is_err());
                drop(lock);
                assert!(connect().await.unwrap().is_none());
                assert!(path.exists());
                fs::remove_file(&path).unwrap();
                assert!(connect().await.unwrap().is_none());
            })
            .await;
    }
}
