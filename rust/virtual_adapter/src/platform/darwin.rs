use std::collections::HashSet;
use std::fs::{self, OpenOptions};
use std::io::{self, Write};
use std::net::IpAddr;
use std::os::fd::AsRawFd;
use std::os::unix::fs::{MetadataExt, OpenOptionsExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::str::FromStr;
use std::time::{Duration, Instant};

use anyhow::{bail, Result};
use ipnet::IpNet;
use socket2::Socket;

use super::{contains_address, interface_by_name, list_interfaces, run_unix_command, NetInterface};
use crate::config::{
    dns_overlap, prefixes, route_prefix, AddressSet, HostRoute, Plan, ADDRESS_SETS,
};

const RESOLVER_DIR: &str = "/etc/resolver";

pub fn choose_interface(_id: &str) -> Result<String> {
    let used: HashSet<String> = list_interfaces()?.into_iter().map(|i| i.name).collect();
    for i in 0..256 {
        let name = format!("utun{i}");
        if !used.contains(&name) {
            return Ok(name);
        }
    }
    bail!("no free utun interface")
}

pub async fn configure_interface(
    iface: &str,
    addresses: AddressSet,
    limit: Duration,
) -> Result<()> {
    let v4 = IpNet::from_str(addresses.link4)?;
    // utun is point-to-point. The peer is the virtual DNS server.
    let v4_addr = v4.addr().to_string();
    run_unix_command(
        limit,
        "/sbin/ifconfig",
        &[
            iface,
            "inet",
            &v4_addr,
            addresses.dns,
            "netmask",
            "255.255.255.252",
            "up",
        ],
    )
    .await?;
    run_unix_command(
        limit,
        "/sbin/ifconfig",
        &[iface, "inet6", addresses.link6, "up"],
    )
    .await?;
    Ok(())
}

pub async fn read_routes(limit: Duration) -> Result<Vec<HostRoute>> {
    let mut routes = Vec::new();
    for family in ["inet", "inet6"] {
        let output =
            run_unix_command(limit, "/usr/sbin/netstat", &["-rn", "-W", "-f", family]).await?;
        let text = String::from_utf8_lossy(&output);
        for line in text.lines() {
            let fields: Vec<&str> = line.split_whitespace().collect();
            if fields.len() < 4 || fields[0] == "Destination" {
                continue;
            }
            if fields[0] == "default" {
                let block = if family == "inet6" {
                    "::/0"
                } else {
                    "0.0.0.0/0"
                };
                routes.push(HostRoute {
                    block: IpNet::from_str(block)?,
                    iface: fields[3].to_string(),
                });
                continue;
            }
            if let Some(mut p) = route_prefix(fields[0]) {
                if fields[2].contains('H') {
                    p = IpNet::from(p.addr());
                }
                routes.push(HostRoute {
                    block: p,
                    iface: fields[3].to_string(),
                });
            }
        }
    }
    Ok(routes)
}

pub struct RouteUndo {
    iface: String,
    added: Vec<IpNet>,
}

impl RouteUndo {
    pub async fn undo(&self, limit: Duration) -> Result<()> {
        let deadline = Instant::now() + limit;
        let current = read_routes(limit).await?;
        let mut last_err: Option<anyhow::Error> = None;
        for &block in &self.added {
            for record in &current {
                if record.block == block && record.iface == self.iface {
                    let rem = deadline.saturating_duration_since(Instant::now());
                    if let Err(err) = run_route_action(rem, "delete", block, &self.iface).await {
                        last_err = Some(err);
                    }
                }
            }
        }
        if let Some(err) = last_err {
            return Err(err);
        }
        Ok(())
    }

    pub fn merge(&mut self, other: RouteUndo) {
        for block in other.added {
            if !self.added.contains(&block) {
                self.added.push(block);
            }
        }
    }

    pub async fn remove_routes(&mut self, routes: &[String], limit: Duration) -> Result<()> {
        let targets = prefixes(routes);
        if targets.is_empty() {
            return Ok(());
        }
        let subset = RouteUndo {
            iface: self.iface.clone(),
            added: targets.clone(),
        };
        subset.undo(limit).await?;
        self.added.retain(|block| !targets.contains(block));
        Ok(())
    }
}

async fn run_route_action(limit: Duration, action: &str, block: IpNet, iface: &str) -> Result<()> {
    let family = if matches!(block, IpNet::V4(_)) {
        "-inet"
    } else {
        "-inet6"
    };
    let block_str = block.to_string();
    run_unix_command(
        limit,
        "/sbin/route",
        &[
            "-n",
            action,
            family,
            "-net",
            &block_str,
            "-interface",
            iface,
        ],
    )
    .await?;
    Ok(())
}

pub async fn configure_routes(
    iface: &str,
    routes: &[String],
    limit: Duration,
    undo_out: &mut Option<RouteUndo>,
) -> Result<()> {
    let deadline = Instant::now() + limit;
    *undo_out = Some(RouteUndo {
        iface: iface.to_string(),
        added: Vec::new(),
    });
    for block in prefixes(routes) {
        let rem = deadline.saturating_duration_since(Instant::now());
        if let Some(undo) = undo_out.as_mut() {
            undo.added.push(block);
        }
        // Use add; never replace an existing route on another interface.
        if let Err(err) = run_route_action(rem, "add", block, iface).await {
            if let Some(undo) = undo_out.as_mut() {
                undo.added.pop();
            }
            let rem = deadline.saturating_duration_since(Instant::now());
            let owned = read_routes(rem)
                .await
                .map(|existing| {
                    existing
                        .iter()
                        .any(|route| route.block == block && route.iface == iface)
                })
                .unwrap_or(false);
            if !owned {
                return Err(err);
            }
            continue; // point-to-point peer routes are added by ifconfig
        }
    }
    Ok(())
}

pub async fn route_interface(address: &str, limit: Duration) -> Result<String> {
    let family = if address.contains(':') {
        "-inet6"
    } else {
        "-inet"
    };
    let output = run_unix_command(limit, "/sbin/route", &["-n", "get", family, address]).await?;
    let text = String::from_utf8_lossy(&output);
    for line in text.lines() {
        if let Some(name) = line.trim().strip_prefix("interface:") {
            let trimmed = name.trim();
            if !trimmed.is_empty() {
                return Ok(trimmed.to_string());
            }
        }
    }
    bail!("no route interface")
}

pub fn bind_original_socket(sock: &Socket, iface: &NetInterface, ipv6: bool) -> io::Result<()> {
    let fd = sock.as_raw_fd();
    let idx: libc::c_uint = iface.index;
    let (level, opt) = if ipv6 {
        (libc::IPPROTO_IPV6, libc::IPV6_BOUND_IF)
    } else {
        (libc::IPPROTO_IP, libc::IP_BOUND_IF)
    };
    let rc = unsafe {
        libc::setsockopt(
            fd,
            level,
            opt,
            (&idx as *const libc::c_uint).cast::<libc::c_void>(),
            std::mem::size_of::<libc::c_uint>() as libc::socklen_t,
        )
    };
    if rc != 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}

pub(super) async fn system_endpoints(limit: Duration) -> Result<HashSet<String>> {
    let (dns, proxy) = tokio::try_join!(
        run_unix_command(limit, "/usr/sbin/scutil", &["--dns"]),
        run_unix_command(limit, "/usr/sbin/scutil", &["--proxy"]),
    )?;
    Ok(service_hosts(
        &String::from_utf8_lossy(&dns),
        &String::from_utf8_lossy(&proxy),
    ))
}

fn service_hosts(dns: &str, proxy: &str) -> HashSet<String> {
    let mut hosts = HashSet::new();
    for line in dns.lines() {
        if let Some((key, value)) = line.split_once(':') {
            if key.trim().starts_with("nameserver[") {
                let ip = value.trim().split('%').next().unwrap_or_default();
                if ip.parse::<IpAddr>().is_ok() {
                    hosts.insert(ip.to_owned());
                }
            }
        }
    }
    // Read only active endpoints. Never treat bypass patterns as servers.
    let values: std::collections::HashMap<_, _> = proxy
        .lines()
        .filter_map(|line| line.trim().split_once(" : "))
        .collect();
    if values.get("ProxyAutoConfigEnable") != Some(&"1")
        && values.get("ProxyAutoDiscoveryEnable") != Some(&"1")
    {
        for kind in ["HTTP", "HTTPS", "SOCKS"] {
            if values.get(format!("{kind}Enable").as_str()) == Some(&"1") {
                if let Some(host) = values.get(format!("{kind}Proxy").as_str()) {
                    hosts.insert(host.trim_matches(['[', ']']).to_owned());
                }
            }
        }
    }
    hosts
}

// Match domain and server within the same scutil resolver, never across blocks.
fn scoped_resolvers(text: &str) -> impl Iterator<Item = (&str, Option<&str>)> {
    text.split("resolver #").filter_map(|block| {
        let mut domain = None;
        let mut server = None;
        for line in block.lines() {
            let Some((key, value)) = line.split_once(':') else {
                continue;
            };
            match key.trim() {
                "domain" => domain = value.split_whitespace().next(),
                "nameserver[0]" => server = value.split_whitespace().next(),
                _ => {}
            }
        }
        Some((domain?.trim_end_matches('.'), server))
    })
}

pub async fn check_dns(plan: &Plan, probe: &str, limit: Duration) -> Result<()> {
    let deadline = Instant::now() + limit.min(Duration::from_secs(2));
    loop {
        let rem = deadline.saturating_duration_since(Instant::now());
        let output = run_unix_command(rem, "/usr/sbin/scutil", &["--dns"]).await?;
        let text = String::from_utf8_lossy(&output);
        let mut pending = false;
        for (existing, server) in scoped_resolvers(&text) {
            if !dns_overlap(existing, probe)
                && !plan.suffix.iter().any(|name| dns_overlap(existing, name))
            {
                continue;
            }
            // A just-removed resolver can still appear in SystemConfiguration.
            // Never ignore a conflict or overwrite a resolver owned by another app.
            if !ADDRESS_SETS.iter().any(|a| Some(a.dns) == server) {
                bail!("a resolver already handles the domain");
            }
            pending = true;
        }
        if !pending {
            return Ok(());
        }
        if Instant::now() + Duration::from_millis(100) >= deadline {
            bail!("a resolver already handles the domain");
        }
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
}

pub struct DnsUndo {
    files: Vec<PathBuf>,
    content: String,
    dns: String,
}

impl DnsUndo {
    pub async fn undo(&self, limit: Duration) -> Result<()> {
        let mut last_err: Option<anyhow::Error> = None;
        for name in &self.files {
            match fs::read_to_string(name) {
                Err(err) if err.kind() == io::ErrorKind::NotFound => continue,
                Err(err) => last_err = Some(err.into()),
                Ok(body) if body == self.content => {
                    if let Err(err) = fs::remove_file(name) {
                        if err.kind() != io::ErrorKind::NotFound {
                            last_err = Some(err.into());
                        }
                    }
                }
                Ok(body) if body.contains(&self.dns) => {
                    bail!("resolver still points to the TUN after an external change");
                }
                Ok(_) => {}
            }
        }
        if let Some(err) = last_err {
            return Err(err);
        }
        // Removing the files precedes configd withdrawing the resolvers.
        // A disjoint replacement (or no remaining domains) would otherwise
        // be reported ready while lookups still went to the old TUN.
        let domains: HashSet<_> = self
            .files
            .iter()
            .filter_map(|p| p.file_name()?.to_str())
            .collect();
        let deadline = Instant::now() + limit.min(Duration::from_secs(3));
        while !domains.is_empty() {
            let rem = deadline.saturating_duration_since(Instant::now());
            let output = run_unix_command(rem, "/usr/sbin/scutil", &["--dns"]).await?;
            let text = String::from_utf8_lossy(&output);
            if !scoped_resolvers(&text)
                .any(|(name, server)| server == Some(self.dns.as_str()) && domains.contains(name))
            {
                break;
            }
            if Instant::now() + Duration::from_millis(100) >= deadline {
                bail!("resolver withdrawal was not published");
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
        Ok(())
    }
}

pub async fn configure_dns(
    plan: &Plan,
    probe: &str,
    _iface: &str,
    dns: &str,
    _limit: Duration,
    undo_out: &mut Option<DnsUndo>,
) -> Result<()> {
    #[cfg(not(test))]
    let dir = Path::new(RESOLVER_DIR);
    #[cfg(test)]
    let dir = &crate::route_tests::resolver_dir()?;
    if let Err(err) = fs::create_dir(dir) {
        if err.kind() != io::ErrorKind::AlreadyExists {
            return Err(err.into());
        }
    }
    let meta = fs::symlink_metadata(dir)?;
    if !meta.file_type().is_dir() || (meta.mode() & 0o022) != 0 {
        bail!("unsafe resolver directory");
    }
    let _ = fs::set_permissions(dir, fs::Permissions::from_mode(0o755));

    let content = resolver_content(probe, dns);
    *undo_out = Some(DnsUndo {
        files: Vec::new(),
        content: content.clone(),
        dns: dns.to_string(),
    });
    let mut seen = HashSet::new();
    for domain in plan.resolver_domains(probe) {
        if !seen.insert(domain.clone()) {
            continue;
        }
        let path = dir.join(&domain);
        create_resolver(&path, &content)?;
        if let Some(undo) = undo_out.as_mut() {
            undo.files.push(path);
        }
    }
    Ok(())
}

fn create_resolver(path: &Path, content: &str) -> io::Result<()> {
    let mut file = OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o644)
        .open(path)?;
    file.write_all(content.as_bytes()).inspect_err(|_| {
        let _ = fs::remove_file(path);
    })
}

fn resolver_content(probe: &str, dns: &str) -> String {
    format!("# PagaShell TUN {probe}\nnameserver {dns}\n")
}

fn recover_dns_files(resolver_dir: &Path, plan: &Plan) -> Result<()> {
    if !plan.has_dns() {
        return Ok(());
    }
    let probe = plan.probe_domain();
    let mut first_err: Option<anyhow::Error> = None;
    for domain in plan.resolver_domains(&probe) {
        let file = resolver_dir.join(&domain);
        let body = match fs::read_to_string(&file) {
            Ok(b) => b,
            Err(err) if err.kind() == io::ErrorKind::NotFound => continue,
            Err(err) => {
                if first_err.is_none() {
                    first_err = Some(err.into());
                }
                continue;
            }
        };
        for a in ADDRESS_SETS {
            if body == resolver_content(&probe, a.dns) {
                if let Err(err) = fs::remove_file(&file) {
                    if err.kind() != io::ErrorKind::NotFound && first_err.is_none() {
                        first_err = Some(err.into());
                    }
                }
                break;
            }
            if body.starts_with(&format!("# PagaShell TUN {probe}\n")) && body.contains(a.dns) {
                if first_err.is_none() {
                    first_err = Some(anyhow::anyhow!("resolver changed"));
                }
                break;
            }
        }
    }
    if let Some(err) = first_err {
        return Err(err);
    }
    Ok(())
}

async fn wait_and_remove_owner_file(owner_path: &str, deadline: Instant) -> Result<()> {
    // The kernel closes the original worker's utun on process exit.
    let owner_body = match fs::read_to_string(owner_path) {
        Ok(b) => b,
        Err(err) if err.kind() == io::ErrorKind::NotFound => {
            let _ = fs::remove_file(format!("{owner_path}.pending"));
            return Ok(());
        }
        Err(err) => return Err(err.into()),
    };
    let Some((iface, addresses)) = owner_body.split_once('\n') else {
        bail!("invalid TUN owner record");
    };
    if !iface.starts_with("utun") {
        bail!("invalid TUN owner record");
    }
    let expected: HashSet<IpAddr> = addresses
        .split_whitespace()
        .filter_map(|s| IpAddr::from_str(s).ok())
        .collect();
    loop {
        match interface_by_name(iface) {
            Err(_) => break,
            Ok(device) => {
                let owned = device.addrs.iter().any(|ip| expected.contains(ip));
                if !owned {
                    break;
                }
            }
        }
        if Instant::now() >= deadline {
            bail!("timed out waiting for previous utun to close");
        }
        tokio::time::sleep(Duration::from_millis(150)).await;
    }
    if let Err(err) = fs::remove_file(owner_path) {
        if err.kind() != io::ErrorKind::NotFound {
            return Err(err.into());
        }
    }
    let _ = fs::remove_file(format!("{owner_path}.pending"));
    Ok(())
}

async fn recover_network_with_paths(
    plan: &Plan,
    resolver_dir: &Path,
    owner_path: &str,
    limit: Duration,
    clear_proxy: bool,
) -> Result<()> {
    let deadline = Instant::now() + limit;
    let mut first_err: Option<anyhow::Error> = None;
    if clear_proxy {
        if let Err(err) = crate::mac_proxy::clear_exceptions().await {
            first_err = Some(err);
        }
    }
    if let Err(err) = recover_dns_files(resolver_dir, plan) {
        if first_err.is_none() {
            first_err = Some(err);
        }
    }
    if let Err(err) = wait_and_remove_owner_file(owner_path, deadline).await {
        if first_err.is_none() {
            first_err = Some(err);
        }
    }
    if let Some(err) = first_err {
        return Err(err);
    }
    Ok(())
}

pub async fn recover_network(plan: &Plan, limit: Duration) -> Result<()> {
    let owner_path = plan.darwin_owner_file();
    recover_network_with_paths(plan, Path::new(RESOLVER_DIR), &owner_path, limit, true).await
}

fn resolvers_ready(text: &str, domains: &[String], dns: &str) -> bool {
    let mut missing: HashSet<_> = domains.iter().map(String::as_str).collect();
    for (domain, server) in scoped_resolvers(text) {
        if server == Some(dns) {
            missing.remove(domain);
        }
    }
    missing.is_empty()
}

pub async fn verify_dns(
    probe: &str,
    fake: IpNet,
    limit: Duration,
    domains: &[String],
    dns: &str,
) -> bool {
    // A cached reply for the first suffix is insufficient after a quick toggle.
    let deadline = Instant::now() + limit;
    let Ok(output) = run_unix_command(limit, "/usr/sbin/scutil", &["--dns"]).await else {
        return false;
    };
    if !resolvers_ready(&String::from_utf8_lossy(&output), domains, dns) {
        return false;
    }
    match run_unix_command(
        deadline.saturating_duration_since(Instant::now()),
        "/usr/bin/dscacheutil",
        &["-q", "host", "-a", "name", probe],
    )
    .await
    {
        Ok(output) => contains_address(&String::from_utf8_lossy(&output), fake),
        Err(_) => false,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn dns_requires_every_suffix_on_the_current_adapter() {
        let domains = vec!["alpha.test".to_string(), "beta.test".to_string()];
        let dns = ADDRESS_SETS[0].dns;
        let first = format!("resolver #2\n  domain   : alpha.test\n  nameserver[0] : {dns}\n");
        assert!(!resolvers_ready(&first, &domains, dns));
        let second = "resolver #3\n  domain   : beta.test.\n  nameserver[0] : ";
        let wrong = format!("{first}{second}192.0.2.5\nresolver #4\n  nameserver[0] : {dns}\n");
        assert!(!resolvers_ready(&wrong, &domains, dns));
        assert!(resolvers_ready(
            &format!("{first}{second}{dns}\n"),
            &domains,
            dns
        ));
    }

    #[test]
    fn existing_resolver_is_not_removed_when_creation_fails() {
        let path = std::env::temp_dir().join(format!("pagashell-resolver-{}", std::process::id()));
        create_resolver(&path, "existing").unwrap();
        let result = create_resolver(&path, "replacement");
        assert_eq!(result.unwrap_err().kind(), io::ErrorKind::AlreadyExists);
        assert_eq!(fs::read_to_string(&path).unwrap(), "existing");
        fs::remove_file(path).unwrap();
    }

    #[tokio::test]
    async fn recover_network_cleans_owner_file_even_if_resolver_changed() {
        let dir = tempfile::tempdir().unwrap();
        let resolver_dir = dir.path().join("resolver");
        fs::create_dir(&resolver_dir).unwrap();
        let plan = Plan {
            id: "0123456789abcdef0123456789abcdef0123456789abcdef".into(),
            port: 18080,
            suffix: vec!["alpha.test".into(), "beta.test".into()],
            ..Default::default()
        };
        let probe = plan.probe_domain();
        fs::write(
            resolver_dir.join("alpha.test"),
            format!(
                "# PagaShell TUN {probe}\nnameserver {}\nextra\n",
                ADDRESS_SETS[0].dns
            ),
        )
        .unwrap();
        fs::write(
            resolver_dir.join("beta.test"),
            resolver_content(&probe, ADDRESS_SETS[0].dns),
        )
        .unwrap();

        let owner_path = dir.path().join("tun.owner");
        let pending_path = dir.path().join("tun.owner.pending");
        fs::write(&owner_path, "utun254\n198.19.252.1 fdac:198:19:ffff::1").unwrap();
        fs::write(&pending_path, "pending").unwrap();

        let res = recover_network_with_paths(
            &plan,
            &resolver_dir,
            owner_path.to_str().unwrap(),
            Duration::from_secs(2),
            false,
        )
        .await;
        assert!(res.is_err());
        assert!(!resolver_dir.join("beta.test").exists());
        assert!(!owner_path.exists());
        assert!(!pending_path.exists());
    }
}
