//! PTY sessions use their own handles, process lifetime and ACKs. Only screen
//! deltas cross FFI, using the same terminal core as SSH.

use std::collections::HashMap;
use std::io::{Read, Write};
use std::sync::atomic::{AtomicU32, Ordering};
use std::sync::{Arc, LazyLock};
use std::time::Duration;

use anyhow::{anyhow, Context, Result};
use portable_pty::{native_pty_system, Child, CommandBuilder, MasterPty, PtySize, SlavePty};
use tokio::sync::{mpsc, oneshot, watch, Mutex};
use tokio::task::JoinHandle;
use tokio_util::sync::CancellationToken;

use super::terminal::TerminalFrame;
use crate::frb_generated::StreamSink;
use crate::terminal::stream::{FrameAcks, FrameEmitter, FramePacer, ShellOutput};
use crate::terminal::TerminalCore;

const CLOSED: &str = "本地终端已退出";
const START_FAILED: &str = "无法启动本地终端";
const CHUNK_SIZE: usize = 8192;
const INPUT_CHUNK_LIMIT: usize = 65536;

struct LocalTerminal {
    input: mpsc::Sender<Vec<u8>>,
    size: watch::Sender<PtySize>,
    renderer: Mutex<Option<oneshot::Sender<Renderer>>>,
    acks: Arc<FrameAcks>,
    cancel: CancellationToken,
    stopped: watch::Receiver<bool>,
}

struct Renderer {
    scrollback: u32,
    emit: FrameEmitter,
}

static LOCAL_TERMINALS: LazyLock<Mutex<HashMap<u32, Arc<LocalTerminal>>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));
static NEXT_LOCAL_ID: AtomicU32 = AtomicU32::new(1);

fn size(cols: u32, rows: u32) -> PtySize {
    PtySize {
        cols: cols.clamp(2, 4096) as u16,
        rows: rows.clamp(1, 1024) as u16,
        pixel_width: 0,
        pixel_height: 0,
    }
}

async fn terminal(terminal_id: u32) -> Result<Arc<LocalTerminal>> {
    LOCAL_TERMINALS
        .lock()
        .await
        .get(&terminal_id)
        .cloned()
        .context(CLOSED)
}

pub async fn local_terminal_open(cols: u32, rows: u32) -> Result<u32> {
    open_terminal(size(cols, rows), None).await
}

async fn open_terminal(initial_size: PtySize, command: Option<CommandBuilder>) -> Result<u32> {
    let terminal_id = NEXT_LOCAL_ID.fetch_add(1, Ordering::Relaxed);
    let process = tokio::task::spawn_blocking(move || PtyProcess::open(initial_size, command))
        .await
        .context(START_FAILED)?
        .context(START_FAILED)?;
    let (input, input_rx) = mpsc::channel(16);
    let (size_tx, size_rx) = watch::channel(initial_size);
    let (renderer_tx, renderer_rx) = oneshot::channel();
    let (stopped_tx, stopped) = watch::channel(false);
    let local = Arc::new(LocalTerminal {
        input,
        size: size_tx,
        renderer: Mutex::new(Some(renderer_tx)),
        acks: Arc::default(),
        cancel: CancellationToken::new(),
        stopped,
    });
    LOCAL_TERMINALS
        .lock()
        .await
        .insert(terminal_id, local.clone());
    tokio::spawn(async move {
        run_terminal(process, &local, input_rx, size_rx, renderer_rx).await;
        LOCAL_TERMINALS.lock().await.remove(&terminal_id);
        let _ = stopped_tx.send(true);
    });
    Ok(terminal_id)
}

async fn attach(local: &LocalTerminal, renderer: Renderer) -> Result<()> {
    let sender = local.renderer.lock().await.take().context(CLOSED)?;
    sender.send(renderer).map_err(|_| anyhow!(CLOSED))
}

pub async fn local_terminal_frames(
    terminal_id: u32,
    scrollback: u32,
    output: StreamSink<TerminalFrame>,
) {
    let result = async {
        let local = terminal(terminal_id).await?;
        let frames = output.clone();
        attach(
            &local,
            Renderer {
                scrollback,
                emit: Box::new(move |frame| frames.add(frame).is_ok()),
            },
        )
        .await
    }
    .await;
    if let Err(error) = result {
        let _ = output.add_error(error);
    }
}

pub async fn local_terminal_write(terminal_id: u32, data: Vec<u8>) -> Result<()> {
    anyhow::ensure!(data.len() <= INPUT_CHUNK_LIMIT, "本地终端输入过长");
    let local = terminal(terminal_id).await?;
    tokio::select! {
        _ = local.cancel.cancelled() => Err(anyhow!(CLOSED)),
        result = local.input.send(data) => result.map_err(|_| anyhow!(CLOSED)),
    }
}

pub async fn local_terminal_resize(terminal_id: u32, cols: u32, rows: u32) {
    if let Ok(local) = terminal(terminal_id).await {
        local.size.send_replace(size(cols, rows));
    }
}

pub async fn local_terminal_ack(terminal_id: u32, frame_id: u32) {
    if let Ok(local) = terminal(terminal_id).await {
        local.acks.ack(frame_id);
    }
}

pub async fn local_terminal_close(terminal_id: u32) {
    if let Ok(local) = terminal(terminal_id).await {
        local.cancel.cancel();
        let _ = local.stopped.clone().wait_for(|done| *done).await;
    }
}

struct PtyProcess {
    master: Box<dyn MasterPty + Send>,
    child: Box<dyn Child + Send + Sync>,
    #[cfg(unix)]
    io: std::fs::File,
    #[cfg(windows)]
    reader: Box<dyn Read + Send>,
    #[cfg(windows)]
    writer: Box<dyn Write + Send>,
}

impl PtyProcess {
    fn open(size: PtySize, command: Option<CommandBuilder>) -> Result<Self> {
        let pair = native_pty_system().openpty(size)?;
        #[cfg(unix)]
        let io = unix_io(&*pair.master)?;
        #[cfg(windows)]
        let (reader, writer) = (pair.master.try_clone_reader()?, pair.master.take_writer()?);
        let child = match command {
            Some(command) => pair.slave.spawn_command(command)?,
            None => default_shell(&*pair.slave)?,
        };
        drop(pair.slave);
        Ok(Self {
            master: pair.master,
            child,
            #[cfg(unix)]
            io,
            #[cfg(windows)]
            reader,
            #[cfg(windows)]
            writer,
        })
    }
}

#[cfg(unix)]
fn default_shell(slave: &dyn SlavePty) -> Result<Box<dyn Child + Send + Sync>> {
    let mut cmd = CommandBuilder::new_default_prog();
    cmd.env("TERM", "xterm-256color");
    cmd.env("COLORTERM", "truecolor");
    if ["LANG", "LC_ALL", "LC_CTYPE"]
        .into_iter()
        .all(|key| std::env::var_os(key).is_none())
    {
        cmd.env(
            "LANG",
            if cfg!(target_os = "macos") {
                "en_US.UTF-8"
            } else {
                "C.UTF-8"
            },
        );
    }
    slave.spawn_command(cmd)
}

#[cfg(windows)]
fn default_shell(slave: &dyn SlavePty) -> Result<Box<dyn Child + Send + Sync>> {
    use std::{env, path::PathBuf};
    let mut programs = Vec::new();
    if let Some(program_files) = env::var_os("ProgramFiles") {
        programs.push(PathBuf::from(program_files).join(r"PowerShell\7\pwsh.exe"));
    }
    if let Some(root) = env::var_os("SystemRoot") {
        let system = PathBuf::from(root).join("System32");
        programs.push(system.join(r"WindowsPowerShell\v1.0\powershell.exe"));
        programs.push(system.join("cmd.exe"));
    }
    if let Some(command) = env::var_os("ComSpec") {
        let command = PathBuf::from(command);
        if command.is_absolute() {
            programs.push(command);
        }
    }
    for program in programs {
        let mut cmd = CommandBuilder::new(program);
        if let Some(home) = env::var_os("USERPROFILE") {
            cmd.cwd(home);
        }
        cmd.env("TERM", "xterm-256color");
        cmd.env("COLORTERM", "truecolor");
        if let Ok(child) = slave.spawn_command(cmd) {
            return Ok(child);
        }
    }
    Err(anyhow!(START_FAILED))
}

async fn run_terminal(
    process: PtyProcess,
    local: &LocalTerminal,
    input: mpsc::Receiver<Vec<u8>>,
    sizes: watch::Receiver<PtySize>,
    renderer: oneshot::Receiver<Renderer>,
) {
    let (output_tx, mut output) = mpsc::channel(8);
    #[cfg(unix)]
    let workers = spawn_unix_io(process.io, input, output_tx, &local.cancel);
    #[cfg(windows)]
    let workers = spawn_windows_io(
        process.reader,
        process.writer,
        input,
        output_tx,
        &local.cancel,
    );
    let (exited_tx, mut exited) = watch::channel(false);
    let monitor = tokio::task::spawn_blocking({
        let cancel = local.cancel.clone();
        let sizes = sizes.clone();
        move || monitor_child(process.master, process.child, sizes, cancel, exited_tx)
    });
    let renderer = tokio::select! {
        _ = local.cancel.cancelled() => None,
        value = tokio::time::timeout(Duration::from_secs(15), renderer) => value.ok().and_then(Result::ok),
    };
    if let Some(renderer) = renderer {
        run_frames(local, renderer, &mut output, sizes, &mut exited).await;
    }
    local.cancel.cancel();
    // Unblock a reader sending to an unacknowledged frame. On Windows the
    // reader keeps draining the pipe until ConPTY is closed by the monitor.
    drop(output);
    let _ = monitor.await;
    for worker in workers {
        let _ = worker.await;
    }
}

async fn run_frames(
    local: &LocalTerminal,
    renderer: Renderer,
    output: &mut mpsc::Receiver<Vec<u8>>,
    mut sizes: watch::Receiver<PtySize>,
    exited: &mut watch::Receiver<bool>,
) {
    let initial = *sizes.borrow_and_update();
    let mut screen = ShellOutput {
        core: Box::new(TerminalCore::new(
            initial.cols.into(),
            initial.rows.into(),
            renderer.scrollback,
        )),
        emit: renderer.emit,
    };
    let mut pace = FramePacer::new(local.acks.clone());
    let mut pending: Option<(Vec<u8>, usize)> = None;
    let mut parsed = 0usize;
    let mut eof = false;
    let mut child_exited = *exited.borrow();
    loop {
        if eof && !screen.pending() {
            break;
        }
        let can_read = !eof && screen.accepts_input(parsed);
        tokio::select! {
            _ = local.cancel.cancelled() => break,
            // A forked background child can keep the slave open after the
            // shell exits. Drain available bytes, then stop waiting for more.
            _ = exited.changed(), if !child_exited => child_exited = true,
            _ = tokio::time::sleep(Duration::from_millis(250)), if child_exited && can_read && pending.is_none() => {
                eof = true;
                screen.finish();
            },
            packet = output.recv(), if can_read && pending.is_none() => match packet {
                Some(data) => pending = Some((data, 0)),
                None => { eof = true; screen.finish(); }
            },
            _ = std::future::ready(()), if can_read && pending.is_some() => {
                let (data, offset) = pending.as_mut().unwrap();
                let end = (*offset + screen.parse_chunk_size()).min(data.len());
                let reply = screen.feed(&data[*offset..end]);
                parsed += end - *offset;
                *offset = end;
                if end == data.len() { pending = None; }
                if !reply.is_empty() { let _ = local.input.try_send(reply); }
            },
            result = sizes.changed(), if !eof => {
                if result.is_err() { break; }
                let size = *sizes.borrow_and_update();
                screen.resize(size.cols.into(), size.rows.into());
            },
            _ = pace.due(), if screen.pending() => {
                let reply = screen.expire_sync();
                if !eof && !reply.is_empty() { let _ = local.input.try_send(reply); }
                if !screen.flush(&mut pace) { break; }
                if !screen.pending() { parsed = 0; }
            },
        }
    }
}

fn monitor_child(
    master: Box<dyn MasterPty + Send>,
    mut child: Box<dyn Child + Send + Sync>,
    mut sizes: watch::Receiver<PtySize>,
    cancel: CancellationToken,
    exited: watch::Sender<bool>,
) {
    #[cfg(windows)]
    let mut job = child.as_raw_handle().and_then(windows_job);
    loop {
        if !matches!(child.try_wait(), Ok(None)) {
            break;
        }
        if cancel.is_cancelled() {
            #[cfg(unix)]
            if let Some(group) = master.process_group_leader() {
                // The PTY belongs to this child and has its own session.
                // Notify the foreground job so it can terminate as well.
                if group != unsafe { libc::getpgrp() } {
                    unsafe {
                        libc::kill(-group, libc::SIGHUP);
                    }
                }
            }
            #[cfg(windows)]
            drop(job.take());
            let _ = child.kill();
            let _ = child.wait();
            break;
        }
        if sizes.has_changed().unwrap_or(false) {
            let _ = master.resize(*sizes.borrow_and_update());
        }
        std::thread::sleep(Duration::from_millis(30));
    }
    #[cfg(windows)]
    drop(job);
    let _ = exited.send(true);
    // ConPTY may wait for its output pipe to drain. The reader runs separately.
    drop(master);
}

#[cfg(unix)]
fn unix_io(master: &dyn MasterPty) -> Result<std::fs::File> {
    use std::os::fd::BorrowedFd;
    let fd = master.as_raw_fd().context(START_FAILED)?;
    let clone = unsafe { BorrowedFd::borrow_raw(fd) }.try_clone_to_owned()?;
    let flags = unsafe { libc::fcntl(fd, libc::F_GETFL) };
    if flags < 0 || unsafe { libc::fcntl(fd, libc::F_SETFL, flags | libc::O_NONBLOCK) } < 0 {
        return Err(std::io::Error::last_os_error().into());
    }
    Ok(clone.into())
}

#[cfg(unix)]
fn spawn_unix_io(
    file: std::fs::File,
    mut input: mpsc::Receiver<Vec<u8>>,
    output: mpsc::Sender<Vec<u8>>,
    cancel: &CancellationToken,
) -> Vec<JoinHandle<()>> {
    // SAFETY: File owns the cloned descriptor, which cannot be replaced or
    // closed while AsyncFd holds it. unix_io set O_NONBLOCK before registration.
    let Ok(file) = (unsafe { tokio::io::unix::AsyncFd::register(file) }) else {
        return Vec::new();
    };
    let reader = Arc::new(file);
    let writer = reader.clone();
    let read_cancel = cancel.clone();
    let write_cancel = cancel.clone();
    vec![
        tokio::spawn(async move {
            let mut buffer = vec![0; CHUNK_SIZE];
            loop {
                let mut ready = tokio::select! {
                    _ = read_cancel.cancelled() => break,
                    result = reader.readable() => match result { Ok(ready) => ready, Err(_) => break },
                };
                let length = match ready.try_io(|fd| fd.get_ref().read(&mut buffer)) {
                    Ok(Ok(0) | Err(_)) => break,
                    Ok(Ok(length)) => length,
                    Err(_) => continue,
                };
                if output.send(buffer[..length].to_vec()).await.is_err() {
                    break;
                }
            }
        }),
        tokio::spawn(async move {
            while let Some(data) = tokio::select! {
                _ = write_cancel.cancelled() => None,
                data = input.recv() => data,
            } {
                let mut offset = 0;
                while offset < data.len() {
                    let mut ready = tokio::select! {
                        _ = write_cancel.cancelled() => return,
                        result = writer.writable() => match result { Ok(ready) => ready, Err(_) => return },
                    };
                    match ready.try_io(|fd| fd.get_ref().write(&data[offset..])) {
                        Ok(Ok(0) | Err(_)) => return,
                        Ok(Ok(length)) => offset += length,
                        Err(_) => {}
                    }
                }
            }
        }),
    ]
}

#[cfg(windows)]
fn spawn_windows_io(
    mut reader: Box<dyn Read + Send>,
    mut writer: Box<dyn Write + Send>,
    mut input: mpsc::Receiver<Vec<u8>>,
    output: mpsc::Sender<Vec<u8>>,
    cancel: &CancellationToken,
) -> Vec<JoinHandle<()>> {
    let cancel = cancel.clone();
    let runtime = tokio::runtime::Handle::current();
    vec![
        tokio::task::spawn_blocking(move || {
            let mut buffer = vec![0; CHUNK_SIZE];
            let mut drain = false;
            while let Ok(length) = reader.read(&mut buffer) {
                if length == 0 {
                    break;
                }
                if !drain {
                    drain = output.blocking_send(buffer[..length].to_vec()).is_err();
                }
            }
        }),
        tokio::task::spawn_blocking(move || {
            while let Some(data) = runtime.block_on(async {
                tokio::select! { _ = cancel.cancelled() => None, data = input.recv() => data }
            }) {
                if writer.write_all(&data).is_err() {
                    break;
                }
            }
        }),
    ]
}

#[cfg(windows)]
fn windows_job(
    process: std::os::windows::io::RawHandle,
) -> Option<std::os::windows::io::OwnedHandle> {
    use std::os::windows::io::{AsRawHandle, FromRawHandle, OwnedHandle};
    use std::ptr::null;
    use windows_sys::Win32::System::JobObjects::*;
    let raw = unsafe { CreateJobObjectW(null(), null()) };
    if raw.is_null() {
        return None;
    }
    let job = unsafe { OwnedHandle::from_raw_handle(raw) };
    let mut limit = JOBOBJECT_EXTENDED_LIMIT_INFORMATION::default();
    limit.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
    let attached = unsafe {
        SetInformationJobObject(
            job.as_raw_handle(),
            JobObjectExtendedLimitInformation,
            (&raw const limit).cast(),
            std::mem::size_of_val(&limit) as u32,
        ) != 0
            && AssignProcessToJobObject(job.as_raw_handle(), process) != 0
    };
    attached.then_some(job)
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;

    fn contains(frame: &TerminalFrame, needle: &str) -> bool {
        frame.lines.iter().any(|line| {
            let (cells, _) = line.cells.as_chunks::<4>();
            let row: String = cells
                .iter()
                .filter_map(|cell| char::from_u32(cell[3] & ((1 << 22) - 1)))
                .collect();
            row.contains(needle)
        })
    }

    async fn next_matching(
        id: u32,
        frames: &mut mpsc::UnboundedReceiver<TerminalFrame>,
        predicate: impl Fn(&TerminalFrame) -> bool,
    ) -> TerminalFrame {
        tokio::time::timeout(Duration::from_secs(5), async {
            while let Some(frame) = frames.recv().await {
                local_terminal_ack(id, frame.frame_id).await;
                if predicate(&frame) {
                    return frame;
                }
            }
            panic!("PTY stream closed before expected frame");
        })
        .await
        .expect("PTY frame timed out")
    }

    #[tokio::test]
    async fn local_pty_echo_and_resize_use_ordered_terminal_frames() {
        let mut command = CommandBuilder::new("/bin/sh");
        command.args(["-c", "stty -echo; printf 'PTY_READY\\n'; IFS= read -r line; printf '<%s>\\n' \"$line\"; while [ \"$(stty size)\" != '33 96' ]; do sleep 0.02; done; printf 'PTY_RESIZED\\n'"]);
        let id = open_terminal(size(80, 24), Some(command)).await.unwrap();
        let local = terminal(id).await.unwrap();
        // Always release the process, even if an assertion fails.
        let _cancel = local.cancel.clone().drop_guard();
        let (tx, mut frames) = mpsc::unbounded_channel();
        attach(
            &local,
            Renderer {
                scrollback: 100,
                emit: Box::new(move |frame| tx.send(frame).is_ok()),
            },
        )
        .await
        .unwrap();
        let initial = next_matching(id, &mut frames, |frame| contains(frame, "PTY_READY")).await;
        assert_eq!((initial.columns, initial.rows), (80, 24));
        local_terminal_resize(id, 96, 33).await;
        local_terminal_write(id, b"hello-local\r".to_vec())
            .await
            .unwrap();
        let echoed = next_matching(id, &mut frames, |frame| contains(frame, "<hello-local>")).await;
        assert!(echoed.frame_id > initial.frame_id);
        let resized = if contains(&echoed, "PTY_RESIZED") {
            echoed
        } else {
            next_matching(id, &mut frames, |frame| contains(frame, "PTY_RESIZED")).await
        };
        assert_eq!((resized.columns, resized.rows), (96, 33));
        tokio::time::timeout(
            Duration::from_secs(5),
            local.stopped.clone().wait_for(|done| *done),
        )
        .await
        .unwrap()
        .unwrap();
        assert!(terminal(id).await.is_err());
    }

    #[tokio::test]
    async fn close_reaps_a_local_process_before_renderer_attaches() {
        let mut command = CommandBuilder::new("/bin/sh");
        command.args(["-c", "while :; do printf 'a'; done"]);
        let id = open_terminal(size(80, 24), Some(command)).await.unwrap();
        let local = terminal(id).await.unwrap();
        let _cancel = local.cancel.clone().drop_guard();
        tokio::time::timeout(Duration::from_secs(5), local_terminal_close(id))
            .await
            .unwrap();
        assert!(terminal(id).await.is_err());
    }
}
