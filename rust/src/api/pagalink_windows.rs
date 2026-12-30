use std::{
    io,
    os::windows::io::{AsRawHandle, FromRawHandle, OwnedHandle},
    ptr,
};
use windows_sys::Win32::{
    Foundation::{LocalFree, HANDLE},
    Security::{
        Authorization::ConvertSidToStringSidW, GetTokenInformation, TokenUser, TOKEN_QUERY,
        TOKEN_USER,
    },
    System::{
        Pipes::GetNamedPipeServerProcessId,
        Threading::{
            GetCurrentProcess, OpenProcess, OpenProcessToken, QueryFullProcessImageNameW,
            PROCESS_QUERY_LIMITED_INFORMATION,
        },
    },
};

fn sid(process: HANDLE) -> io::Result<String> {
    let mut raw = ptr::null_mut();
    let mut info = [0usize; 128];
    let mut n = 0;
    let mut text = ptr::null_mut();
    // SAFETY: use the aligned buffer only on success; the SID is borrowed
    // while the buffer lives. The OS allocates a NUL-terminated SID string.
    unsafe {
        if OpenProcessToken(process, TOKEN_QUERY, &mut raw) == 0 {
            return Err(io::Error::last_os_error());
        }
        let token = OwnedHandle::from_raw_handle(raw);
        if GetTokenInformation(
            token.as_raw_handle(),
            TokenUser,
            info.as_mut_ptr().cast(),
            size_of_val(&info) as u32,
            &mut n,
        ) == 0
            || ConvertSidToStringSidW((*info.as_ptr().cast::<TOKEN_USER>()).User.Sid, &mut text)
                == 0
        {
            return Err(io::Error::last_os_error());
        }
        let mut len = 0;
        while *text.add(len) != 0 {
            len += 1;
        }
        let result = String::from_utf16_lossy(std::slice::from_raw_parts(text, len));
        LocalFree(text.cast());
        Ok(result)
    }
}

fn user() -> io::Result<String> {
    // SAFETY: the pseudo-handle is borrowed and never closed.
    sid(unsafe { GetCurrentProcess() })
}

fn verify(pipe: &impl AsRawHandle, owner: &str) -> io::Result<()> {
    let denied = io::ErrorKind::PermissionDenied;
    let mut pid = 0;
    let mut buffer = vec![0u16; 32768];
    let mut len = buffer.len() as u32;
    // SAFETY: use the kernel's peer pid. Keep the process alive for both
    // checks and inspect only the reported number of UTF-16 code units.
    unsafe {
        if GetNamedPipeServerProcessId(pipe.as_raw_handle(), &mut pid) == 0 {
            return Err(denied.into());
        }
        let process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, pid);
        if process.is_null() {
            return Err(denied.into());
        }
        let handle = OwnedHandle::from_raw_handle(process);
        if sid(handle.as_raw_handle())? != owner
            || QueryFullProcessImageNameW(process, 0, buffer.as_mut_ptr(), &mut len) == 0
        {
            return Err(denied.into());
        }
    }
    let path = String::from_utf16_lossy(&buffer[..len as usize]);
    let name = path.rsplit('\\').next().ok_or(denied)?;
    if !name.eq_ignore_ascii_case("PagaLink.exe")
        && !name.eq_ignore_ascii_case("pagalink-desktop.exe")
    {
        return Err(denied.into());
    }
    Ok(())
}

use tokio::net::windows::named_pipe::{ClientOptions, NamedPipeClient};

pub(super) type Stream = NamedPipeClient;

pub(super) async fn connect() -> io::Result<Option<Stream>> {
    let owner = user()?;
    let name = format!(r"\\.\pipe\PagaLink-SFTP-v1-{owner}");
    let stream = loop {
        match ClientOptions::new().open(&name) {
            Ok(stream) => break stream,
            Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(None),
            Err(e)
                if e.raw_os_error()
                    == Some(windows_sys::Win32::Foundation::ERROR_PIPE_BUSY as i32) =>
            {
                tokio::time::sleep(std::time::Duration::from_millis(10)).await;
            }
            Err(e) => return Err(e),
        }
    };
    verify(&stream, &owner)?;
    Ok(Some(stream))
}
