use std::sync::Arc;

use anyhow::Result;
use tun_rs::{AsyncDevice, DeviceBuilder, SyncDevice};

fn make_builder(iface: &str, mtu: u16) -> Result<DeviceBuilder> {
    let builder = DeviceBuilder::new().name(iface).mtu(mtu);

    #[cfg(not(windows))]
    let builder = builder.inherit_enable_state();

    #[cfg(target_os = "macos")]
    let builder = builder.with(|opt| {
        opt.associate_route(false).packet_information(false);
    });

    #[cfg(target_os = "linux")]
    let builder = builder.with(|opt| {
        opt.packet_information(false);
    });

    #[cfg(windows)]
    let builder = {
        let exe = std::env::current_exe()?;
        let dll = exe
            .parent()
            .ok_or_else(|| anyhow::anyhow!("missing executable parent directory"))?
            .join("wintun.dll");
        let dll_str = dll.to_string_lossy().into_owned();
        // On Windows, `tun-rs` starts the Wintun ring session (`WintunStartSession`)
        // only when the device is explicitly enabled; otherwise OperStatus stays down
        // and recv/send fail with "The interface has been disabled".
        builder.enable(true).with(move |opt| {
            opt.wintun_file(dll_str.clone())
                .wintun_log(false)
                .delete_driver(false);
        })
    };

    Ok(builder)
}

pub fn open_sync(iface: &str, mtu: u16) -> Result<SyncDevice> {
    let device = make_builder(iface, mtu)?.build_sync()?;
    Ok(device)
}

pub fn open_async(iface: &str, mtu: u16) -> Result<Arc<AsyncDevice>> {
    let device = make_builder(iface, mtu)?.build_async()?;
    Ok(Arc::new(device))
}
