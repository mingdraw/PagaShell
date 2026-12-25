use std::io;
use std::str::FromStr;
use std::time::{Duration, Instant};

use anyhow::{bail, Result};
use ipnet::IpNet;
use serde::Deserialize;
use socket2::Socket;

use super::{contains_address, interface_by_name, run_unix_command, NetInterface};
use crate::config::{dns_overlap, route_prefix, AddressSet, HostRoute, Plan};

const RESOLVED: &str = "/usr/bin/resolvectl";

pub fn choose_interface(id: &str) -> Result<String> {
    let name = format!("pagatun{id}");
    if interface_by_name(&name).is_ok() {
        bail!("interface already exists");
    }
    Ok(name)
}

pub async fn configure_interface(
    iface: &str,
    addresses: AddressSet,
    limit: Duration,
) -> Result<()> {
    for cidr in [addresses.link4, addresses.link6] {
        linux_ip(limit, &["address", "add", cidr, "dev", iface]).await?;
    }
    linux_ip(limit, &["link", "set", "dev", iface, "up"]).await?;
    Ok(())
}

pub async fn recover_network(plan: &Plan, limit: Duration) -> Result<()> {
    // The nonpersistent TUN device and routes disappear when the helper stops.
    // systemd-resolved drops DNS settings attached to the removed link.
    let deadline = Instant::now() + limit;
    let name = format!("pagatun{}", plan.interface_id());
    loop {
        if interface_by_name(&name).is_err() {
            return Ok(());
        }
        if Instant::now() >= deadline {
            bail!("timed out waiting for Linux TUN interface removal");
        }
        tokio::time::sleep(Duration::from_millis(200)).await;
    }
}

#[derive(Deserialize)]
struct IpNextHop {
    #[serde(default)]
    dev: String,
}

#[derive(Deserialize)]
struct IpRouteRow {
    #[serde(default)]
    dst: String,
    #[serde(default)]
    dev: String,
    #[serde(default, rename = "type")]
    route_type: Option<String>,
    #[serde(default)]
    table: Option<serde_json::Value>,
    #[serde(default)]
    nexthops: Vec<IpNextHop>,
}

fn parse_ip_routes(family: &str, output: &[u8]) -> Result<Vec<HostRoute>> {
    let mut routes = Vec::new();
    let rows: Vec<IpRouteRow> = serde_json::from_slice(output)?;
    for row in rows {
        let is_main = match &row.table {
            None => true,
            Some(serde_json::Value::String(s)) => s == "main" || s == "254",
            Some(serde_json::Value::Number(n)) => n.as_i64() == Some(254),
            Some(_) => false,
        };
        if !is_main || row.route_type.as_deref().is_some_and(|t| t != "unicast") {
            continue;
        }
        let iface = if !row.dev.is_empty() {
            row.dev
        } else {
            row.nexthops
                .into_iter()
                .find(|hop| !hop.dev.is_empty())
                .map(|hop| hop.dev)
                .unwrap_or_default()
        };
        if iface.is_empty() {
            continue;
        }
        if row.dst == "default" {
            let block = if family == "-6" { "::/0" } else { "0.0.0.0/0" };
            routes.push(HostRoute {
                block: IpNet::from_str(block)?,
                iface,
            });
            continue;
        }
        if let Some(p) = route_prefix(&row.dst) {
            routes.push(HostRoute { block: p, iface });
        }
    }
    Ok(routes)
}

pub async fn read_routes(limit: Duration) -> Result<Vec<HostRoute>> {
    let mut routes = Vec::new();
    for family in ["-4", "-6"] {
        let output = linux_ip(limit, &["-j", family, "route", "show", "table", "all"]).await?;
        routes.extend(parse_ip_routes(family, &output)?);
    }
    Ok(routes)
}

async fn linux_ip(limit: Duration, args: &[&str]) -> Result<Vec<u8>> {
    let deadline = Instant::now() + limit;
    let mut last_err: Option<anyhow::Error> = None;
    for program in ["/usr/sbin/ip", "/sbin/ip", "/usr/bin/ip"] {
        let rem = deadline.saturating_duration_since(Instant::now());
        match run_unix_command(rem, program, args).await {
            Ok(stdout) => return Ok(stdout),
            Err(err)
                if err
                    .downcast_ref::<io::Error>()
                    .is_some_and(|e| e.kind() == io::ErrorKind::NotFound) =>
            {
                last_err = Some(err);
            }
            Err(err) => return Err(err),
        }
    }
    Err(last_err.unwrap_or_else(|| anyhow::anyhow!("ip command not found")))
}

pub struct RouteUndo {
    iface: String,
    added: Vec<String>,
}

impl RouteUndo {
    pub async fn undo(&self, limit: Duration) -> Result<()> {
        if interface_by_name(&self.iface).is_err() {
            return Ok(());
        }
        let deadline = Instant::now() + limit;
        let current = read_routes(limit).await?;
        let mut last_err: Option<anyhow::Error> = None;
        for cidr in &self.added {
            for route in &current {
                if route.iface == self.iface && route.block.to_string() == *cidr {
                    let family = if cidr.contains(':') { "-6" } else { "-4" };
                    let rem = deadline.saturating_duration_since(Instant::now());
                    if let Err(err) = linux_ip(
                        rem,
                        &[
                            family,
                            "route",
                            "del",
                            cidr,
                            "dev",
                            &self.iface,
                            "table",
                            "main",
                        ],
                    )
                    .await
                    {
                        last_err = Some(err);
                    }
                    break;
                }
            }
        }
        if let Some(err) = last_err {
            return Err(err);
        }
        Ok(())
    }

    pub fn merge(&mut self, other: RouteUndo) {
        for cidr in other.added {
            if !self.added.contains(&cidr) {
                self.added.push(cidr);
            }
        }
    }

    pub async fn remove_routes(&mut self, routes: &[String], limit: Duration) -> Result<()> {
        if routes.is_empty() {
            return Ok(());
        }
        let subset = RouteUndo {
            iface: self.iface.clone(),
            added: routes.to_vec(),
        };
        subset.undo(limit).await?;
        self.added.retain(|cidr| !routes.contains(cidr));
        Ok(())
    }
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
    for cidr in routes {
        let family = if cidr.contains(':') { "-6" } else { "-4" };
        let rem = deadline.saturating_duration_since(Instant::now());
        if let Some(undo) = undo_out.as_mut() {
            undo.added.push(cidr.clone());
        }
        if let Err(err) = linux_ip(
            rem,
            &[family, "route", "add", cidr, "dev", iface, "table", "main"],
        )
        .await
        {
            if let Some(undo) = undo_out.as_mut() {
                undo.added.pop();
            }
            return Err(err);
        }
    }
    Ok(())
}

#[derive(Deserialize)]
struct RouteGetRow {
    #[serde(default)]
    dev: String,
}

pub async fn route_interface(address: &str, limit: Duration) -> Result<String> {
    let out = linux_ip(limit, &["-j", "route", "get", address]).await?;
    let rows: Vec<RouteGetRow> = serde_json::from_slice(&out)?;
    if rows.len() != 1 || rows[0].dev.is_empty() {
        bail!("no route interface");
    }
    Ok(rows[0].dev.clone())
}

pub fn bind_original_socket(sock: &Socket, iface: &NetInterface, _ipv6: bool) -> io::Result<()> {
    sock.bind_device(Some(iface.name.as_bytes()))
}

pub(super) async fn system_endpoints(limit: Duration) -> Result<std::collections::HashSet<String>> {
    // A stub resolv.conf alone does not identify per-link VPN resolvers.
    let mut servers = std::collections::HashSet::new();
    if let Ok(text) = std::fs::read_to_string("/etc/resolv.conf") {
        for line in text.lines() {
            let mut fields = line.split_whitespace();
            if fields.next() == Some("nameserver") {
                if let Some(ip) = fields
                    .next()
                    .and_then(|s| s.parse::<std::net::IpAddr>().ok())
                {
                    servers.insert(ip.to_string());
                }
            }
        }
    }
    if let Ok(output) =
        run_unix_command(limit.min(Duration::from_secs(2)), RESOLVED, &["dns"]).await
    {
        for token in String::from_utf8_lossy(&output).split_whitespace() {
            let address = token.split(['%', '#']).next().unwrap_or_default();
            if let Ok(ip) = address.parse::<std::net::IpAddr>() {
                servers.insert(ip.to_string());
            } else if let Ok(addr) = address.parse::<std::net::SocketAddr>() {
                servers.insert(addr.ip().to_string());
            }
        }
    }
    Ok(servers)
}

pub async fn check_dns(plan: &Plan, probe: &str, limit: Duration) -> Result<()> {
    let output = run_unix_command(limit, RESOLVED, &["domain"]).await?;
    let text = String::from_utf8_lossy(&output);
    for line in text.lines() {
        let Some((_, domains)) = line.split_once(':') else {
            continue;
        };
        for existing in domains.split_whitespace() {
            if existing == "~." {
                continue; // an existing catch-all remains the fallback
            }
            let normalized = existing.trim_start_matches('~');
            if dns_overlap(normalized, probe)
                || plan
                    .suffix
                    .iter()
                    .any(|wanted| dns_overlap(normalized, wanted))
            {
                bail!("a resolver already handles the domain");
            }
        }
    }
    Ok(())
}

pub struct DnsUndo {
    iface: String,
}

impl DnsUndo {
    pub async fn undo(&self, limit: Duration) -> Result<()> {
        if interface_by_name(&self.iface).is_err() {
            return Ok(()); // resolved automatically drops settings for removed links
        }
        run_unix_command(limit, RESOLVED, &["revert", &self.iface]).await?;
        Ok(())
    }
}

pub async fn configure_dns(
    plan: &Plan,
    probe: &str,
    iface: &str,
    dns: &str,
    limit: Duration,
    undo_out: &mut Option<DnsUndo>,
) -> Result<()> {
    *undo_out = Some(DnsUndo {
        iface: iface.to_string(),
    });
    let mut domains: Vec<String> = vec!["domain".to_string(), iface.to_string()];
    for suffix in plan.resolver_domains(probe) {
        domains.push(format!("~{suffix}"));
    }
    let steps: Vec<Vec<&str>> = vec![
        vec!["default-route", iface, "no"],
        vec!["dnsovertls", iface, "no"],
        vec!["dnssec", iface, "no"],
        domains.iter().map(String::as_str).collect(),
        vec!["dns", iface, dns],
    ];
    for args in steps {
        run_unix_command(limit, RESOLVED, &args).await?;
    }
    Ok(())
}

pub async fn verify_dns(probe: &str, fake: IpNet, limit: Duration) -> bool {
    // getent uses the same system resolver (NSS) as ordinary Linux applications.
    match run_unix_command(limit, "/usr/bin/getent", &["ahostsv4", probe]).await {
        Ok(output) => contains_address(&String::from_utf8_lossy(&output), fake),
        Err(_) => false,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parse_ip_routes_filters_non_main_tables_and_non_unicast_routes() {
        let json = br#"[
            {"dst":"default","dev":"eth0"},
            {"dst":"10.0.0.0/8","dev":"eth0","table":"main","type":"unicast"},
            {"dst":"198.19.0.0/16","table":"main","type":"blackhole"},
            {"dst":"198.18.0.0/16","table":254,"type":"unreachable"},
            {"dst":"198.19.252.1","dev":"lo","table":"local","type":"local"},
            {"dst":"10.99.0.0/16","dev":"wg0","table":"51820"},
            {"dst":"192.168.1.0/24","dev":"wlan0","table":254}
        ]"#;
        let parsed = parse_ip_routes("-4", json).unwrap();
        assert_eq!(
            parsed,
            vec![
                HostRoute {
                    block: IpNet::from_str("0.0.0.0/0").unwrap(),
                    iface: "eth0".into(),
                },
                HostRoute {
                    block: IpNet::from_str("10.0.0.0/8").unwrap(),
                    iface: "eth0".into(),
                },
                HostRoute {
                    block: IpNet::from_str("192.168.1.0/24").unwrap(),
                    iface: "wlan0".into(),
                },
            ]
        );
    }
}
