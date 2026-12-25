use std::net::IpAddr;
use std::str::FromStr;

use anyhow::{bail, Result};
use ipnet::IpNet;

use crate::config::{prefixes, unmap_ip, Plan};
#[cfg(target_os = "macos")]
use darwin::system_endpoints;
#[cfg(target_os = "linux")]
use linux::system_endpoints;
#[cfg(windows)]
use windows::system_endpoints;

#[cfg(unix)]
mod unix;
#[cfg(unix)]
pub use unix::{
    create_installation_file, ensure_installation_root, finalize_staged_directory,
    installation_environment, installation_files, installation_root, installed_driver_matches,
    installed_helper_name, is_installation_administrator, list_interfaces, lock_network,
    reset_signal_state, route_interfaces, stage_installation, verify_driver,
    verify_installation_directory, verify_installation_file, verify_installation_root, NetworkLock,
};

#[cfg(target_os = "macos")]
mod darwin;
#[cfg(target_os = "macos")]
pub use darwin::{
    bind_original_socket, check_dns, choose_interface, configure_dns, configure_interface,
    configure_routes, read_routes, recover_network, route_interface, verify_dns, DnsUndo,
    RouteUndo,
};

#[cfg(target_os = "linux")]
mod linux;
#[cfg(target_os = "linux")]
pub use linux::{
    bind_original_socket, check_dns, choose_interface, configure_dns, configure_interface,
    configure_routes, read_routes, recover_network, route_interface, verify_dns, DnsUndo,
    RouteUndo,
};

#[cfg(windows)]
mod windows;
#[cfg(windows)]
pub use windows::{
    bind_original_socket, check_dns, choose_interface, configure_dns, configure_interface,
    configure_routes, create_installation_file, ensure_installation_root,
    finalize_staged_directory, installation_environment, installation_files, installation_root,
    installed_driver_matches, installed_helper_name, is_installation_administrator,
    list_interfaces, lock_network, read_routes, recover_network, route_interface, route_interfaces,
    stage_installation, verify_dns, verify_driver, verify_installation_directory,
    verify_installation_file, verify_installation_root, DnsUndo, NetworkLock, RouteUndo,
};

#[derive(Debug, Clone)]
pub struct NetInterface {
    pub name: String,
    pub index: u32,
    pub up: bool,
    pub loopback: bool,
    pub addrs: Vec<IpAddr>,
    #[cfg(windows)]
    pub dns_servers: Vec<IpAddr>,
}

/// A rule covering the system resolver or original proxy also captures
/// unrelated requests made through it. Keep the service addresses for
/// adapter selection too. A proxy may be reachable via a default route only.
pub async fn check_rule_services(plan: &Plan, limit: std::time::Duration) -> Result<Vec<IpAddr>> {
    let mut services = Vec::new();
    let endpoints = system_endpoints(limit).await?;
    let deadline = std::time::Instant::now() + limit.min(std::time::Duration::from_secs(2));
    for host in endpoints {
        let host = host.trim_end_matches('.').to_ascii_lowercase();
        if let Ok(ip) = host.parse::<IpAddr>() {
            services.push(unmap_ip(ip));
        } else if !plan.global && plan.matches_name(&host) {
            bail!("rule overlaps the system proxy hostname");
        } else if host != "localhost" && crate::config::is_valid_domain(&host) {
            let lookup = tokio::net::lookup_host((host.as_str(), 0));
            let remaining = deadline.saturating_duration_since(std::time::Instant::now());
            if let Ok(Ok(ips)) = tokio::time::timeout(remaining, lookup).await {
                services.extend(ips.map(|addr| unmap_ip(addr.ip())));
            }
        }
    }
    if !plan.global
        && prefixes(&plan.routes)
            .iter()
            .any(|route| services.iter().any(|ip| route.contains(ip)))
    {
        bail!("rule overlaps a system network service");
    }
    Ok(services)
}

pub fn interface_by_name(name: &str) -> Result<NetInterface> {
    let list = list_interfaces()?;
    if let Some(exact) = list.iter().find(|iface| iface.name == name) {
        return Ok(exact.clone());
    }
    #[cfg(windows)]
    if let Some(folded) = list
        .iter()
        .find(|iface| iface.name.eq_ignore_ascii_case(name))
    {
        return Ok(folded.clone());
    }
    bail!("interface not found: {name}")
}

pub fn interface_by_index(index: u32) -> Result<NetInterface> {
    list_interfaces()?
        .into_iter()
        .find(|iface| iface.index == index)
        .ok_or_else(|| anyhow::anyhow!("interface index not found: {index}"))
}

#[cfg_attr(windows, allow(dead_code))]
pub fn contains_address(output: &str, block: IpNet) -> bool {
    output
        .split_whitespace()
        .any(|field| IpAddr::from_str(field).is_ok_and(|ip| block.contains(&ip)))
}

#[cfg(unix)]
pub async fn run_unix_command(
    limit: std::time::Duration,
    program: &str,
    args: &[&str],
) -> Result<Vec<u8>> {
    use std::io::{self, Read};
    use std::process::{Child, Command, ExitStatus, Stdio};
    use std::sync::atomic::{AtomicBool, Ordering};
    use std::sync::{Arc, Mutex};
    use std::time::Duration;
    use tokio::time::timeout;

    if limit.is_zero() {
        bail!("command timed out: {program}");
    }

    #[cfg(all(test, target_os = "macos"))]
    if let Some(result) = crate::route_tests::command(program, args) {
        return result;
    }

    // Use std::process::Command + try_wait on a blocking thread rather than
    // tokio::process::Command so child reaping never depends on SIGCHLD delivery
    // (macOS authtrampoline/XPC can start helpers with SIGCHLD masked).
    let mut child = Command::new(program)
        .args(args)
        .env_clear()
        .env("PATH", "/usr/sbin:/usr/bin:/sbin:/bin")
        .env("LC_ALL", "C")
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()?;
    let mut stdout = child
        .stdout
        .take()
        .ok_or_else(|| anyhow::anyhow!("missing stdout pipe: {program}"))?;

    let child_slot: Arc<Mutex<Option<Child>>> = Arc::new(Mutex::new(Some(child)));
    let cancelled = Arc::new(AtomicBool::new(false));

    struct KillOnDrop {
        child: Arc<Mutex<Option<Child>>>,
        cancelled: Arc<AtomicBool>,
    }

    impl Drop for KillOnDrop {
        fn drop(&mut self) {
            self.cancelled.store(true, Ordering::Release);
            if let Ok(mut guard) = self.child.lock() {
                if let Some(child) = guard.as_mut() {
                    let _ = child.kill();
                }
            }
        }
    }

    let guard = KillOnDrop {
        child: child_slot.clone(),
        cancelled: cancelled.clone(),
    };

    let task_child = child_slot.clone();
    let task_cancelled = cancelled.clone();
    let wait_fut = tokio::task::spawn_blocking(move || -> io::Result<(ExitStatus, Vec<u8>)> {
        let mut buf = Vec::new();
        let read_res = stdout.read_to_end(&mut buf);
        loop {
            let exited = {
                let mut slot = task_child
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner);
                let Some(child) = slot.as_mut() else {
                    return Err(io::Error::new(
                        io::ErrorKind::Interrupted,
                        "command cancelled",
                    ));
                };
                if let Some(status) = child.try_wait()? {
                    *slot = None;
                    Some(status)
                } else if task_cancelled.load(Ordering::Acquire) {
                    let _ = child.kill();
                    let status = child.wait()?;
                    *slot = None;
                    Some(status)
                } else {
                    None
                }
            };
            if let Some(status) = exited {
                read_res?;
                return Ok((status, buf));
            }
            std::thread::sleep(Duration::from_millis(2));
        }
    });

    let result = timeout(limit, wait_fut).await;
    drop(guard);

    let (status, output) = match result {
        Ok(Ok(Ok(pair))) => pair,
        Ok(Ok(Err(err))) => return Err(err.into()),
        Ok(Err(err)) => return Err(err.into()),
        Err(_) => bail!("command timed out: {program}"),
    };
    if !status.success() {
        bail!("command failed ({status}): {program}");
    }
    Ok(output)
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use std::net::{IpAddr, Ipv4Addr};
    use std::time::{Duration, Instant};

    #[tokio::test]
    async fn run_unix_command_succeeds_when_sigchld_is_masked() {
        // Run inside an isolated OS thread with SIGCHLD blocked to simulate
        // macOS authtrampoline/XPC inheriting a masked signal set.
        let handle = std::thread::spawn(|| {
            unsafe {
                let mut set: libc::sigset_t = std::mem::zeroed();
                libc::sigemptyset(&mut set);
                libc::sigaddset(&mut set, libc::SIGCHLD);
                assert_eq!(
                    libc::pthread_sigmask(libc::SIG_BLOCK, &set, std::ptr::null_mut()),
                    0
                );
            }
            let rt = tokio::runtime::Builder::new_current_thread()
                .enable_all()
                .build()
                .expect("runtime");
            rt.block_on(async {
                let out = run_unix_command(Duration::from_secs(2), "/bin/echo", &["ok"])
                    .await
                    .expect("command should finish without SIGCHLD delivery");
                assert_eq!(out, b"ok\n");
            });
        });
        handle.join().expect("thread should complete cleanly");
    }

    #[test]
    fn reset_signal_state_unblocks_child_and_termination_signals() {
        let handle = std::thread::spawn(|| {
            unsafe {
                let mut set: libc::sigset_t = std::mem::zeroed();
                libc::sigemptyset(&mut set);
                libc::sigaddset(&mut set, libc::SIGCHLD);
                libc::sigaddset(&mut set, libc::SIGTERM);
                assert_eq!(
                    libc::pthread_sigmask(libc::SIG_BLOCK, &set, std::ptr::null_mut()),
                    0
                );
            }

            reset_signal_state();

            unsafe {
                let mut current: libc::sigset_t = std::mem::zeroed();
                assert_eq!(
                    libc::pthread_sigmask(libc::SIG_SETMASK, std::ptr::null(), &mut current),
                    0
                );
                assert_eq!(libc::sigismember(&current, libc::SIGCHLD), 0);
                assert_eq!(libc::sigismember(&current, libc::SIGTERM), 0);
            }
        });
        handle.join().expect("signal reset thread");
    }

    #[tokio::test]
    async fn run_unix_command_enforces_timeout() {
        let started = Instant::now();
        let res = run_unix_command(Duration::from_millis(120), "/bin/sleep", &["5"]).await;
        assert!(res.is_err(), "sleep should time out");
        assert!(
            started.elapsed() < Duration::from_secs(2),
            "timed-out command took too long: {:?}",
            started.elapsed()
        );
    }

    #[test]
    fn list_interfaces_includes_loopback_ipv4() {
        let interfaces = list_interfaces().expect("list_interfaces");
        assert!(
            interfaces.iter().any(|iface| {
                iface.loopback && iface.up && iface.addrs.contains(&IpAddr::V4(Ipv4Addr::LOCALHOST))
            }),
            "expected an active loopback interface with 127.0.0.1"
        );
    }
}
