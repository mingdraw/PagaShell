//! A remote bell requests the user's existing system alert. It has no PCM
//! payload. Keep it independent of the redirected audio device.
#[cfg(target_os = "macos")]
pub(super) fn ring() {
    #[link(name = "AudioToolbox", kind = "framework")]
    unsafe extern "C" {
        fn AudioServicesPlayAlertSound(id: u32);
    }
    // SAFETY: kSystemSoundID_UserPreferredAlert is a built-in SystemSoundID.
    unsafe { AudioServicesPlayAlertSound(0x1000) };
}

#[cfg(windows)]
pub(super) fn ring() {
    // SAFETY: MB_OK selects the default system sound and takes no pointers.
    unsafe { windows_sys::Win32::System::Diagnostics::Debug::MessageBeep(0) };
}

#[cfg(target_os = "linux")]
pub(super) fn ring(controls: &std::sync::Arc<super::Controls>) {
    use std::process::Stdio;
    use std::sync::atomic::Ordering;
    use std::time::Duration;

    // The optional sound theme helper can hang if the desktop service is
    // unavailable. Run it off the PCM thread, with no IPC handles or peer data.
    let Ok(runtime) = tokio::runtime::Handle::try_current() else {
        return;
    };
    let controls = controls.clone();
    runtime.spawn(async move {
        if controls.stopped.load(Ordering::Acquire) {
            return;
        }
        let mut command = tokio::process::Command::new("/usr/bin/canberra-gtk-play");
        command
            .args(["--id", "bell"])
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .kill_on_drop(true);
        let _ = tokio::time::timeout(Duration::from_secs(2), command.status()).await;
    });
}

#[cfg(not(any(windows, target_os = "macos", target_os = "linux")))]
pub(super) fn ring() {}
