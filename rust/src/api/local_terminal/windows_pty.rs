use std::{
    env,
    ffi::{OsStr, OsString},
    fs::File,
    io,
    mem::size_of,
    os::windows::{
        ffi::OsStrExt,
        io::{AsRawHandle, FromRawHandle, OwnedHandle},
    },
    path::PathBuf,
    ptr::{null, null_mut},
    sync::Arc,
};

use anyhow::{ensure, Context, Result};
use tokio::{sync::watch, task::JoinHandle};
use tokio_util::sync::CancellationToken;
use windows_sys::Win32::{
    Foundation::{HANDLE, INVALID_HANDLE_VALUE, WAIT_OBJECT_0},
    System::{
        Console::{ClosePseudoConsole, CreatePseudoConsole, ResizePseudoConsole, COORD, HPCON},
        JobObjects::{
            AssignProcessToJobObject, CreateJobObjectW, JobObjectExtendedLimitInformation,
            SetInformationJobObject, JOBOBJECT_EXTENDED_LIMIT_INFORMATION,
            JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE,
        },
        Pipes::CreatePipe,
        Threading::{
            CreateEventW, CreateProcessW, DeleteProcThreadAttributeList,
            InitializeProcThreadAttributeList, ResumeThread, SetEvent, TerminateProcess,
            UpdateProcThreadAttribute, WaitForMultipleObjects, WaitForSingleObject,
            CREATE_SUSPENDED, CREATE_UNICODE_ENVIRONMENT, EXTENDED_STARTUPINFO_PRESENT, INFINITE,
            LPPROC_THREAD_ATTRIBUTE_LIST, PROCESS_INFORMATION, PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE,
            STARTF_USESTDHANDLES, STARTUPINFOEXW,
        },
    },
};

use super::{TerminalSize, START_FAILED};

pub(super) struct ShellCommand {
    program: PathBuf,
    args: Vec<OsString>,
}

pub(super) struct PtyProcess {
    pub(super) reader: File,
    pub(super) writer: File,
    pub(super) child: ChildConsole,
}

struct PseudoConsole(HPCON);

impl Drop for PseudoConsole {
    fn drop(&mut self) {
        // The output reader is either running independently or already closed.
        unsafe { ClosePseudoConsole(self.0) };
    }
}

pub(super) struct ChildConsole {
    process: OwnedHandle,
    job: OwnedHandle,
    wake: Arc<OwnedHandle>,
    console: PseudoConsole,
}

impl PtyProcess {
    pub(super) fn open(size: TerminalSize, command: Option<ShellCommand>) -> Result<Self> {
        let (console_input, writer) = pipe()?;
        let (reader, console_output) = pipe()?;
        let wake = Arc::new(owned(unsafe { CreateEventW(null(), 0, 0, null()) })?);
        let mut raw = 0;
        let status = unsafe {
            CreatePseudoConsole(
                coordinate(size),
                console_input.as_raw_handle(),
                console_output.as_raw_handle(),
                0,
                &mut raw,
            )
        };
        ensure!(status >= 0, "CreatePseudoConsole failed ({status:#x})");
        let console = PseudoConsole(raw);
        let child = match command {
            Some(command) => spawn_shell(&console, &command),
            None => default_shell(&console),
        };
        drop((console_input, console_output));
        let (process, job) = match child {
            Ok(child) => child,
            Err(error) => {
                // Windows builds before 24H2 can block waiting for output to
                // drain when the pseudoconsole closes.
                drop((reader, writer));
                return Err(error);
            }
        };
        Ok(Self {
            reader: reader.into(),
            writer: writer.into(),
            child: ChildConsole {
                process,
                job,
                wake,
                console,
            },
        })
    }
}

fn owned(handle: HANDLE) -> io::Result<OwnedHandle> {
    if handle.is_null() {
        return Err(io::Error::last_os_error());
    }
    // SAFETY: The caller just obtained this handle from an owning Win32 API.
    Ok(unsafe { OwnedHandle::from_raw_handle(handle) })
}

fn pipe() -> io::Result<(OwnedHandle, OwnedHandle)> {
    let (mut reader, mut writer) = (null_mut(), null_mut());
    if unsafe { CreatePipe(&mut reader, &mut writer, null(), 0) } == 0 {
        return Err(io::Error::last_os_error());
    }
    Ok((owned(reader)?, owned(writer)?))
}

fn coordinate(size: TerminalSize) -> COORD {
    COORD {
        X: size.cols as i16,
        Y: size.rows as i16,
    }
}

struct ProcessAttributes {
    list: LPPROC_THREAD_ATTRIBUTE_LIST,
    _storage: Vec<usize>,
}

impl ProcessAttributes {
    fn new(console: &PseudoConsole) -> io::Result<Self> {
        let mut bytes = 0;
        unsafe { InitializeProcThreadAttributeList(null_mut(), 1, 0, &mut bytes) };
        let mut storage = vec![0usize; bytes.div_ceil(size_of::<usize>())];
        let list = storage.as_mut_ptr().cast();
        if bytes == 0 || unsafe { InitializeProcThreadAttributeList(list, 1, 0, &mut bytes) } == 0 {
            return Err(io::Error::last_os_error());
        }
        let attributes = Self {
            list,
            _storage: storage,
        };
        if unsafe {
            UpdateProcThreadAttribute(
                list,
                0,
                PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE as usize,
                console.0 as _,
                size_of::<HPCON>(),
                null_mut(),
                null_mut(),
            )
        } == 0
        {
            return Err(io::Error::last_os_error());
        }
        Ok(attributes)
    }
}

impl Drop for ProcessAttributes {
    fn drop(&mut self) {
        unsafe { DeleteProcThreadAttributeList(self.list) };
    }
}

fn job_for(process: &OwnedHandle) -> io::Result<OwnedHandle> {
    let job = owned(unsafe { CreateJobObjectW(null(), null()) })?;
    let mut limits = JOBOBJECT_EXTENDED_LIMIT_INFORMATION::default();
    limits.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
    if unsafe {
        SetInformationJobObject(
            job.as_raw_handle(),
            JobObjectExtendedLimitInformation,
            (&raw const limits).cast(),
            size_of::<JOBOBJECT_EXTENDED_LIMIT_INFORMATION>() as u32,
        ) == 0
            || AssignProcessToJobObject(job.as_raw_handle(), process.as_raw_handle()) == 0
    } {
        return Err(io::Error::last_os_error());
    }
    Ok(job)
}

fn wide(value: &OsStr) -> Vec<u16> {
    value.encode_wide().chain([0]).collect()
}

fn append_argument(line: &mut Vec<u16>, value: &OsStr) {
    const QUOTE: u16 = b'"' as u16;
    const SLASH: u16 = b'\\' as u16;
    line.push(QUOTE);
    let mut slashes = 0;
    for unit in value.encode_wide() {
        if unit == SLASH {
            slashes += 1;
            continue;
        }
        if unit == QUOTE {
            line.extend(std::iter::repeat_n(SLASH, slashes + 1));
        }
        line.extend(std::iter::repeat_n(SLASH, slashes));
        slashes = 0;
        line.push(unit);
    }
    line.extend(std::iter::repeat_n(SLASH, slashes * 2));
    line.push(QUOTE);
}

fn terminal_environment() -> Vec<u16> {
    let mut vars: Vec<_> = env::vars_os()
        .filter(|(name, _)| {
            let name = name.to_string_lossy();
            !name.eq_ignore_ascii_case("TERM") && !name.eq_ignore_ascii_case("COLORTERM")
        })
        .collect();
    vars.push(("TERM".into(), "xterm-256color".into()));
    vars.push(("COLORTERM".into(), "truecolor".into()));
    vars.sort_unstable_by_key(|(name, _)| name.to_string_lossy().to_uppercase());
    let mut block = Vec::new();
    for (name, value) in vars {
        block.extend(name.encode_wide());
        block.push(b'=' as u16);
        block.extend(wide(&value));
    }
    block.push(0);
    block
}

fn spawn_shell(
    console: &PseudoConsole,
    command: &ShellCommand,
) -> Result<(OwnedHandle, OwnedHandle)> {
    let attributes = ProcessAttributes::new(console)?;
    let program = wide(command.program.as_os_str());
    let home = env::var_os("USERPROFILE")
        .filter(|value| PathBuf::from(value).is_dir())
        .map(|value| wide(&value));
    let environment = terminal_environment();
    let mut line = Vec::new();
    append_argument(&mut line, command.program.as_os_str());
    for argument in &command.args {
        line.push(b' ' as u16);
        append_argument(&mut line, argument);
    }
    line.push(0);
    let mut startup = STARTUPINFOEXW::default();
    startup.StartupInfo.cb = size_of::<STARTUPINFOEXW>() as u32;
    // Let ConPTY supply console handles even when the host redirects stdio.
    startup.StartupInfo.dwFlags = STARTF_USESTDHANDLES;
    startup.StartupInfo.hStdInput = INVALID_HANDLE_VALUE;
    startup.StartupInfo.hStdOutput = INVALID_HANDLE_VALUE;
    startup.StartupInfo.hStdError = INVALID_HANDLE_VALUE;
    startup.lpAttributeList = attributes.list;
    let mut info = PROCESS_INFORMATION::default();
    if unsafe {
        CreateProcessW(
            program.as_ptr(),
            line.as_mut_ptr(),
            null(),
            null(),
            0,
            CREATE_SUSPENDED | CREATE_UNICODE_ENVIRONMENT | EXTENDED_STARTUPINFO_PRESENT,
            environment.as_ptr().cast(),
            home.as_ref().map_or(null(), |home| home.as_ptr()),
            &startup.StartupInfo,
            &mut info,
        )
    } == 0
    {
        return Err(io::Error::last_os_error().into());
    }
    let process = owned(info.hProcess)?;
    let thread = owned(info.hThread)?;
    let job = match job_for(&process) {
        Ok(job) => job,
        Err(error) => {
            // A suspended child has no opportunity to terminate on its own.
            unsafe { TerminateProcess(process.as_raw_handle(), 1) };
            return Err(error.into());
        }
    };
    if unsafe { ResumeThread(thread.as_raw_handle()) } == u32::MAX {
        return Err(io::Error::last_os_error().into());
    }
    Ok((process, job))
}

fn default_shell(console: &PseudoConsole) -> Result<(OwnedHandle, OwnedHandle)> {
    let mut programs = Vec::new();
    if let Some(program_files) = env::var_os("ProgramFiles") {
        programs.push(PathBuf::from(program_files).join(r"PowerShell\7\pwsh.exe"));
    }
    if let Some(path) = env::var_os("PATH") {
        programs.extend(
            env::split_paths(&path)
                .filter(|directory| directory.is_absolute())
                .map(|directory| directory.join("pwsh.exe")),
        );
    }
    if let Some(root) = env::var_os("SystemRoot") {
        let system = PathBuf::from(root).join("System32");
        programs.push(system.join(r"WindowsPowerShell\v1.0\powershell.exe"));
        programs.push(system.join("cmd.exe"));
    }
    if let Some(command) = env::var_os("ComSpec") {
        programs.push(PathBuf::from(command));
    }
    programs
        .into_iter()
        .filter(|program| program.is_absolute() && program.is_file())
        .find_map(|program| {
            spawn_shell(
                console,
                &ShellCommand {
                    program,
                    args: Vec::new(),
                },
            )
            .ok()
        })
        .context(START_FAILED)
}

impl ChildConsole {
    pub(super) fn monitor(
        self,
        sizes: watch::Receiver<TerminalSize>,
        cancel: CancellationToken,
        exited: watch::Sender<bool>,
    ) -> JoinHandle<()> {
        let wake = self.wake.clone();
        let mut changes = sizes.clone();
        let monitor_cancel = cancel.clone();
        let mut worker =
            tokio::task::spawn_blocking(move || self.wait(sizes, monitor_cancel, exited));
        tokio::spawn(async move {
            loop {
                tokio::select! {
                    _ = &mut worker => return,
                    _ = cancel.cancelled() => break,
                    result = changes.changed() => {
                        if result.is_err() {
                            cancel.cancel();
                            break;
                        }
                        unsafe { SetEvent(wake.as_raw_handle()) };
                    }
                }
            }
            unsafe { SetEvent(wake.as_raw_handle()) };
            let _ = worker.await;
        })
    }

    fn wait(
        self,
        mut sizes: watch::Receiver<TerminalSize>,
        cancel: CancellationToken,
        exited: watch::Sender<bool>,
    ) {
        let handles = [self.process.as_raw_handle(), self.wake.as_raw_handle()];
        while !cancel.is_cancelled() {
            let result = unsafe { WaitForMultipleObjects(2, handles.as_ptr(), 0, INFINITE) };
            if result != WAIT_OBJECT_0 + 1 || cancel.is_cancelled() {
                break;
            }
            let size = *sizes.borrow_and_update();
            unsafe { ResizePseudoConsole(self.console.0, coordinate(size)) };
        }
        drop(self.job);
        unsafe { WaitForSingleObject(self.process.as_raw_handle(), INFINITE) };
        let _ = exited.send(true);
        // The reader continues draining while this closes on older Windows.
        drop(self.console);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::api::local_terminal::{
        attach, local_terminal_ack, local_terminal_close, local_terminal_resize, open_terminal,
        size, terminal, Renderer, TerminalFrame,
    };
    use tokio::sync::mpsc;

    #[tokio::test]
    async fn conpty_uses_initial_size_resizes_and_closes() {
        let command = ShellCommand {
            program: PathBuf::from(env::var_os("SystemRoot").unwrap())
                .join(r"System32\WindowsPowerShell\v1.0\powershell.exe"),
            args: [
                "-NoLogo",
                "-NoProfile",
                "-NonInteractive",
                "-Command",
                "[Console]::WriteLine(('PTY_INITIAL={0}x{1}' -f [Console]::WindowWidth, [Console]::WindowHeight)); \
                 while ([Console]::WindowWidth -ne 102 -or [Console]::WindowHeight -ne 34) { \
                    Start-Sleep -Milliseconds 20 \
                 }; [Console]::WriteLine('PTY_RESIZED'); Start-Sleep -Seconds 60",
            ]
            .into_iter()
            .map(OsString::from)
            .collect(),
        };
        let id = open_terminal(size(96, 32), Some(command)).await.unwrap();
        let (send, mut frames) = mpsc::unbounded_channel::<TerminalFrame>();
        let local = terminal(id).await.unwrap();
        attach(
            &local,
            Renderer {
                scrollback: 0,
                emit: Box::new(move |frame| send.send(frame).is_ok()),
            },
        )
        .await
        .unwrap();

        let observed = tokio::time::timeout(std::time::Duration::from_secs(12), async {
            let mut initial_size_seen = false;
            while let Some(frame) = frames.recv().await {
                local_terminal_ack(id, frame.frame_id).await;
                for line in frame.lines {
                    let text: String = line
                        .cells
                        .as_chunks::<4>()
                        .0
                        .iter()
                        .filter_map(|cell| char::from_u32(cell[3] & ((1 << 22) - 1)))
                        .collect();
                    if !initial_size_seen && text.contains("PTY_INITIAL=96x32") {
                        initial_size_seen = true;
                        local_terminal_resize(id, 102, 34).await;
                    }
                    if initial_size_seen && text.contains("PTY_RESIZED") {
                        return true;
                    }
                }
            }
            false
        })
        .await;

        tokio::time::timeout(std::time::Duration::from_secs(3), local_terminal_close(id))
            .await
            .expect("ConPTY did not close");
        assert_eq!(
            observed.map_err(|_| "ConPTY did not render the resized screen"),
            Ok(true)
        );
        assert!(terminal(id).await.is_err());
    }
}
