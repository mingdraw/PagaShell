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
#[cfg(all(test, target_os = "macos"))]
mod route_tests;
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
    applied_routes: Vec<String>,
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
                        if let Some(state) = active.as_ref() {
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
    let Ok(services) = platform::check_rule_services(plan, rem()).await else {
        return "conflict";
    };
    let Some(addresses) = choose_addresses(plan, &current, &services) else {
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
    let direct = match OriginalDirectDialer::discover(&current, rem(), plan.global).await {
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

    let active = ActiveState {
        plan: plan.clone(),
        addresses,
        iface,
        applied_routes: routes,
        plane,
    };
    if let Err(err) = wait_for_routes(
        &active,
        plan,
        &active.applied_routes,
        &[],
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
            &active.iface,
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

    *active_out = Some(active);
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

struct RouteSnapshot {
    external: Vec<HostRoute>,
    installed: HashSet<IpNet>,
}

impl RouteSnapshot {
    fn new(records: Vec<HostRoute>, iface: &str, addresses: AddressSet) -> Self {
        let local = [addresses.link4, addresses.link6]
            .map(|link| IpNet::from(IpNet::from_str(link).expect("valid link").addr()));
        let mut installed = HashSet::new();
        let mut external = Vec::new();
        for record in records {
            if record.iface.eq_ignore_ascii_case(iface) {
                installed.insert(record.block);
            } else if !matches!(record.iface.as_str(), "lo" | "lo0")
                || !local.contains(&record.block)
            {
                // BSD also publishes the adapter's own addresses on lo0.
                // Every other interface, including a newly connected VPN,
                // remains part of the live conflict check.
                external.push(record);
            }
        }
        Self {
            external,
            installed,
        }
    }

    fn present(&self, managed: &[String]) -> Vec<String> {
        managed
            .iter()
            .filter(|r| {
                self.installed
                    .contains(&IpNet::from_str(r).expect("managed route").trunc())
            })
            .cloned()
            .collect()
    }

    fn capture(&self, plan: &Plan, addresses: AddressSet) -> Result<Vec<String>> {
        if !plan_compatible_with_addresses(plan, addresses, &self.external) {
            bail!("a route conflicts with another interface");
        }
        capture_routes(plan, addresses, &self.external)
    }

    fn routes_installed(
        &self,
        addresses: AddressSet,
        want: &HashSet<IpNet>,
        removed: &HashSet<IpNet>,
    ) -> bool {
        // Verify the whole capture scope. Platforms can add peer, local,
        // multicast and cloned host routes when the interface comes up.
        let mut implicit = config::reserved_prefixes();
        implicit.extend(prefixes(&[addresses.link4, addresses.link6]));
        want.is_subset(&self.installed)
            && removed.is_disjoint(&self.installed)
            && self.installed.iter().all(|net| {
                want.contains(net)
                    || implicit
                        .iter()
                        .chain(want)
                        .any(|allowed| allowed.contains(net))
            })
    }
}

fn merge_route_undo(undo: &mut Option<RouteUndo>, added: Option<RouteUndo>) {
    if let Some(added) = added {
        if let Some(undo) = undo.as_mut() {
            undo.merge(added);
        } else {
            *undo = Some(added);
        }
    }
}

async fn restore_route_delta(
    active: &ActiveState,
    undo_routes: &mut Option<RouteUndo>,
    added: &[String],
    removed: &[String],
    limit: Duration,
) -> Result<()> {
    if !removed.is_empty() {
        // A partially failed removal can leave some prefixes in place.
        let current = RouteSnapshot::new(
            platform::read_routes(limit).await?,
            &active.iface,
            active.addresses,
        );
        let (missing, _) = route_delta(&current.present(removed), removed);
        let mut restored_undo = None;
        let result =
            platform::configure_routes(&active.iface, &missing, limit, &mut restored_undo).await;
        merge_route_undo(undo_routes, restored_undo);
        result?;
    }
    if !added.is_empty() {
        if let Some(undo) = undo_routes.as_mut() {
            undo.remove_routes(added, limit).await?;
        }
    }
    if !added.is_empty() || !removed.is_empty() {
        let restored = RouteSnapshot::new(
            platform::read_routes(limit).await?,
            &active.iface,
            active.addresses,
        );
        let want = prefixes(&active.applied_routes).into_iter().collect();
        if !restored.routes_installed(active.addresses, &want, &HashSet::new()) {
            bail!("route rollback incomplete");
        }
    }
    Ok(())
}

// None requests full cleanup, either on stop or when the old configuration
// cannot be restored safely. Only interrupt read-only probes.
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
    next_plan.retain_fake_routes = active.plan.uses_fake_routes();
    let Ok(records) = stop
        .run_until_cancelled(platform::read_routes(rem()))
        .await?
    else {
        return Some("reconfigure-failed:conflict");
    };
    let current = RouteSnapshot::new(records, &active.iface, active.addresses);
    let Ok(next_routes) = current.capture(&next_plan, active.addresses) else {
        return Some("reconfigure-failed:conflict");
    };
    let Ok(mut services) = stop
        .run_until_cancelled(platform::check_rule_services(&next_plan, rem()))
        .await?
    else {
        return Some("reconfigure-failed:conflict");
    };
    // The active split resolver is visible in the OS service list.
    if active.plan.has_dns() {
        let peer = active.addresses.dns.parse::<IpAddr>().expect("DNS peer");
        services.retain(|ip| *ip != peer);
    }
    if active.addresses.overlaps_services(&services) {
        return Some("reconfigure-failed:conflict");
    }

    let (mut to_add, to_remove) =
        route_delta(&current.present(&active.applied_routes), &next_routes);
    // The utun DNS peer may already be present from interface creation.
    // A failed addition must never undo that implicit route.
    let peer = format!("{}/32", active.addresses.dns);
    if current
        .installed
        .contains(&peer.parse::<IpNet>().expect("DNS peer"))
    {
        to_add.retain(|route| route != &peer);
    }
    let verify = !to_add.is_empty()
        || !to_remove.is_empty()
        || active.plan.control_ips != next_plan.control_ips
        || active.plan.global != next_plan.global;
    if !verify
        && !current.routes_installed(
            active.addresses,
            &prefixes(&next_routes).into_iter().collect(),
            &HashSet::new(),
        )
    {
        // Never acknowledge a no-op edit while an unexpected capture remains.
        return None;
    }
    let mut control_routes = HashMap::new();
    if verify {
        let Ok(mut before) = stop
            .run_until_cancelled(original_control_routes(&next_plan.control_ips, rem()))
            .await?
        else {
            return Some("reconfigure-failed:conflict");
        };
        // A newly selected control can still be covered by the previous
        // global plan. Its new route must be checked after withdrawal.
        before.retain(|_, name| !name.eq_ignore_ascii_case(&active.iface));
        control_routes = before;
    }
    // Packets can arrive as soon as the first OS route is added. Until both
    // plans agree, the proxy may reject a new target but must never dial it
    // through the old direct exit.
    let _pending = active.plane.stage_routes(&to_add);
    if !to_add.is_empty() {
        let mut added_undo = None;
        let res = platform::configure_routes(&active.iface, &to_add, rem(), &mut added_undo).await;
        if res.is_err() && !stop.is_cancelled() {
            if let Some(added) = added_undo {
                if added.undo(Duration::from_secs(8)).await.is_err() {
                    merge_route_undo(&mut resources.undo_routes, Some(added));
                    return None;
                }
            }
            return Some("reconfigure-failed:conflict");
        }
        merge_route_undo(&mut resources.undo_routes, added_undo);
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
                active,
                &mut resources.undo_routes,
                &to_add,
                &to_remove,
                Duration::from_secs(8),
            )
            .await
            .ok()?;
            return Some("reconfigure-failed:failed");
        }
    }
    if verify
        && stop
            .run_until_cancelled(wait_for_routes(
                active,
                &next_plan,
                &next_routes,
                &to_remove,
                &control_routes,
                rem(),
            ))
            .await?
            .is_err()
    {
        restore_route_delta(
            active,
            &mut resources.undo_routes,
            &to_add,
            &to_remove,
            Duration::from_secs(8),
        )
        .await
        .ok()?;
        return Some("reconfigure-failed:conflict");
    }

    // Update PacketPlane & SplitDns before verifying any newly configured DNS rules.
    active.plane.update_plan(next_plan.clone());

    let dns_changed = active.plan.dns_signature() != next_plan.dns_signature();
    let mut apply_error = None;
    if dns_changed {
        if let Some(undo) = &resources.undo_dns {
            undo.undo(rem()).await.ok()?;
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
        mac_proxy::sync_exceptions(&active.plan).await.ok()?;
        apply_error = Some("reconfigure-failed:proxy-bypass");
    }
    if let Some(code) = apply_error {
        active.plane.update_plan(active.plan.clone());
        if dns_changed {
            if let Some(partial) = &resources.undo_dns {
                partial.undo(Duration::from_secs(8)).await.ok()?;
                resources.undo_dns = None;
            }
            if active.plan.has_dns() {
                let old_probe = active.plan.probe_domain();
                platform::configure_dns(
                    &active.plan,
                    &old_probe,
                    &active.iface,
                    active.addresses.dns,
                    Duration::from_secs(8),
                    &mut resources.undo_dns,
                )
                .await
                .ok()?;
            }
        }
        restore_route_delta(
            active,
            &mut resources.undo_routes,
            &to_add,
            &to_remove,
            Duration::from_secs(8),
        )
        .await
        .ok()?;
        return Some(code);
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
    active: &ActiveState,
    plan: &Plan,
    routes: &[String],
    removed: &[String],
    control_routes: &HashMap<String, String>,
    limit: Duration,
) -> Result<()> {
    let deadline = Instant::now() + limit;
    let want = prefixes(routes).into_iter().collect();
    let removed = prefixes(removed).into_iter().collect();
    let mut delay = Duration::from_millis(10);
    loop {
        // Route mutations have already returned. Probe promptly on the fast
        // path and allow the OS to publish delayed changes on later retries.
        tokio::time::sleep(delay).await;
        delay = Duration::from_millis(250);
        let rem = deadline.saturating_duration_since(Instant::now());
        if rem.is_zero() {
            bail!("timed out waiting for routes");
        }
        let Ok(records) = platform::read_routes(rem).await else {
            continue;
        };
        let snapshot = RouteSnapshot::new(records, &active.iface, active.addresses);
        if !snapshot.routes_installed(active.addresses, &want, &removed) {
            continue;
        }
        if !plan_compatible_with_addresses(plan, active.addresses, &snapshot.external) {
            bail!("a route changed on another interface");
        }
        let mut capture = route_samples(&plan.explicit_routes(active.addresses));
        if plan.global {
            for sample in [SAMPLE4, SAMPLE6] {
                let ip = IpAddr::from_str(sample)?;
                if want.iter().any(|route| route.contains(&ip))
                    && !snapshot
                        .external
                        .iter()
                        .any(|route| route.block.prefix_len() > 1 && route.block.contains(&ip))
                {
                    capture.push(sample.to_string());
                }
            }
        }
        let rem = deadline.saturating_duration_since(Instant::now());
        return verify_route_selection(
            &active.iface,
            &capture,
            &plan.control_ips,
            control_routes,
            rem,
        )
        .await;
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::config::ADDRESS_SETS;

    #[test]
    fn switching_modes_adds_and_removes_all_default_coverage_in_place() {
        let plan = Plan {
            routes: vec!["10.88.0.0/16".into()],
            suffix: vec!["office.test".into()],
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
        for (routes, captures_default) in [(&rule_routes, false), (&global_routes, true)] {
            let nets = prefixes(routes);
            for sample in [SAMPLE4, SAMPLE6] {
                let ip = IpAddr::from_str(sample).unwrap();
                assert_eq!(nets.iter().any(|net| net.contains(&ip)), captures_default);
            }
            let control = IpAddr::from_str(&plan.control_ips[0]).unwrap();
            assert!(!nets.iter().any(|net| net.contains(&control)));
        }
        let (added, removed) = route_delta(&global_routes, &rule_routes);
        assert_eq!(added, plan.routes);
        assert!(!removed.is_empty());
        assert_eq!(
            route_delta(&rule_routes, &global_routes),
            (removed.clone(), added)
        );

        let want = prefixes(&rule_routes).into_iter().collect();
        let removed: HashSet<_> = prefixes(&removed).into_iter().collect();
        let mut records: Vec<_> = prefixes(&rule_routes)
            .into_iter()
            .map(|block| HostRoute {
                block,
                iface: "tun".into(),
            })
            .collect();
        let ready = |records: &[HostRoute]| {
            RouteSnapshot::new(records.to_vec(), "tun", addresses)
                .routes_installed(addresses, &want, &removed)
        };
        assert!(ready(&records));
        records.push(HostRoute {
            block: *removed.iter().next().unwrap(),
            iface: "tun".into(),
        });
        assert!(!ready(&records));
        records.last_mut().unwrap().block = "0.0.0.0/1".parse().unwrap();
        assert!(!ready(&records), "also reject untracked remnants");
        records.last_mut().unwrap().iface = "vpn".into();
        assert!(ready(&records));
    }

    #[test]
    fn domain_updates_keep_dns_pools_and_change_only_the_requested_ip_routes() {
        let addresses = ADDRESS_SETS[0];
        let mut plan = Plan {
            suffix: vec!["office.test".into()],
            routes: vec!["192.0.2.17/32".into()],
            ..Default::default()
        };
        let initial = capture_routes(&plan, addresses, &[]).unwrap();
        plan.suffix = vec!["other.test".into()];
        assert_eq!(capture_routes(&plan, addresses, &[]).unwrap(), initial);
        plan.retain_fake_routes = plan.uses_fake_routes();
        plan.suffix.clear();
        plan.routes = vec!["2001:db8:1::/48".into()];
        let next = capture_routes(&plan, addresses, &[]).unwrap();
        assert_eq!(
            route_delta(&initial, &next),
            (plan.routes, vec!["192.0.2.17/32".into()])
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
