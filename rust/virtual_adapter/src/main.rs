mod config;
mod dns;
#[cfg(windows)]
mod elevation;
mod install;
#[cfg(target_os = "macos")]
mod mac_proxy;
#[cfg(target_os = "macos")]
mod mac_service;
mod packet;
mod platform;
mod tun_device;
mod underlay;

use std::collections::{HashMap, HashSet};
use std::fs;
use std::io::Write;
use std::net::IpAddr;
use std::process::ExitCode;
use std::str::FromStr;
use std::time::{Duration, Instant};

use anyhow::{bail, Result};
use ipnet::IpNet;
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::net::TcpStream;
use tokio::sync::mpsc;
use tokio::time::timeout;
use tokio_util::sync::CancellationToken;

use crate::config::{
    capture_routes, choose_addresses, is_valid_token, plan_compatible_with_addresses, prefixes,
    route_samples, AddressSet, HostRoute, Plan,
};
use crate::packet::{PacketPlane, StackHandle};
use crate::platform::{DnsUndo, NetworkLock, RouteUndo};
use crate::underlay::{
    original_control_routes, verify_route_selection, OriginalDirectDialer, SAMPLE4, SAMPLE6,
};

fn main() -> ExitCode {
    #[cfg(unix)]
    platform::reset_signal_state();

    let args: Vec<String> = std::env::args().collect();
    if args.len() == 2 {
        match args[1].as_str() {
            #[cfg(windows)]
            "request-elevation" => std::process::exit(elevation::request()),
            "installation-status" => match install::inspect_installation() {
                Ok(status) => {
                    if serde_json::to_writer(std::io::stdout(), &status).is_ok()
                        && std::io::stdout().write_all(b"\n").is_ok()
                    {
                        return ExitCode::SUCCESS;
                    }
                    return ExitCode::FAILURE;
                }
                Err(err) => {
                    eprintln!("{err}");
                    return ExitCode::FAILURE;
                }
            },
            action @ ("install" | "uninstall" | "install-proxy")
                if action != "install-proxy" || cfg!(target_os = "macos") =>
            {
                match install::change_installation(action) {
                    Ok(()) => return ExitCode::SUCCESS,
                    Err(err) => {
                        eprintln!("{err}");
                        return ExitCode::FAILURE;
                    }
                }
            }
            "probe-installation" => match install::probe_installation() {
                Ok(()) => return ExitCode::SUCCESS,
                Err(err) => {
                    eprintln!("{err}");
                    return ExitCode::FAILURE;
                }
            },
            _ => {}
        }
    }

    let runtime = match tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()
    {
        Ok(rt) => rt,
        Err(_) => return ExitCode::FAILURE,
    };
    let res = runtime.block_on(async {
        #[cfg(target_os = "macos")]
        if args.get(1).map(String::as_str) == Some("mac-service") {
            return mac_service::run(&args[2..]).await;
        }
        run(&args[1..]).await
    });
    runtime.shutdown_timeout(Duration::from_millis(500));
    if res.is_ok() {
        ExitCode::SUCCESS
    } else {
        ExitCode::FAILURE
    }
}

struct ActiveResources<D = DnsUndo, R = RouteUndo> {
    proxy_exceptions: bool,
    undo_dns: Option<D>,
    undo_routes: Option<R>,
    stack: Option<StackHandle>,
    device: Option<std::sync::Arc<tun_rs::AsyncDevice>>,
    darwin_owner_file: Option<String>,
    _lock: Option<NetworkLock>,
}

struct CancelOnDrop {
    run: CancellationToken,
    reader: CancellationToken,
}

impl Drop for CancelOnDrop {
    fn drop(&mut self) {
        self.run.cancel();
        self.reader.cancel();
    }
}

impl<D, R> ActiveResources<D, R> {
    fn new() -> Self {
        Self {
            proxy_exceptions: false,
            undo_dns: None,
            undo_routes: None,
            stack: None,
            device: None,
            darwin_owner_file: None,
            _lock: None,
        }
    }

    async fn rollback_with<FE, FutE>(
        &mut self,
        clear_exceptions: FE,
        mut run_dns_undo: impl for<'a> FnMut(&'a D) -> futures_util::future::BoxFuture<'a, Result<()>>,
        mut run_route_undo: impl for<'a> FnMut(&'a R) -> futures_util::future::BoxFuture<'a, Result<()>>,
    ) -> Result<()>
    where
        FE: FnOnce() -> FutE,
        FutE: std::future::Future<Output = Result<()>>,
    {
        let mut first_err: Option<anyhow::Error> = None;
        let mut record = |err: anyhow::Error| {
            if first_err.is_none() {
                first_err = Some(err);
            }
        };

        if self.proxy_exceptions {
            match clear_exceptions().await {
                Ok(()) => self.proxy_exceptions = false,
                Err(err) => record(err),
            }
        }
        if let Some(dns) = self.undo_dns.as_ref() {
            match run_dns_undo(dns).await {
                Ok(()) => self.undo_dns = None,
                Err(err) => record(err),
            }
        }
        if let Some(routes) = self.undo_routes.as_ref() {
            match run_route_undo(routes).await {
                Ok(()) => self.undo_routes = None,
                Err(err) => record(err),
            }
        }
        if let Some(handle) = self.stack.take() {
            handle.shutdown().await;
        }
        self.device = None;
        if let Some(owner_file) = self.darwin_owner_file.as_ref() {
            match fs::remove_file(owner_file) {
                Ok(()) => self.darwin_owner_file = None,
                Err(err) if err.kind() == std::io::ErrorKind::NotFound => {
                    self.darwin_owner_file = None
                }
                Err(err) => record(err.into()),
            }
        }
        if let Some(err) = first_err {
            return Err(err);
        }
        Ok(())
    }
}

impl ActiveResources {
    async fn rollback(&mut self) -> Result<()> {
        let limit = Duration::from_secs(10);
        #[cfg(target_os = "macos")]
        let clear_exceptions = || mac_proxy::clear_exceptions();
        #[cfg(not(target_os = "macos"))]
        let clear_exceptions = || async { Ok(()) };

        self.rollback_with(
            clear_exceptions,
            |undo_dns| Box::pin(undo_dns.undo(limit)),
            |undo_routes| Box::pin(undo_routes.undo(limit)),
        )
        .await
    }
}

async fn send_line(writer: &mut (impl tokio::io::AsyncWrite + Unpin), line: &str) {
    let msg = format!("{line}\n");
    let _ = timeout(Duration::from_secs(2), async {
        let _ = writer.write_all(msg.as_bytes()).await;
        let _ = writer.flush().await;
    })
    .await;
}

struct ActiveState {
    plan: Plan,
    addresses: AddressSet,
    iface: String,
    baseline_routes: Vec<HostRoute>,
    applied_routes: Vec<String>,
    control_routes: HashMap<String, String>,
    plane: std::sync::Arc<PacketPlane>,
}

enum ControlCmd {
    Stop,
    Reconfigure(String),
    #[cfg(target_os = "macos")]
    RefreshProxy,
}

async fn run(args: &[String]) -> Result<()> {
    if args.len() != 3 || !is_valid_token(&args[1]) || !is_valid_token(&args[2]) {
        bail!("invalid launch parameters");
    }
    let port: u16 = args[0]
        .parse()
        .ok()
        .filter(|&p| p >= 1)
        .ok_or_else(|| anyhow::anyhow!("invalid control port"))?;
    let worker_token = &args[1];
    let app_token = &args[2];

    let stream = timeout(
        Duration::from_secs(5),
        TcpStream::connect(("127.0.0.1", port)),
    )
    .await??;
    let signal = CancellationToken::new();
    spawn_signal_watcher(signal.clone());
    run_connection(stream, worker_token, app_token, signal).await
}

async fn run_connection(
    stream: impl tokio::io::AsyncRead + tokio::io::AsyncWrite + Unpin + Send + 'static,
    worker_token: &str,
    app_token: &str,
    signal_cancel: CancellationToken,
) -> Result<()> {
    let (read_half, mut write_half) = tokio::io::split(stream);
    send_line(&mut write_half, worker_token).await;

    let mut reader = BufReader::new(read_half);
    let mut plan_line = String::new();
    let read_ok = timeout(
        Duration::from_secs(8),
        read_bounded_line(&mut reader, &mut plan_line, 1 << 20),
    )
    .await;
    let mut plan = match read_ok {
        Ok(Ok(true)) => match serde_json::from_str::<Plan>(&plan_line) {
            Ok(p) => p,
            Err(_) => {
                send_line(&mut write_half, "rejected").await;
                bail!("invalid control request");
            }
        },
        _ => {
            send_line(&mut write_half, "rejected").await;
            bail!("invalid control request");
        }
    };
    if plan.token != app_token || plan.validate(cfg!(windows)).is_err() {
        send_line(&mut write_half, "rejected").await;
        bail!("invalid control request");
    }

    let run_cancel = signal_cancel.child_token();
    let reader_cancel = CancellationToken::new();
    let _cancel_on_exit = CancelOnDrop {
        run: run_cancel.clone(),
        reader: reader_cancel.clone(),
    };

    let (stop_tx, mut stop_rx) = mpsc::channel::<()>(4);
    let (cmd_tx, mut cmd_rx) = mpsc::channel::<ControlCmd>(8);
    #[cfg(target_os = "macos")]
    if !plan.restore {
        mac_proxy::watch_proxy(cmd_tx.clone(), run_cancel.clone());
    }
    let disconnected = CancellationToken::new();
    {
        let run_cancel = run_cancel.clone();
        let reader_cancel = reader_cancel.clone();
        let disconnected = disconnected.clone();
        tokio::spawn(async move {
            let mut line = String::new();
            loop {
                line.clear();
                let read_res = tokio::select! {
                    biased;
                    _ = reader_cancel.cancelled() => break,
                    res = read_bounded_line(&mut reader, &mut line, 1 << 20) => res,
                };
                match read_res {
                    Ok(true) => {
                        let trimmed = line.trim_end_matches(['\r', '\n']);
                        if trimmed == "stop" {
                            let _ = stop_tx.try_send(());
                            let _ = cmd_tx.try_send(ControlCmd::Stop);
                            run_cancel.cancel();
                        } else if let Some(payload) = trimmed.strip_prefix("reconfigure ") {
                            let _ = cmd_tx
                                .send(ControlCmd::Reconfigure(payload.to_owned()))
                                .await;
                        }
                    }
                    _ => break,
                }
            }
            disconnected.cancel();
            run_cancel.cancel();
        });
    }

    let mut resources = ActiveResources::new();
    let mut active: Option<ActiveState> = None;
    let result = tokio::select! {
        biased;
        _ = run_cancel.cancelled() => "failed",
        res = timeout(Duration::from_secs(55), start_adapter(&plan, &mut resources, &mut active)) => {
            match res {
                Ok(code) => code,
                Err(_) => {
                    eprintln!("start_adapter: timed out after 55s");
                    "failed"
                }
            }
        }
    };

    send_line(&mut write_half, result).await;
    if plan.restore {
        return Ok(());
    }
    if result == "ready" {
        let plane_cancel = active.as_ref().map(|s| s.plane.cancel.clone());
        while !run_cancel.is_cancelled() {
            tokio::select! {
                biased;
                _ = run_cancel.cancelled() => break,
                _ = async {
                    match plane_cancel.as_ref() {
                        Some(c) => c.cancelled().await,
                        None => std::future::pending().await,
                    }
                } => break,
                cmd = cmd_rx.recv() => match cmd {
                    Some(ControlCmd::Reconfigure(raw)) => {
                        let reply = if let Some(state) = active.as_mut() {
                            let Some(reply) = reconfigure_adapter(
                                &raw, app_token, state, &mut resources, &run_cancel,
                            ).await else {
                                break;
                            };
                            reply
                        } else {
                            "reconfigure-failed:failed"
                        };
                        send_line(&mut write_half, reply).await;
                    }
                    Some(ControlCmd::Stop) | None => break,
                    #[cfg(target_os = "macos")]
                    Some(ControlCmd::RefreshProxy) => {
                        if let Some(state) = active.as_ref().filter(|s| s.plan.standalone_rules) {
                            if let Some(Err(_)) = run_cancel.run_until_cancelled(
                                mac_proxy::sync_exceptions(&state.plan)
                            ).await {
                                eprintln!("could not refresh manual proxy exceptions");
                            }
                        }
                    }
                }
            }
        }
    }

    // Consume the stop command that triggered this attempt. A later
    // command explicitly retries if the platform could not undo DNS.
    let _ = stop_rx.try_recv();
    loop {
        if resources.rollback().await.is_ok() {
            send_line(&mut write_half, "stopped").await;
            return Ok(());
        }
        send_line(&mut write_half, "restore-failed").await;
        tokio::select! {
            biased;
            _ = signal_cancel.cancelled() => {
                let _ = resources.rollback().await;
                return Ok(());
            }
            _ = disconnected.cancelled() => {
                let _ = resources.rollback().await;
                return Ok(());
            }
            item = stop_rx.recv() => {
                if item.is_none() {
                    let _ = resources.rollback().await;
                    return Ok(());
                }
            }
        }
    }
}

async fn read_bounded_line<R: tokio::io::AsyncBufRead + Unpin>(
    reader: &mut R,
    out: &mut String,
    limit: usize,
) -> Result<bool> {
    let mut bytes = Vec::new();
    loop {
        let buf = reader.fill_buf().await?;
        if buf.is_empty() {
            if bytes.is_empty() {
                return Ok(false);
            }
            break;
        }
        if let Some(pos) = buf.iter().position(|&b| b == b'\n') {
            if bytes.len() + pos + 1 > limit {
                bail!("control line too large");
            }
            bytes.extend_from_slice(&buf[..=pos]);
            reader.consume(pos + 1);
            break;
        }
        if bytes.len() + buf.len() > limit {
            bail!("control line too large");
        }
        let len = buf.len();
        bytes.extend_from_slice(buf);
        reader.consume(len);
    }
    *out = String::from_utf8(bytes)?;
    Ok(true)
}

fn spawn_signal_watcher(cancel: CancellationToken) {
    tokio::spawn(async move {
        #[cfg(unix)]
        {
            use tokio::signal::unix::{signal, SignalKind};
            let mut sigterm = signal(SignalKind::terminate()).ok();
            tokio::select! {
                _ = tokio::signal::ctrl_c() => {}
                _ = async {
                    if let Some(ref mut s) = sigterm {
                        let _ = s.recv().await;
                    } else {
                        std::future::pending::<()>().await;
                    }
                } => {}
            }
        }
        #[cfg(not(unix))]
        {
            let _ = tokio::signal::ctrl_c().await;
        }
        cancel.cancel();
    });
}

async fn start_adapter(
    plan: &Plan,
    resources: &mut ActiveResources,
    active_out: &mut Option<ActiveState>,
) -> &'static str {
    let deadline = Instant::now() + Duration::from_secs(55);
    let rem = || deadline.saturating_duration_since(Instant::now());

    let lock = match lock_for_plan(plan.restore, rem()).await {
        Ok(lock) => lock,
        Err(_) => return "conflict",
    };
    resources._lock = Some(lock);

    if plan.restore {
        return match platform::recover_network(plan, rem()).await {
            Ok(()) => "stopped",
            Err(_) => "restore-failed",
        };
    }

    #[cfg(target_os = "macos")]
    if mac_proxy::clear_exceptions().await.is_err() {
        return "proxy-bypass";
    }

    let current = match platform::read_routes(rem()).await {
        Ok(routes) => routes,
        Err(err) => {
            eprintln!("start_adapter: read_routes failed: {err}");
            return "failed";
        }
    };
    let Some(addresses) = choose_addresses(plan, &current) else {
        eprintln!("start_adapter: choose_addresses conflict");
        return "conflict";
    };
    let routes = match capture_routes(plan, addresses, &current) {
        Ok(routes) => routes,
        Err(err) => {
            eprintln!("start_adapter: capture_routes conflict: {err}");
            return "conflict";
        }
    };
    let direct = match OriginalDirectDialer::discover(&current, rem()).await {
        Ok(dialer) => dialer,
        Err(err) => {
            eprintln!("start_adapter: original_direct_dialer conflict: {err}");
            return "conflict";
        }
    };
    let control_routes = match original_control_routes(&plan.control_ips, rem()).await {
        Ok(map) => map,
        Err(err) => {
            eprintln!("start_adapter: original_control_routes conflict: {err}");
            return "conflict";
        }
    };
    let iface = match platform::choose_interface(plan.interface_id()) {
        Ok(name) => name,
        Err(err) => {
            eprintln!("start_adapter: choose_interface failed: {err}");
            return "failed";
        }
    };
    let probe = plan.probe_domain();
    if plan.has_dns() {
        if let Err(err) = platform::check_dns(plan, &probe, rem()).await {
            eprintln!("start_adapter: check_dns conflict: {err}");
            return "conflict";
        }
    }

    #[cfg(target_os = "macos")]
    {
        match write_darwin_owner(plan, addresses, &iface) {
            Ok(path) => resources.darwin_owner_file = Some(path),
            Err(err) => {
                eprintln!("start_adapter: write_darwin_owner failed: {err}");
                return "failed";
            }
        }
    }

    let driver_guard = match platform::verify_driver() {
        Ok(guard) => guard,
        Err(err) => {
            eprintln!("start_adapter: verify_driver failed: {err}");
            return "driver";
        }
    };
    let opened = tun_device::open_async(&iface, 1500);
    drop(driver_guard);
    let device = match opened {
        Ok(dev) => dev,
        Err(err) => {
            eprintln!("start_adapter: open_async failed: {err}");
            return "driver";
        }
    };
    let actual_name = device.name().unwrap_or_default();
    resources.device = Some(device.clone());

    if !actual_name.eq_ignore_ascii_case(&iface) {
        eprintln!("start_adapter: interface name mismatch: expected={iface} actual={actual_name}");
        return "failed";
    }
    if let Err(err) = platform::configure_interface(&iface, addresses, rem()).await {
        eprintln!("start_adapter: configure_interface failed: {err}");
        return "failed";
    }
    if let Err(err) = wait_for_interface(addresses, &iface, rem()).await {
        eprintln!("start_adapter: wait_for_interface failed: {err}");
        return "failed";
    }

    let plane = PacketPlane::new(plan.clone(), addresses, direct);
    let stack = match plane.clone().attach_device(device) {
        Ok(handle) => handle,
        Err(err) => {
            eprintln!("start_adapter: attach_device failed: {err}");
            return "failed";
        }
    };
    resources.stack = Some(stack);

    let route_res =
        platform::configure_routes(&iface, &routes, rem(), &mut resources.undo_routes).await;
    if let Err(err) = route_res {
        eprintln!("start_adapter: configure_routes conflict: {err}");
        return "conflict";
    }

    if let Err(err) = wait_for_routes(
        &iface,
        &routes,
        plan,
        addresses,
        &current,
        &control_routes,
        rem(),
    )
    .await
    {
        eprintln!("start_adapter: wait_for_routes failed: {err}");
        return "failed";
    }

    if plan.has_dns() {
        let dns_res = platform::configure_dns(
            plan,
            &probe,
            &iface,
            addresses.dns,
            rem(),
            &mut resources.undo_dns,
        )
        .await;
        if let Err(err) = dns_res {
            eprintln!("start_adapter: configure_dns failed: {err}");
            return "dns";
        }
        if !wait_for_dns(plan, &probe, addresses, rem()).await {
            eprintln!("start_adapter: wait_for_dns failed");
            return "dns";
        }
    }

    #[cfg(target_os = "macos")]
    {
        resources.proxy_exceptions = true;
        if mac_proxy::sync_exceptions(plan).await.is_err() {
            return "proxy-bypass";
        }
    }

    *active_out = Some(ActiveState {
        plan: plan.clone(),
        addresses,
        iface,
        baseline_routes: current,
        applied_routes: routes,
        control_routes,
        plane,
    });
    "ready"
}

fn route_delta(old_routes: &[String], new_routes: &[String]) -> (Vec<String>, Vec<String>) {
    let old_set: HashSet<IpNet> = prefixes(old_routes).into_iter().collect();
    let new_set: HashSet<IpNet> = prefixes(new_routes).into_iter().collect();
    let to_add: Vec<String> = new_routes
        .iter()
        .filter(|r| IpNet::from_str(r).is_ok_and(|p| !old_set.contains(&p.trunc())))
        .cloned()
        .collect();
    let to_remove: Vec<String> = old_routes
        .iter()
        .filter(|r| IpNet::from_str(r).is_ok_and(|p| !new_set.contains(&p.trunc())))
        .cloned()
        .collect();
    (to_add, to_remove)
}

async fn restore_route_delta(
    iface: &str,
    undo_routes: &mut Option<RouteUndo>,
    added: &[String],
    removed: &[String],
    limit: Duration,
) {
    if !removed.is_empty() {
        let mut restored_undo = None;
        let _ = platform::configure_routes(iface, removed, limit, &mut restored_undo).await;
        if let (Some(undo), Some(restored)) = (undo_routes.as_mut(), restored_undo) {
            undo.merge(restored);
        }
    }
    if !added.is_empty() {
        if let Some(undo) = undo_routes.as_mut() {
            let _ = undo.remove_routes(added, limit).await;
        }
    }
}

// None means stop was requested. Only interrupt read-only probes. Let each
// network change finish and record its undo before handing off to rollback.
async fn reconfigure_adapter(
    raw_json: &str,
    app_token: &str,
    active: &mut ActiveState,
    resources: &mut ActiveResources,
    stop: &CancellationToken,
) -> Option<&'static str> {
    let deadline = Instant::now() + Duration::from_secs(45);
    let rem = || deadline.saturating_duration_since(Instant::now());

    let Ok(mut next_plan) = serde_json::from_str::<Plan>(raw_json) else {
        return Some("reconfigure-failed:invalid");
    };
    if next_plan.token != app_token
        || next_plan.id != active.plan.id
        || next_plan.restore
        || next_plan.port != active.plan.port
        || next_plan.validate(cfg!(windows)).is_err()
    {
        return Some("reconfigure-failed:invalid");
    }
    if !plan_compatible_with_addresses(&next_plan, active.addresses, &active.baseline_routes) {
        return Some("reconfigure-failed:conflict");
    }
    let Ok(next_routes) = capture_routes(&next_plan, active.addresses, &active.baseline_routes)
    else {
        return Some("reconfigure-failed:conflict");
    };

    let (to_add, to_remove) = route_delta(&active.applied_routes, &next_routes);
    if !to_add.is_empty() {
        let mut added_undo = None;
        let res = platform::configure_routes(&active.iface, &to_add, rem(), &mut added_undo).await;
        if res.is_err() && !stop.is_cancelled() {
            if let Some(added) = added_undo {
                let _ = added.undo(Duration::from_secs(8)).await;
            }
            return Some("reconfigure-failed:conflict");
        }
        if let Some(added) = added_undo {
            if let Some(undo) = resources.undo_routes.as_mut() {
                undo.merge(added);
            } else {
                resources.undo_routes = Some(added);
            }
        }
    }
    if stop.is_cancelled() {
        return None;
    }
    if !to_remove.is_empty() {
        let remove_res = match resources.undo_routes.as_mut() {
            Some(undo) => undo.remove_routes(&to_remove, rem()).await,
            None => Ok(()),
        };
        if stop.is_cancelled() {
            return None;
        }
        if remove_res.is_err() {
            restore_route_delta(
                &active.iface,
                &mut resources.undo_routes,
                &to_add,
                &to_remove,
                Duration::from_secs(8),
            )
            .await;
            return Some("reconfigure-failed:failed");
        }
    }
    if (!to_add.is_empty() || !to_remove.is_empty())
        && stop
            .run_until_cancelled(wait_for_routes(
                &active.iface,
                &next_routes,
                &next_plan,
                active.addresses,
                &active.baseline_routes,
                &active.control_routes,
                rem(),
            ))
            .await?
            .is_err()
    {
        restore_route_delta(
            &active.iface,
            &mut resources.undo_routes,
            &to_add,
            &to_remove,
            Duration::from_secs(8),
        )
        .await;
        return Some("reconfigure-failed:conflict");
    }

    // Update PacketPlane & SplitDns before verifying any newly configured DNS rules.
    active.plane.update_plan(next_plan.clone());

    let dns_changed = active.plan.dns_signature() != next_plan.dns_signature();
    let mut apply_error = None;
    if dns_changed {
        if let Some(undo) = &resources.undo_dns {
            if undo.undo(rem()).await.is_err() {
                if stop.is_cancelled() {
                    return None;
                }
                active.plane.update_plan(active.plan.clone());
                restore_route_delta(
                    &active.iface,
                    &mut resources.undo_routes,
                    &to_add,
                    &to_remove,
                    Duration::from_secs(8),
                )
                .await;
                return Some("reconfigure-failed:dns");
            }
            resources.undo_dns = None;
        }
        if next_plan.has_dns() {
            let probe = next_plan.probe_domain();
            apply_error = if stop
                .run_until_cancelled(platform::check_dns(&next_plan, &probe, rem()))
                .await?
                .is_err()
            {
                Some("reconfigure-failed:conflict")
            } else {
                let dns_res = platform::configure_dns(
                    &next_plan,
                    &probe,
                    &active.iface,
                    active.addresses.dns,
                    rem(),
                    &mut resources.undo_dns,
                )
                .await;
                if stop.is_cancelled() {
                    return None;
                }
                if dns_res.is_err()
                    || !stop
                        .run_until_cancelled(wait_for_dns(
                            &next_plan,
                            &probe,
                            active.addresses,
                            rem(),
                        ))
                        .await?
                {
                    Some("reconfigure-failed:dns")
                } else {
                    None
                }
            };
        }
    }

    #[cfg(target_os = "macos")]
    if apply_error.is_none() && mac_proxy::sync_exceptions(&next_plan).await.is_err() {
        let _ = mac_proxy::sync_exceptions(&active.plan).await;
        apply_error = Some("reconfigure-failed:proxy-bypass");
    }
    if let Some(code) = apply_error {
        active.plane.update_plan(active.plan.clone());
        if dns_changed {
            if let Some(partial) = resources.undo_dns.take() {
                let _ = partial.undo(Duration::from_secs(8)).await;
            }
            if active.plan.has_dns() {
                let old_probe = active.plan.probe_domain();
                let _ = platform::configure_dns(
                    &active.plan,
                    &old_probe,
                    &active.iface,
                    active.addresses.dns,
                    Duration::from_secs(8),
                    &mut resources.undo_dns,
                )
                .await;
            }
        }
        restore_route_delta(
            &active.iface,
            &mut resources.undo_routes,
            &to_add,
            &to_remove,
            Duration::from_secs(8),
        )
        .await;
        return Some(code);
    }

    if let Ok(resolved_controls) = stop
        .run_until_cancelled(original_control_routes(&next_plan.control_ips, rem()))
        .await?
    {
        for (ip, iface_name) in resolved_controls {
            if !iface_name.is_empty() && !iface_name.eq_ignore_ascii_case(&active.iface) {
                active.control_routes.entry(ip).or_insert(iface_name);
            }
        }
    }
    active.plan = next_plan;
    active.applied_routes = next_routes;
    Some("reconfigured")
}

#[cfg(target_os = "macos")]
fn write_darwin_owner(plan: &Plan, addresses: AddressSet, iface: &str) -> Result<String> {
    use std::fs::OpenOptions;
    use std::os::unix::fs::OpenOptionsExt;

    let target = plan.darwin_owner_file();
    let draft = format!("{target}.pending");
    let link4 = addresses
        .link4
        .split_once('/')
        .map_or(addresses.link4, |(ip, _)| ip);
    let link6 = addresses
        .link6
        .split_once('/')
        .map_or(addresses.link6, |(ip, _)| ip);
    let write_res = OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(&draft)
        .and_then(|mut f| write!(f, "{iface}\n{link4} {link6}"));
    if let Err(err) = write_res {
        let _ = fs::remove_file(&draft);
        return Err(err.into());
    }
    if let Err(err) = fs::rename(&draft, &target) {
        let _ = fs::remove_file(&draft);
        return Err(err.into());
    }
    Ok(target)
}

async fn lock_for_plan(recovery: bool, limit: Duration) -> Result<NetworkLock> {
    if !recovery {
        return platform::lock_network();
    }
    // The previous helper may still be rolling back after its socket closed.
    let deadline = Instant::now() + limit.min(Duration::from_secs(12));
    loop {
        match platform::lock_network() {
            Ok(lock) => return Ok(lock),
            Err(err) => {
                if Instant::now() >= deadline {
                    return Err(err);
                }
                tokio::time::sleep(Duration::from_millis(150)).await;
            }
        }
    }
}

async fn wait_for_interface(addresses: AddressSet, iface: &str, limit: Duration) -> Result<()> {
    let deadline = Instant::now() + limit;
    let want4 = IpAddr::from_str(
        addresses
            .link4
            .split_once('/')
            .map_or(addresses.link4, |(ip, _)| ip),
    )?;
    let want6 = IpAddr::from_str(
        addresses
            .link6
            .split_once('/')
            .map_or(addresses.link6, |(ip, _)| ip),
    )?;

    loop {
        tokio::time::sleep(Duration::from_millis(150)).await;
        if let Ok(device) = platform::interface_by_name(iface) {
            if device.up && device.addrs.contains(&want4) && device.addrs.contains(&want6) {
                return Ok(());
            }
        }
        if Instant::now() >= deadline {
            bail!("timed out waiting for interface {iface}");
        }
    }
}

async fn wait_for_dns(_plan: &Plan, probe: &str, addresses: AddressSet, limit: Duration) -> bool {
    let fake = IpNet::from_str(addresses.fake4).expect("valid fake4");
    #[cfg(target_os = "macos")]
    let domains = _plan.resolver_domains(probe);
    let deadline = Instant::now() + limit;
    loop {
        let rem = deadline.saturating_duration_since(Instant::now());
        if rem.is_zero() {
            return false;
        }
        #[cfg(target_os = "macos")]
        let ready = platform::verify_dns(probe, fake, rem, &domains, addresses.dns).await;
        #[cfg(not(target_os = "macos"))]
        let ready = platform::verify_dns(probe, fake, rem).await;
        if ready {
            return true;
        }
        if Instant::now() >= deadline {
            return false;
        }
        tokio::time::sleep(Duration::from_millis(350)).await;
    }
}

async fn wait_for_routes(
    iface: &str,
    routes: &[String],
    plan: &Plan,
    addresses: AddressSet,
    original: &[HostRoute],
    control_routes: &HashMap<String, String>,
    limit: Duration,
) -> Result<()> {
    let deadline = Instant::now() + limit;
    let want = prefixes(routes);
    loop {
        tokio::time::sleep(Duration::from_millis(250)).await;
        let rem = deadline.saturating_duration_since(Instant::now());
        if rem.is_zero() {
            bail!("timed out waiting for routes");
        }
        let Ok(records) = platform::read_routes(rem).await else {
            continue;
        };
        let mut matches = HashSet::new();
        for record in records {
            if record.iface.eq_ignore_ascii_case(iface) {
                if record.block.prefix_len() == 0 {
                    bail!("unexpected default route");
                }
                matches.insert(record.block);
            }
        }
        if want.iter().all(|target| matches.contains(target)) {
            let mut explicit = plan.routes.clone();
            explicit.push(format!("{}/32", addresses.dns));
            explicit.push(addresses.fake4.to_string());
            explicit.push(addresses.fake6.to_string());
            let mut capture = route_samples(&explicit);
            for sample in [SAMPLE4, SAMPLE6] {
                let ip = IpAddr::from_str(sample)?;
                let mut owned = want.iter().any(|route| route.contains(&ip));
                for route in original {
                    if route.block.prefix_len() > 1 && route.block.contains(&ip) {
                        owned = false;
                    }
                }
                if owned {
                    capture.push(sample.to_string());
                }
            }
            let rem = deadline.saturating_duration_since(Instant::now());
            return verify_route_selection(iface, &capture, &plan.control_ips, control_routes, rem)
                .await;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::config::ADDRESS_SETS;

    #[test]
    fn switching_modes_keeps_default_coverage_and_only_changes_explicit_routes() {
        let plan = Plan {
            routes: vec!["10.88.0.0/16".into()],
            control_ips: vec!["192.0.2.102".into()],
            ..Default::default()
        };
        let addresses = ADDRESS_SETS[0];
        let rule_routes = capture_routes(&plan, addresses, &[]).unwrap();
        let global = Plan {
            global: true,
            routes: vec![],
            ..plan.clone()
        };
        let global_routes = capture_routes(&global, addresses, &[]).unwrap();
        for routes in [&rule_routes, &global_routes] {
            let nets = prefixes(routes);
            for sample in [SAMPLE4, SAMPLE6] {
                let ip = IpAddr::from_str(sample).unwrap();
                assert!(nets.iter().any(|net| net.contains(&ip)));
            }
            let control = IpAddr::from_str(&plan.control_ips[0]).unwrap();
            assert!(!nets.iter().any(|net| net.contains(&control)));
        }
        assert_eq!(
            route_delta(&global_routes, &rule_routes),
            (plan.routes.clone(), vec![])
        );
        assert_eq!(
            route_delta(&rule_routes, &global_routes),
            (vec![], plan.routes)
        );
    }

    #[test]
    fn route_delta_computes_added_and_removed_prefixes_only() {
        let old = vec![
            "0.0.0.0/1".to_string(),
            "128.0.0.0/1".to_string(),
            "10.10.0.0/16".to_string(),
        ];
        let new = vec![
            "0.0.0.0/1".to_string(),
            "128.0.0.0/1".to_string(),
            "10.20.0.0/16".to_string(),
        ];
        let (to_add, to_remove) = route_delta(&old, &new);
        assert_eq!(to_add, vec!["10.20.0.0/16"]);
        assert_eq!(to_remove, vec!["10.10.0.0/16"]);
    }

    #[test]
    fn split_dns_update_plan_preserves_existing_fake_ips_and_applies_new_suffixes() {
        let initial = Plan {
            id: "0123456789abcdef0123456789abcdef0123456789abcdef".into(),
            port: 18080,
            suffix: vec!["alpha.internal".into()],
            ..Plan::default()
        };
        let dns = crate::dns::SplitDns::new(initial, ADDRESS_SETS[0]);
        let ip_a = dns.address("app.alpha.internal", false).unwrap();

        let updated = Plan {
            id: "0123456789abcdef0123456789abcdef0123456789abcdef".into(),
            port: 18080,
            suffix: vec!["alpha.internal".into(), "beta.internal".into()],
            ..Plan::default()
        };
        dns.update_plan(updated);

        // Existing synthetic IP mapping stays valid after live plan update.
        assert_eq!(
            dns.name_for(ip_a),
            (Some("app.alpha.internal".to_string()), true)
        );
        // Newly added suffix matches in SplitDns queries.
        let query = crate::dns::DnsQuery {
            id: 42,
            rd: true,
            opcode: 0,
            question: crate::dns::DnsQuestion {
                raw_name: "svc.beta.internal".into(),
                qtype: crate::dns::DNS_TYPE_A,
                qclass: crate::dns::DNS_CLASS_IN,
            },
        };
        assert!(dns.answer_query(&query, true).is_some());
    }

    #[tokio::test]
    async fn rollback_runs_all_cleanup_steps_after_errors_and_returns_first_error() {
        use std::net::SocketAddr;
        use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
        use std::sync::Arc;

        struct NoopDirect;
        impl crate::packet::DirectTransport for NoopDirect {
            fn dial_tcp(
                &self,
                _target: SocketAddr,
            ) -> futures_util::future::BoxFuture<'static, Result<crate::packet::BoxStream>>
            {
                Box::pin(async { bail!("unused") })
            }

            fn dial_udp(
                &self,
                _target: SocketAddr,
            ) -> futures_util::future::BoxFuture<
                'static,
                Result<Arc<dyn crate::packet::DatagramConn>>,
            > {
                Box::pin(async { bail!("unused") })
            }
        }

        let plane = PacketPlane::new(Plan::default(), ADDRESS_SETS[0], Arc::new(NoopDirect));
        let (_to_plane_tx, to_plane_rx) = mpsc::channel(4);
        let (from_plane_tx, _from_plane_rx) = mpsc::channel(4);
        let stack = Some(
            plane
                .clone()
                .attach_channels(to_plane_rx, from_plane_tx)
                .unwrap(),
        );

        let dir = tempfile::tempdir().unwrap();
        let owner_path = dir.path().join("tun.owner");
        fs::write(&owner_path, "utun99\n198.19.252.1").unwrap();

        let mut resources = ActiveResources::<(), ()> {
            proxy_exceptions: true,
            undo_dns: Some(()),
            undo_routes: Some(()),
            stack,
            device: None,
            darwin_owner_file: Some(owner_path.to_string_lossy().into_owned()),
            _lock: None,
        };

        let dns_calls = AtomicUsize::new(0);
        let route_calls = AtomicUsize::new(0);
        let cleared_proxy = AtomicBool::new(false);

        let first_err = resources
            .rollback_with(
                || async {
                    cleared_proxy.store(true, Ordering::SeqCst);
                    bail!("proxy clear failed")
                },
                |()| {
                    let n = dns_calls.fetch_add(1, Ordering::SeqCst);
                    Box::pin(async move {
                        if n == 0 {
                            bail!("dns undo failed")
                        } else {
                            Ok(())
                        }
                    })
                },
                |()| {
                    route_calls.fetch_add(1, Ordering::SeqCst);
                    Box::pin(async { Ok(()) })
                },
            )
            .await
            .unwrap_err();

        assert_eq!(first_err.to_string(), "proxy clear failed");
        assert!(cleared_proxy.load(Ordering::SeqCst));
        assert_eq!(dns_calls.load(Ordering::SeqCst), 1);
        assert_eq!(route_calls.load(Ordering::SeqCst), 1);
        assert!(plane.cancel.is_cancelled(), "stack must still shut down");
        assert!(resources.stack.is_none());
        assert!(
            !owner_path.exists(),
            "darwin_owner_file must still be removed"
        );
        assert!(resources.darwin_owner_file.is_none());
        assert!(
            resources.proxy_exceptions,
            "failed proxy clear remains armed for retry"
        );
        assert!(
            resources.undo_dns.is_some(),
            "failed dns undo remains armed for retry"
        );
        assert!(
            resources.undo_routes.is_none(),
            "succeeded route undo is cleared"
        );

        // Retry only re-runs the steps that previously failed.
        resources
            .rollback_with(
                || async { Ok(()) },
                |()| {
                    dns_calls.fetch_add(1, Ordering::SeqCst);
                    Box::pin(async { Ok(()) })
                },
                |()| {
                    route_calls.fetch_add(1, Ordering::SeqCst);
                    Box::pin(async { Ok(()) })
                },
            )
            .await
            .unwrap();

        assert!(!resources.proxy_exceptions);
        assert!(resources.undo_dns.is_none());
        assert_eq!(dns_calls.load(Ordering::SeqCst), 2);
        assert_eq!(route_calls.load(Ordering::SeqCst), 1);
    }
}
