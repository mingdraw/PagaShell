//! Standalone terminals use their own handles, lifetime and ACKs. Only screen
//! deltas cross FFI, using the same terminal core as SSH.

use std::collections::HashMap;
use std::io::{Read, Write};
use std::sync::atomic::{AtomicU32, Ordering};
use std::sync::{Arc, LazyLock};
use std::time::Duration;

use anyhow::{anyhow, Context, Result};
#[cfg(unix)]
use portable_pty::{native_pty_system, Child, CommandBuilder, MasterPty, PtySize, SlavePty};
use tokio::sync::{mpsc, oneshot, watch, Mutex};
use tokio::task::JoinHandle;
use tokio_util::sync::CancellationToken;

use super::terminal::TerminalFrame;
use crate::frb_generated::StreamSink;
use crate::terminal::stream::{FrameAcks, FramePacer, Renderer};
use crate::terminal::TerminalCore;

#[path = "local_terminal/mosh_session.rs"]
mod mosh_session;
#[path = "local_terminal/telnet.rs"]
mod telnet;
#[path = "local_terminal/telnet_session.rs"]
mod telnet_session;

#[cfg(windows)]
#[path = "local_terminal/windows_pty.rs"]
mod windows_pty;
#[cfg(windows)]
use windows_pty::{PtyProcess, ShellCommand};
#[cfg(unix)]
type ShellCommand = CommandBuilder;

const CLOSED: &str = "本地终端已退出";
const START_FAILED: &str = "无法启动本地终端";
#[cfg(unix)]
const CHUNK_SIZE: usize = 8192;
const INPUT_CHUNK_LIMIT: usize = 65536;

struct LocalTerminal {
    mosh_interrupted: Option<watch::Receiver<bool>>,
    recorder: Arc<crate::terminal::recording::Recorder>,
    input: mpsc::Sender<Vec<u8>>,
    size: watch::Sender<TerminalSize>,
    renderer: Mutex<Option<oneshot::Sender<Renderer>>>,
    acks: Arc<FrameAcks>,
    cancel: CancellationToken,
    stopped: watch::Receiver<bool>,
}

impl LocalTerminal {
    async fn wait_renderer(&self, renderer: oneshot::Receiver<Renderer>) -> Option<Renderer> {
        tokio::select! {
            _ = self.cancel.cancelled() => None,
            result = tokio::time::timeout(Duration::from_secs(15), renderer) => result.ok()?.ok(),
        }
    }
}

static LOCAL_TERMINALS: LazyLock<Mutex<HashMap<u32, Arc<LocalTerminal>>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));
static NEXT_LOCAL_ID: AtomicU32 = AtomicU32::new(1);

#[derive(Clone, Copy, PartialEq, Eq)]
struct TerminalSize {
    cols: u16,
    rows: u16,
}

fn size(cols: u32, rows: u32) -> TerminalSize {
    TerminalSize {
        cols: cols.clamp(2, 4096) as u16,
        rows: rows.clamp(1, 1024) as u16,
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

pub async fn telnet_open(host: String, port: u16, cols: u32, rows: u32) -> Result<u32> {
    let socket = tokio::time::timeout(
        Duration::from_secs(12),
        tokio::net::TcpStream::connect((host.as_str(), port)),
    )
    .await
    .context("Telnet 连接超时")?
    .context("无法连接 Telnet 服务")?;
    let _ = socket.set_nodelay(true);
    register(size(cols, rows), Backend::Telnet(socket)).await
}

#[flutter_rust_bridge::frb(ignore)]
pub(super) async fn open_mosh(
    bootstrap: crate::mosh::Bootstrap,
    cols: u32,
    rows: u32,
    cancelled: CancellationToken,
) -> Result<u32> {
    let initial = mosh_session::size(cols, rows);
    let session = crate::mosh::Session::connect(
        bootstrap,
        initial.cols,
        initial.rows,
        cancelled.cancelled_owned(),
    )
    .await?;
    register(initial, Backend::Mosh(Box::new(session))).await
}

/// Loss of reachability is temporary. Keep this out of the VT/recording stream.
pub async fn mosh_interruptions(terminal_id: u32, output: StreamSink<bool>) {
    let Ok(local) = terminal(terminal_id).await else {
        return;
    };
    let Some(mut status) = local.mosh_interrupted.clone() else {
        return;
    };
    loop {
        if output.add(*status.borrow_and_update()).is_err() || status.changed().await.is_err() {
            break;
        }
    }
}

pub(super) async fn recorder(id: u32) -> Result<Arc<crate::terminal::recording::Recorder>> {
    Ok(terminal(id).await?.recorder.clone())
}

async fn open_terminal(initial_size: TerminalSize, command: Option<ShellCommand>) -> Result<u32> {
    let process = tokio::task::spawn_blocking(move || PtyProcess::open(initial_size, command))
        .await
        .context(START_FAILED)?
        .context(START_FAILED)?;
    register(initial_size, Backend::Pty(process)).await
}

enum Backend {
    Pty(PtyProcess),
    Telnet(tokio::net::TcpStream),
    Mosh(Box<crate::mosh::Session>),
}

async fn register(initial_size: TerminalSize, backend: Backend) -> Result<u32> {
    let terminal_id = NEXT_LOCAL_ID.fetch_add(1, Ordering::Relaxed);
    let (input, input_rx) = mpsc::channel(16);
    let (size_tx, size_rx) = watch::channel(initial_size);
    let (renderer_tx, renderer_rx) = oneshot::channel();
    let (stopped_tx, stopped) = watch::channel(false);
    let local = Arc::new(LocalTerminal {
        mosh_interrupted: match &backend {
            Backend::Mosh(client) => Some(client.interrupted.subscribe()),
            _ => None,
        },
        recorder: Arc::default(),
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
        match backend {
            Backend::Pty(process) => {
                run_terminal(process, &local, input_rx, size_rx, renderer_rx).await
            }
            Backend::Telnet(socket) => {
                telnet_session::run(socket, &local, input_rx, size_rx, renderer_rx).await
            }
            Backend::Mosh(mut session) => {
                mosh_session::run(&mut session, &local, input_rx, size_rx, renderer_rx).await
            }
        }
        let _ = local.recorder.stop().await;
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
        let size = if local.mosh_interrupted.is_some() {
            mosh_session::size(cols, rows)
        } else {
            size(cols, rows)
        };
        local.size.send_replace(size);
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

#[cfg(unix)]
type SharedMaster = Arc<std::sync::Mutex<Box<dyn MasterPty + Send>>>;

#[cfg(unix)]
struct PtyProcess {
    master: Box<dyn MasterPty + Send>,
    child: Box<dyn Child + Send + Sync>,
    io: std::fs::File,
}

#[cfg(unix)]
impl From<TerminalSize> for PtySize {
    fn from(size: TerminalSize) -> Self {
        Self {
            cols: size.cols,
            rows: size.rows,
            pixel_width: 0,
            pixel_height: 0,
        }
    }
}

#[cfg(unix)]
impl PtyProcess {
    fn open(size: TerminalSize, command: Option<ShellCommand>) -> Result<Self> {
        let pair = native_pty_system().openpty(size.into())?;
        let io = unix_io(&*pair.master)?;
        let child = match command {
            Some(command) => pair.slave.spawn_command(command)?,
            None => default_shell(&*pair.slave)?,
        };
        drop(pair.slave);
        Ok(Self {
            master: pair.master,
            child,
            io,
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

async fn run_terminal(
    process: PtyProcess,
    local: &LocalTerminal,
    input: mpsc::Receiver<Vec<u8>>,
    sizes: watch::Receiver<TerminalSize>,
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
    let (exited_tx, exited) = watch::channel(false);
    #[cfg(unix)]
    let master = Arc::new(std::sync::Mutex::new(process.master));
    #[cfg(unix)]
    let opened_size = *sizes.borrow();
    #[cfg(unix)]
    let monitor = tokio::task::spawn_blocking({
        let cancel = local.cancel.clone();
        let master = master.clone();
        move || monitor_child(master, process.child, cancel, exited_tx)
    });
    #[cfg(windows)]
    let monitor = process
        .child
        .monitor(sizes.clone(), local.cancel.clone(), exited_tx);
    if let Some(renderer) = local.wait_renderer(renderer).await {
        let pty = PtyState {
            exited,
            #[cfg(unix)]
            master,
            #[cfg(unix)]
            opened_size,
        };
        run_frames(local, renderer, &mut output, sizes, Some(pty)).await;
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

#[cfg(unix)]
fn resize_pty(master: &SharedMaster, next: TerminalSize) {
    if let Ok(master) = master.lock() {
        let _ = master.resize(next.into());
    }
}

fn drain_before_resize(
    input: &mpsc::Sender<Vec<u8>>,
    screen: &mut TerminalCore,
    output: &mut mpsc::Receiver<Vec<u8>>,
    pending: &mut Option<(Vec<u8>, usize)>,
    parsed: &mut usize,
    eof: &mut bool,
) {
    const MAX_DRAIN_BYTES: usize = 65536;
    let mut parse = |screen: &mut TerminalCore, data: &[u8]| {
        for chunk in data.chunks(screen.parse_chunk_size()) {
            let reply = screen.feed_parsed(chunk);
            *parsed += chunk.len();
            if !reply.is_empty() {
                let _ = input.try_send(reply);
            }
        }
    };

    let mut drained = 0usize;
    if let Some((data, offset)) = pending.take() {
        // The entire packet was recorded on receipt, including the unparsed tail.
        let tail = &data[offset..];
        drained += tail.len();
        parse(screen, tail);
    }
    while !*eof && drained < MAX_DRAIN_BYTES {
        match output.try_recv() {
            Ok(data) => {
                drained += data.len();
                screen.record_output(&data);
                parse(screen, &data);
            }
            Err(mpsc::error::TryRecvError::Empty) => break,
            Err(mpsc::error::TryRecvError::Disconnected) => {
                *eof = true;
                screen.finish();
                break;
            }
        }
    }
}

// Network sessions end on EOF or cancellation, without a child to monitor.
struct PtyState {
    exited: watch::Receiver<bool>,
    #[cfg(unix)]
    master: SharedMaster,
    #[cfg(unix)]
    opened_size: TerminalSize,
}

async fn run_frames(
    local: &LocalTerminal,
    renderer: Renderer,
    output: &mut mpsc::Receiver<Vec<u8>>,
    mut sizes: watch::Receiver<TerminalSize>,
    mut pty: Option<PtyState>,
) {
    let initial = *sizes.borrow_and_update();
    #[cfg(unix)]
    if let Some(pty) = pty.as_ref().filter(|pty| pty.opened_size != initial) {
        resize_pty(&pty.master, initial);
    }
    let mut screen = Box::new(TerminalCore::new(
        initial.cols.into(),
        initial.rows.into(),
        renderer.scrollback,
    ));
    screen.recorder = Some(local.recorder.clone());
    let mut pace = FramePacer::new(local.acks.clone());
    let mut pending: Option<(Vec<u8>, usize)> = None;
    let mut parsed = 0usize;
    let mut eof = false;
    let mut child_exited = pty.as_ref().is_some_and(|pty| *pty.exited.borrow());
    loop {
        if eof && !screen.pending() {
            break;
        }
        let can_read = !eof && screen.accepts_input(parsed);
        let sync = screen.sync_deadline();
        tokio::select! {
            _ = local.cancel.cancelled() => break,
            // A forked background child can keep the slave open after the
            // shell exits. Drain available bytes, then stop waiting for more.
            _ = async {
                if let Some(pty) = &mut pty { let _ = pty.exited.changed().await; }
            }, if pty.is_some() && !child_exited => child_exited = true,
            _ = tokio::time::sleep(Duration::from_millis(250)), if child_exited && can_read && pending.is_none() => {
                eof = true;
                screen.finish();
            },
            packet = output.recv(), if can_read && pending.is_none() => match packet {
                Some(data) => {
                    if !data.is_empty() {
                        screen.record_output(&data);
                        pending = Some((data, 0));
                    }
                }
                None => { eof = true; screen.finish(); }
            },
            _ = std::future::ready(()), if can_read && pending.is_some() => {
                let (data, offset) = pending.as_mut().unwrap();
                let chunk = screen.parse_chunk_size();
                let mut processed = 0usize;
                while *offset < data.len() && processed < 16 * 1024 && screen.accepts_input(parsed) {
                    let end = (*offset + chunk).min(data.len());
                    let reply = screen.feed_parsed(&data[*offset..end]);
                    let step = end - *offset;
                    parsed += step;
                    processed += step;
                    *offset = end;
                    if !reply.is_empty() { let _ = local.input.try_send(reply); }
                }
                if *offset == data.len() { pending = None; }
            },
            result = sizes.changed(), if !eof => {
                if result.is_err() { break; }
                // 变更内核列宽前先消化旧宽度已入队的 PTY 输出，再与 TIOCSWINSZ 同步更新。
                drain_before_resize(&local.input, &mut screen, output, &mut pending, &mut parsed, &mut eof);
                let size = *sizes.borrow_and_update();
                screen.resize(size.cols.into(), size.rows.into());
                #[cfg(unix)]
                if let Some(pty) = &pty { resize_pty(&pty.master, size); }
            },
            _ = pace.due(sync), if sync.is_some() || screen.pending() => {
                let reply = screen.expire_sync();
                if !eof && !reply.is_empty() { let _ = local.input.try_send(reply); }
                if sync.is_none() {
                    if !pace.flush(&mut screen, &renderer.emit) { break; }
                    if !screen.pending() { parsed = 0; }
                }
            },
        }
    }
}

#[cfg(unix)]
fn monitor_child(
    master: SharedMaster,
    mut child: Box<dyn Child + Send + Sync>,
    cancel: CancellationToken,
    exited: watch::Sender<bool>,
) {
    loop {
        if !matches!(child.try_wait(), Ok(None)) {
            break;
        }
        if cancel.is_cancelled() {
            if let Ok(guard) = master.lock() {
                if let Some(group) = guard.process_group_leader() {
                    // The PTY belongs to this child and has its own session.
                    // Notify the foreground job so it can terminate as well.
                    if group != unsafe { libc::getpgrp() } {
                        unsafe {
                            libc::kill(-group, libc::SIGHUP);
                        }
                    }
                }
            }
            // Closing the PTY master lets an exiting client finish tty cleanup.
            // Never hold the master across a blocking wait for that client.
            drop(master);
            let _ = child.kill();
            let _ = child.wait();
            let _ = exited.send(true);
            return;
        }
        std::thread::sleep(Duration::from_millis(30));
    }
    let _ = exited.send(true);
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
    mut reader: std::fs::File,
    mut writer: std::fs::File,
    mut input: mpsc::Receiver<Vec<u8>>,
    output: mpsc::Sender<Vec<u8>>,
    cancel: &CancellationToken,
) -> Vec<JoinHandle<()>> {
    let cancel = cancel.clone();
    let runtime = tokio::runtime::Handle::current();
    vec![
        tokio::task::spawn_blocking(move || {
            let mut buffer = vec![0; 32 * 1024];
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

#[cfg(all(test, unix))]
#[path = "local_terminal/mosh_live_test.rs"]
mod mosh_live_test;

#[cfg(all(test, unix))]
mod tests {
    use super::*;

    pub(super) fn contains(frame: &TerminalFrame, needle: &str) -> bool {
        frame.lines.iter().any(|line| {
            let (cells, _) = line.cells.as_chunks::<4>();
            let row: String = cells
                .iter()
                .filter(|cell| cell[3] >> 22 != 0)
                .filter_map(|cell| char::from_u32(cell[3] & ((1 << 22) - 1)))
                .collect();
            row.contains(needle)
        })
    }

    pub(super) async fn next_matching(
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
    async fn resize_drain_records_only_new_packets_and_parses_each_byte_once() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("resize.cast");
        let recorder = Arc::new(crate::terminal::recording::Recorder::default());
        recorder
            .start(path.to_string_lossy().into_owned(), 80, 24)
            .unwrap();
        let mut screen = TerminalCore::new(80, 24, 10);
        screen.recorder = Some(recorder.clone());
        let (input, mut replies) = mpsc::channel(1);
        let (tx, mut output) = mpsc::channel(1);

        screen.record_output(b"abc");
        screen.feed_parsed(b"a");
        let mut pending = Some((b"abc".to_vec(), 1));
        tx.try_send(b"def\x1b[6n".to_vec()).unwrap();
        let mut parsed = 1;
        let mut eof = false;
        drain_before_resize(
            &input,
            &mut screen,
            &mut output,
            &mut pending,
            &mut parsed,
            &mut eof,
        );
        assert_eq!(replies.try_recv().unwrap(), b"\x1b[1;7R");
        assert_eq!(parsed, b"abcdef\x1b[6n".len());

        recorder.stop().await.unwrap();
        let cast = std::fs::read_to_string(path).unwrap();
        let recorded: String = cast
            .lines()
            .skip(1)
            .map(|line| {
                let (_, _, text): (f64, String, String) = serde_json::from_str(line).unwrap();
                text
            })
            .collect();
        assert_eq!(recorded, "abcdef\x1b[6n");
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
    async fn telnet_flushes_the_last_frame_and_can_close_before_attachment() {
        use tokio::io::AsyncWriteExt;

        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = listener.local_addr().unwrap().port();
        let open = || telnet_open("127.0.0.1".into(), port, 80, 24);
        let id = open().await.unwrap();
        let local = terminal(id).await.unwrap();
        let _cancel = local.cancel.clone().drop_guard();
        let (mut peer, _) = listener.accept().await.unwrap();
        peer.write_all(b"TELNET_LAST").await.unwrap();
        peer.shutdown().await.unwrap();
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
        next_matching(id, &mut frames, |frame| contains(frame, "TELNET_LAST")).await;
        tokio::time::timeout(
            Duration::from_secs(5),
            local.stopped.clone().wait_for(|done| *done),
        )
        .await
        .unwrap()
        .unwrap();
        assert!(terminal(id).await.is_err());

        let unopened = open().await.unwrap();
        let (_peer, _) = listener.accept().await.unwrap();
        tokio::time::timeout(Duration::from_secs(5), local_terminal_close(unopened))
            .await
            .unwrap();
        assert!(terminal(unopened).await.is_err());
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
