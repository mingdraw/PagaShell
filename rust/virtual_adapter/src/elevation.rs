use std::{
    ffi::OsStr,
    io::{self, Read},
    os::windows::{
        ffi::OsStrExt,
        io::{AsRawHandle, FromRawHandle, OwnedHandle},
    },
    ptr::null_mut,
};

use windows_sys::Win32::{
    Foundation::{GetLastError, ERROR_CANCELLED, WAIT_OBJECT_0},
    System::{
        Com::{CoInitializeEx, CoUninitialize, COINIT_APARTMENTTHREADED},
        Threading::{GetExitCodeProcess, WaitForSingleObject, INFINITE},
    },
    UI::Shell::{
        ShellExecuteExW, SEE_MASK_FLAG_NO_UI, SEE_MASK_NOASYNC, SEE_MASK_NOCLOSEPROCESS,
        SHELLEXECUTEINFOW,
    },
};

use crate::config::is_valid_token;

const ELEVATION_FAILED: i32 = 1224;
const SW_HIDE: i32 = 0;

fn request_kind(args: &[String]) -> Option<bool> {
    match args {
        [action] if matches!(action.as_str(), "install" | "uninstall") => Some(true),
        [port, worker, app]
            if port.parse::<u16>().is_ok_and(|port| port != 0)
                && port.bytes().all(|byte| byte.is_ascii_digit())
                && is_valid_token(worker)
                && is_valid_token(app) =>
        {
            Some(false)
        }
        _ => None,
    }
}

fn wide(value: &OsStr) -> Vec<u16> {
    value.encode_wide().chain([0]).collect()
}

pub fn request() -> i32 {
    let Ok(args) = serde_json::from_reader::<_, Vec<String>>(io::stdin().take(1024)) else {
        return ELEVATION_FAILED;
    };
    let Some(wait_for_exit) = request_kind(&args) else {
        return ELEVATION_FAILED;
    };
    let Ok(executable) = std::env::current_exe() else {
        return ELEVATION_FAILED;
    };
    let Some(parent) = executable.parent() else {
        return ELEVATION_FAILED;
    };
    let file = wide(executable.as_os_str());
    let directory = wide(parent.as_os_str());
    // The accepted arguments consist only of operation names, digits or hex.
    let parameters = wide(OsStr::new(&args.join(" ")));
    let verb = wide(OsStr::new("runas"));
    let mut launch = SHELLEXECUTEINFOW {
        cbSize: std::mem::size_of::<SHELLEXECUTEINFOW>() as u32,
        fMask: SEE_MASK_FLAG_NO_UI | SEE_MASK_NOASYNC | SEE_MASK_NOCLOSEPROCESS,
        lpVerb: verb.as_ptr(),
        lpFile: file.as_ptr(),
        lpParameters: parameters.as_ptr(),
        lpDirectory: directory.as_ptr(),
        nShow: SW_HIDE,
        ..SHELLEXECUTEINFOW::default()
    };
    let com = unsafe { CoInitializeEx(null_mut(), COINIT_APARTMENTTHREADED as u32) };
    let success = unsafe { ShellExecuteExW(&mut launch) };
    let error = if success == 0 {
        unsafe { GetLastError() }
    } else {
        0
    };
    if com >= 0 {
        unsafe { CoUninitialize() };
    }
    if error == ERROR_CANCELLED {
        return ERROR_CANCELLED as i32;
    }
    if success == 0 || launch.hProcess.is_null() {
        return ELEVATION_FAILED;
    }
    // SAFETY: SEE_MASK_NOCLOSEPROCESS transfers the valid handle to us.
    let child = unsafe { OwnedHandle::from_raw_handle(launch.hProcess) };
    if !wait_for_exit {
        return 0;
    }
    let mut exit_code = 0;
    if unsafe { WaitForSingleObject(child.as_raw_handle(), INFINITE) } != WAIT_OBJECT_0
        || unsafe { GetExitCodeProcess(child.as_raw_handle(), &mut exit_code) } == 0
    {
        return ELEVATION_FAILED;
    }
    exit_code as i32
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_supported_helper_commands_can_request_elevation() {
        assert_eq!(request_kind(&["install".into()]), Some(true));
        assert_eq!(request_kind(&["uninstall".into()]), Some(true));
        let mut start = vec!["12345".into(), "a".repeat(48), "b".repeat(48)];
        assert_eq!(request_kind(&start), Some(false));
        start[0] = "0".into();
        assert_eq!(request_kind(&start), None);
        start[0] = "12345".into();
        start[1] = "bad token".into();
        assert_eq!(request_kind(&start), None);
        assert_eq!(request_kind(&["probe-installation".into()]), None);
    }
}
