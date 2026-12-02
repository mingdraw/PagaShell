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
struct IpRouteRow {
    #[serde(default)]
    dst: String,
    #[serde(default)]
    dev: String,
    #[serde(default)]
    table: Option<serde_json::Value>,
}

pub async fn read_routes(limit: Duration) -> Result<Vec<HostRoute>> {
    let mut routes = Vec::new();
    for family in ["-4", "-6"] {
        let output = linux_ip(limit, &["-j", family, "route", "show", "table", "all"]).await?;
        let rows: Vec<IpRouteRow> = serde_json::from_slice(&output)?;
        for row in rows {
            if row.dst == "default" {
                if let Some(table) = &row.table {
                    let is_main = match table {
                        serde_json::Value::String(s) => s == "main" || s == "254",
                        serde_json::Value::Number(n) => n.as_i64() == Some(254),
                        _ => false,
                    };
                    if !is_main {
                        continue;
                    }
                }
                let block = if family == "-6" { "::/0" } else { "0.0.0.0/0" };
                routes.push(HostRoute {
                    block: IpNet::from_str(block)?,
                    iface: row.dev,
                });
                continue;
            }
            if let Some(p) = route_prefix(&row.dst) {
                routes.push(HostRoute {
                    block: p,
                    iface: row.dev,
                });
            }
        }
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
) -> (RouteUndo, Result<()>) {
    let deadline = Instant::now() + limit;
    let mut added = Vec::new();
    for cidr in routes {
        let family = if cidr.contains(':') { "-6" } else { "-4" };
        let rem = deadline.saturating_duration_since(Instant::now());
        if let Err(err) = linux_ip(
            rem,
            &[family, "route", "add", cidr, "dev", iface, "table", "main"],
        )
        .await
        {
            return (
                RouteUndo {
                    iface: iface.to_string(),
                    added,
                },
                Err(err),
            );
        }
        added.push(cidr.clone());
    }
    (
        RouteUndo {
            iface: iface.to_string(),
            added,
        },
        Ok(()),
    )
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
) -> (Option<DnsUndo>, Result<()>) {
    let undo = Some(DnsUndo {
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
        if let Err(err) = run_unix_command(limit, RESOLVED, &args).await {
            return (undo, Err(err));
        }
    }
    (undo, Ok(()))
}

pub async fn verify_dns(probe: &str, fake: IpNet, limit: Duration) -> bool {
    // getent uses the same system resolver (NSS) as ordinary Linux applications.
    match run_unix_command(limit, "/usr/bin/getent", &["ahostsv4", probe]).await {
        Ok(output) => contains_address(&String::from_utf8_lossy(&output), fake),
        Err(_) => false,
    }
}
