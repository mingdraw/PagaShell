//! Session processes for RDP (direct and gateway) and VNC. The renderer
//! and credential approval remain in the app. No shared native session state crosses the pipe.
mod rpc;
mod wire;

mod entry;
mod session;
#[cfg(unix)]
pub(crate) mod unix_handles;
#[cfg(windows)]
pub(crate) mod windows_handles;

pub(crate) use session::{get, get_vnc, open, open_vnc, remove, remove_vnc};
#[cfg(unix)]
use unix_handles as handles;
#[cfg(windows)]
use windows_handles as handles;
