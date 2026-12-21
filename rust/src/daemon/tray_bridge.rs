//! Flat C ABI exported for native macOS/Windows/Linux daemon hosts without Flutter.
use std::{
    ffi::{c_char, c_void, CStr, CString},
    sync::Arc,
    thread,
    time::Duration,
};

use tokio::sync::oneshot;

use super::{
    ipc_server::{serve_ipc, DaemonHostCallbacks, DaemonHub, NoopHostCallbacks},
    paths::{DaemonLock, DaemonPaths, LockError},
    tray_menu::{TrayMenuItem, TrayMenuState},
};

#[repr(C)]
pub struct PagaTrayItem {
    pub parent_index: i32,
    pub id: *const c_char,
    pub label: *const c_char,
    pub kind: u8,
    pub enabled: bool,
    pub checked: bool,
}

#[repr(C)]
pub struct PagaTrayState {
    pub tooltip: *const c_char,
    pub has_active_services: bool,
    pub items: *const PagaTrayItem,
    pub item_count: usize,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct PagaDaemonCallbacks {
    pub ctx: *mut c_void,
    pub update_tray: Option<extern "C" fn(*mut c_void, *const PagaTrayState)>,
    pub set_background_mode: Option<extern "C" fn(*mut c_void, bool)>,
    pub copy_text: Option<extern "C" fn(*mut c_void, *const c_char) -> bool>,
    pub exit_loop: Option<extern "C" fn(*mut c_void)>,
}

struct NativeHostCallbacks {
    raw: PagaDaemonCallbacks,
}

// Native runners guarantee their callbacks marshal to their own UI thread when required.
unsafe impl Send for NativeHostCallbacks {}
unsafe impl Sync for NativeHostCallbacks {}

impl DaemonHostCallbacks for NativeHostCallbacks {
    fn update_tray(&self, state: &TrayMenuState) {
        let Some(callback) = self.raw.update_tray else {
            return;
        };
        let tooltip = CString::new(sanitize_c_string(&state.tooltip)).unwrap_or_default();
        let mut owned_strings: Vec<CString> = Vec::new();
        let mut flat_items: Vec<PagaTrayItem> = Vec::new();
        flatten_items(&state.items, -1, &mut owned_strings, &mut flat_items);

        let c_state = PagaTrayState {
            tooltip: tooltip.as_ptr(),
            has_active_services: state.has_active_services,
            items: if flat_items.is_empty() {
                std::ptr::null()
            } else {
                flat_items.as_ptr()
            },
            item_count: flat_items.len(),
        };
        callback(self.raw.ctx, &c_state);
    }

    fn set_background_mode(&self, active: bool) {
        if let Some(callback) = self.raw.set_background_mode {
            callback(self.raw.ctx, active);
        }
    }

    fn copy_text(&self, text: &str) -> bool {
        let Some(callback) = self.raw.copy_text else {
            return false;
        };
        let Ok(cstr) = CString::new(sanitize_c_string(text)) else {
            return false;
        };
        callback(self.raw.ctx, cstr.as_ptr())
    }

    fn exit_loop(&self) {
        if let Some(callback) = self.raw.exit_loop {
            callback(self.raw.ctx);
        }
    }
}

fn sanitize_c_string(input: &str) -> String {
    input.replace('\0', "")
}

fn flatten_items(
    items: &[TrayMenuItem],
    parent_index: i32,
    owned: &mut Vec<CString>,
    flat: &mut Vec<PagaTrayItem>,
) {
    for item in items {
        let my_index = flat.len() as i32;
        let id_ptr = match &item.id {
            Some(id) => {
                let cstr = CString::new(sanitize_c_string(id)).unwrap_or_default();
                let ptr = cstr.as_ptr();
                owned.push(cstr);
                ptr
            }
            None => std::ptr::null(),
        };
        let label_cstr = CString::new(sanitize_c_string(&item.label)).unwrap_or_default();
        let label_ptr = label_cstr.as_ptr();
        owned.push(label_cstr);
        flat.push(PagaTrayItem {
            parent_index,
            id: id_ptr,
            label: label_ptr,
            kind: item.kind as u8,
            enabled: item.enabled,
            checked: item.checked,
        });
        if !item.children.is_empty() {
            flatten_items(&item.children, my_index, owned, flat);
        }
    }
}

pub(crate) struct DaemonRuntimeHandle {
    runtime: tokio::runtime::Runtime,
    hub: Arc<DaemonHub>,
    paths: DaemonPaths,
    _lock: DaemonLock,
    worker: Option<thread::JoinHandle<()>>,
}

impl DaemonRuntimeHandle {
    fn start_with(callbacks: Arc<dyn DaemonHostCallbacks>) -> Option<Self> {
        let paths = DaemonPaths::resolve().ok()?;
        let lock = match paths.acquire_lock() {
            Ok(lock) => lock,
            Err(LockError::AlreadyRunning) => return None,
            Err(LockError::Other(err)) => {
                tracing::error!("daemon lock error: {err:#}");
                return None;
            }
        };
        let token = match paths.write_auth_token() {
            Ok(token) => token,
            Err(err) => {
                tracing::error!("daemon token error: {err:#}");
                return None;
            }
        };
        let runtime = match tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .thread_name("pagashell-daemon")
            .enable_all()
            .build()
        {
            Ok(rt) => rt,
            Err(err) => {
                paths.cleanup_runtime_files();
                tracing::error!("daemon runtime error: {err}");
                return None;
            }
        };

        let (shutdown_tx, shutdown_rx) = oneshot::channel();
        let (ready_tx, ready_rx) = oneshot::channel::<anyhow::Result<()>>();
        let hub = DaemonHub::new(callbacks, shutdown_tx);
        let server_hub = hub.clone();
        let server_paths = paths.clone();
        let handle = runtime.handle().clone();

        let worker = thread::Builder::new()
            .name("pagashell-daemon-main".into())
            .spawn(move || {
                handle.block_on(async move {
                    server_hub.refresh_tray().await;
                    let _ = ready_tx.send(Ok(()));
                    if let Err(err) =
                        serve_ipc(server_hub.clone(), server_paths, token, shutdown_rx).await
                    {
                        tracing::error!("daemon IPC server exited with error: {err:#}");
                        server_hub.trigger_shutdown().await;
                    }
                    server_hub.shutdown_services().await;
                });
            })
            .ok()?;

        if !matches!(ready_rx.blocking_recv(), Ok(Ok(()))) {
            paths.cleanup_runtime_files();
            return None;
        }

        Some(Self {
            runtime,
            hub,
            paths,
            _lock: lock,
            worker: Some(worker),
        })
    }

    fn shutdown(mut self) {
        self.runtime.block_on(async {
            self.hub.shutdown_services().await;
            self.hub.trigger_shutdown().await;
        });
        if let Some(worker) = self.worker.take() {
            let _ = worker.join();
        }
        self.runtime.shutdown_timeout(Duration::from_millis(200));
        self.paths.cleanup_runtime_files();
    }
}

#[no_mangle]
pub extern "system" fn pagashell_daemon_start(
    callbacks: *const PagaDaemonCallbacks,
) -> *mut c_void {
    let cb: Arc<dyn DaemonHostCallbacks> = if callbacks.is_null() {
        Arc::new(NoopHostCallbacks)
    } else {
        Arc::new(NativeHostCallbacks {
            raw: unsafe { *callbacks },
        })
    };
    match DaemonRuntimeHandle::start_with(cb) {
        Some(handle) => Box::into_raw(Box::new(handle)).cast(),
        None => std::ptr::null_mut(),
    }
}

#[no_mangle]
pub extern "system" fn pagashell_daemon_tray_activated(handle: *mut c_void) {
    if handle.is_null() {
        return;
    }
    let daemon = unsafe { &*(handle as *const DaemonRuntimeHandle) };
    let hub = daemon.hub.clone();
    daemon.runtime.spawn(async move {
        hub.handle_tray_activated().await;
    });
}

#[no_mangle]
pub extern "system" fn pagashell_daemon_tray_menu_selected(
    handle: *mut c_void,
    action_id: *const c_char,
) {
    if handle.is_null() || action_id.is_null() {
        return;
    }
    let Ok(action) = unsafe { CStr::from_ptr(action_id) }.to_str() else {
        return;
    };
    let action = action.to_owned();
    let daemon = unsafe { &*(handle as *const DaemonRuntimeHandle) };
    let hub = daemon.hub.clone();
    daemon.runtime.spawn(async move {
        hub.handle_tray_menu_selected(&action).await;
    });
}

#[no_mangle]
pub extern "system" fn pagashell_daemon_reopen_requested(handle: *mut c_void) {
    if handle.is_null() {
        return;
    }
    let daemon = unsafe { &*(handle as *const DaemonRuntimeHandle) };
    let hub = daemon.hub.clone();
    daemon.runtime.spawn(async move {
        hub.handle_reopen_requested().await;
    });
}

#[no_mangle]
pub extern "system" fn pagashell_daemon_request_quit(handle: *mut c_void) {
    if handle.is_null() {
        return;
    }
    let daemon = unsafe { &*(handle as *const DaemonRuntimeHandle) };
    let hub = daemon.hub.clone();
    daemon.runtime.spawn(async move {
        hub.handle_tray_menu_selected(super::tray_menu::ACTION_QUIT)
            .await;
    });
}

#[no_mangle]
pub extern "system" fn pagashell_daemon_stop(handle: *mut c_void) {
    if handle.is_null() {
        return;
    }
    let daemon = unsafe { Box::from_raw(handle as *mut DaemonRuntimeHandle) };
    daemon.shutdown();
}

#[no_mangle]
pub extern "system" fn pagashell_daemon_main() -> isize {
    let (done_tx, done_rx) = std::sync::mpsc::channel::<()>();
    struct HeadlessCallbacks(std::sync::Mutex<Option<std::sync::mpsc::Sender<()>>>);
    impl DaemonHostCallbacks for HeadlessCallbacks {
        fn update_tray(&self, _state: &TrayMenuState) {}
        fn set_background_mode(&self, _active: bool) {}
        fn copy_text(&self, _text: &str) -> bool {
            false
        }
        fn exit_loop(&self) {
            if let Ok(mut guard) = self.0.lock() {
                if let Some(tx) = guard.take() {
                    let _ = tx.send(());
                }
            }
        }
    }

    let cb = Arc::new(HeadlessCallbacks(std::sync::Mutex::new(Some(done_tx))));
    let Some(handle) = DaemonRuntimeHandle::start_with(cb) else {
        return 1;
    };
    let hub_sig = handle.hub.clone();
    handle.runtime.spawn(async move {
        let _ = tokio::signal::ctrl_c().await;
        hub_sig.trigger_shutdown().await;
    });
    let _ = done_rx.recv();
    handle.shutdown();
    0
}
