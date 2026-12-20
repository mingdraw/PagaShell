//! Process lifecycle shared by the desktop and SSH transports.
//! A child gets private pipes and a fixed mode switch. Connection details,
//! credentials and local file paths are never put in the command line.
#[cfg(windows)]
use std::os::windows::process::ChildExt;
use std::{future::Future, process::Stdio, sync::Arc, time::Duration};

use anyhow::{Context, Result};
use tokio::{
    process::{Child, ChildStdin, ChildStdout, Command},
    sync::watch,
};

#[cfg(unix)]
pub(crate) use crate::desktop_worker::unix_handles::WorkerJob;
#[cfg(windows)]
pub(crate) use crate::desktop_worker::windows_handles::WorkerJob;

pub(crate) struct WorkerProcess {
    #[allow(dead_code)]
    pub process_id: u32,
    pub input: ChildStdin,
    pub output: ChildStdout,
    pub job: Arc<WorkerJob>,
    pub monitor: Monitor,
}

pub(crate) struct Monitor {
    child: Child,
    #[cfg(windows)]
    job: Arc<WorkerJob>,
}

impl WorkerProcess {
    pub fn spawn(mode: &'static str, diagnostics: bool) -> Result<Self> {
        let executable = std::env::current_exe().context("无法定位 PagaShell")?;
        // flutter test executes a library inside flutter_tester, which has no
        // platform runner. Only this debug test host can supply a test runner.
        let test_host = cfg!(test)
            || executable
                .file_stem()
                .is_some_and(|s| s == "flutter_tester");
        #[cfg(debug_assertions)]
        let executable = if executable
            .file_stem()
            .is_some_and(|s| s == "flutter_tester")
        {
            #[cfg(unix)]
            {
                std::path::PathBuf::from("/bin/cat")
            }
            #[cfg(windows)]
            {
                std::path::PathBuf::from("more.com")
            }
        } else {
            executable
        };
        let mut command = Command::new(executable);
        if !test_host {
            command.arg(mode);
        }
        command
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(if diagnostics {
                Stdio::inherit()
            } else {
                Stdio::null()
            })
            .kill_on_drop(true);
        #[cfg(windows)]
        command.creation_flags(windows_sys::Win32::System::Threading::CREATE_NO_WINDOW);
        #[cfg(unix)]
        let (job, inherited) = WorkerJob::prepare(&mut command, mode == "--pagashell-rdp-worker")?;
        let mut child = command.spawn().context("无法启动会话进程")?;
        #[cfg(unix)]
        drop(inherited);
        let process_id = child.id().context("会话进程已退出")?;
        // No network operations or credentials before Job Object enrollment.
        #[cfg(windows)]
        let job = WorkerJob::attach(child.raw_handle().context("会话进程已退出")?)
            .context("无法隔离会话进程")?;
        let job = Arc::new(job);
        Ok(Self {
            process_id,
            input: child.stdin.take().context("无法打开会话进程输入")?,
            output: child.stdout.take().context("无法打开会话进程输出")?,
            monitor: Monitor {
                child,
                #[cfg(windows)]
                job: job.clone(),
            },
            job,
        })
    }
}

impl Monitor {
    pub fn start(
        mut self,
        stopped: impl Future<Output = ()> + Send + 'static,
    ) -> watch::Receiver<bool> {
        let (tx, rx) = watch::channel(false);
        tokio::spawn(async move {
            tokio::select! {
                _ = self.child.wait() => {}
                _ = stopped => {
                    let _ = self.child.start_kill();
                    let _ = self.child.wait().await;
                }
            }
            #[cfg(windows)]
            self.job.terminate();
            tx.send_replace(true);
        });
        rx
    }
}

pub(crate) fn run(serve: impl Future<Output = Result<()>>) -> isize {
    std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| -> Result<()> {
        #[cfg(unix)]
        {
            // EOF normally ends the server. This separate, small watchdog also
            // covers a hung runtime, including during the first network dial.
            let parent = unsafe { libc::getppid() };
            anyhow::ensure!(parent > 1, "会话进程已断开");
            std::thread::Builder::new()
                .name("parent-watch".into())
                .stack_size(64 * 1024)
                .spawn(move || loop {
                    std::thread::sleep(Duration::from_secs(2));
                    if unsafe { libc::getppid() } != parent {
                        // A shutdown hook could itself be stuck.
                        unsafe { libc::_exit(1) }
                    }
                })?;
        }
        let runtime = tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .enable_all()
            .build()?;
        let result = runtime.block_on(serve);
        runtime.shutdown_timeout(Duration::from_millis(100));
        result
    }))
    .map_or(1, |r| isize::from(r.is_err()))
}
