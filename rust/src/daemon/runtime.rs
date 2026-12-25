//! Flutter and its services share the FRB Tokio runtime and process lifetime.
use std::{sync::Arc, time::Duration};

use anyhow::{bail, Context, Result};
use tokio::{
    sync::{oneshot, Mutex},
    task::JoinHandle,
};

use super::{
    ipc_client::IpcClient,
    ipc_server::{start_listener, DaemonHub},
    paths::{DaemonLock, DaemonPaths, LockError},
    protocol::ClientRole,
};

static SERVICES: Mutex<Option<Services>> = Mutex::const_new(None);

struct Services {
    hub: Arc<DaemonHub>,
    listener: JoinHandle<Result<()>>,
    paths: DaemonPaths,
    // Protect the endpoint until its owner has finished removing runtime files.
    _lock: DaemonLock,
}

impl Drop for Services {
    fn drop(&mut self) {
        self.listener.abort();
        self.paths.cleanup_runtime_files();
    }
}

impl Services {
    async fn start(paths: DaemonPaths, lock: DaemonLock) -> Result<Self> {
        let token = paths.write_auth_token()?;
        let (tx, rx) = oneshot::channel();
        let hub = DaemonHub::new(tx);
        let listener = match start_listener(hub.clone(), paths.clone(), token, rx).await {
            Ok(listener) => listener,
            Err(err) => {
                paths.cleanup_runtime_files();
                return Err(err);
            }
        };
        Ok(Self {
            hub,
            listener,
            paths,
            _lock: lock,
        })
    }
}

/// A second launch may only focus the owner. Never route UI requests or
/// credentials into another process, including a previously installed build.
async fn activate_existing(paths: &DaemonPaths) -> Result<u32> {
    let token = paths.read_auth_token()?;
    let (client, _) = IpcClient::connect_with(&paths.endpoint, &token, ClientRole::Ui).await?;
    if !client.hello_ok.ui_already_attached {
        bail!("请先从托盘退出旧版 PagaShell");
    }
    Ok(client.hello_ok.pid)
}

pub(crate) async fn ensure_started() -> Result<u32> {
    let mut current = SERVICES.lock().await;
    if let Some(owner) = current.as_ref() {
        if owner.hub.is_shutting_down() {
            bail!("daemon_stopped:本地服务正在退出");
        }
        return Ok(std::process::id());
    }
    let paths = DaemonPaths::resolve()?;
    // During a simultaneous launch the other window may hold the lock before
    // its activation endpoint is ready. If it exits, take over the lock.
    let deadline = tokio::time::Instant::now() + Duration::from_secs(3);
    loop {
        match paths.acquire_lock() {
            Ok(lock) => {
                *current = Some(Services::start(paths, lock).await?);
                return Ok(std::process::id());
            }
            Err(LockError::Other(err)) => return Err(err),
            Err(LockError::AlreadyRunning) => {
                match tokio::time::timeout_at(deadline, activate_existing(&paths)).await {
                    Ok(Ok(pid)) => return Ok(pid),
                    Ok(Err(err)) if tokio::time::Instant::now() >= deadline => return Err(err),
                    Err(_) => bail!("等待已有 PagaShell 窗口响应超时"),
                    _ => tokio::time::sleep(Duration::from_millis(30)).await,
                }
            }
        }
    }
}

pub(crate) async fn hub() -> Result<Arc<DaemonHub>> {
    SERVICES
        .lock()
        .await
        .as_ref()
        .map(|services| services.hub.clone())
        .context("daemon_disconnected:本地服务未启动")
}

/// Called after the service managers have stopped and signalled the listener.
pub(crate) async fn finish_shutdown() {
    let mut current = SERVICES.lock().await;
    if !current.as_ref().is_some_and(|s| s.hub.is_shutting_down()) {
        return;
    }
    if let Some(mut services) = current.take() {
        let _ = (&mut services.listener).await;
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::daemon::protocol::IpcMessage;
    use serde_json::json;

    #[tokio::test]
    async fn services_share_the_ui_pid_and_release_the_endpoint_on_exit() {
        let temp = tempfile::tempdir().unwrap();
        let paths = DaemonPaths::in_directory(temp.path().join("runtime")).unwrap();
        for _ in 0..2 {
            let lock = paths.acquire_lock().unwrap();
            let mut services = Services::start(paths.clone(), lock).await.unwrap();
            let (client, mut events) = IpcClient::connect_local(&services.hub, ClientRole::Ui)
                .await
                .unwrap();
            assert_eq!(client.hello_ok.pid, std::process::id());
            client.request("ui.attach", json!({})).await.unwrap();
            client
                .request("ui.set_visible", json!({"visible":false}))
                .await
                .unwrap();
            assert_eq!(activate_existing(&paths).await.unwrap(), std::process::id());
            let IpcMessage::Event { event, data } = events.recv().await.unwrap() else {
                panic!("missing window activation");
            };
            assert_eq!(event, "ui.command");
            assert_eq!(data["action"], "window.show");
            assert!(services.hub.state.read().await.ui_attached);
            let (a, b) = tokio::join!(
                client.request("daemon.shutdown", json!({})),
                client.request("daemon.shutdown", json!({}))
            );
            assert_ne!(
                a.is_ok(),
                b.is_ok(),
                "only one request can release the runtime"
            );
            assert!(client.request("sync.snapshot", json!({})).await.is_err());
            assert!(client.request("ui.attach", json!({})).await.is_err());
            assert!(client
                .request("forward.start", json!({"hostId":"h"}))
                .await
                .unwrap_err()
                .to_string()
                .contains("daemon_stopped"));
            (&mut services.listener).await.unwrap().unwrap();
            drop(services);
            assert!(!paths.token_file.exists());
            #[cfg(unix)]
            assert!(!std::path::Path::new(&paths.endpoint).exists());
        }
    }
}
