use std::collections::BTreeSet;
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr};
use std::str::FromStr;

use anyhow::{bail, Result};
use ipnet::{IpNet, Ipv4Net, Ipv6Net};
use serde::{Deserialize, Deserializer};

fn deserialize_null_default<'de, D, T>(deserializer: D) -> std::result::Result<T, D::Error>
where
    T: Default + Deserialize<'de>,
    D: Deserializer<'de>,
{
    Ok(Option::deserialize(deserializer)?.unwrap_or_default())
}

#[derive(Debug, Clone, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Plan {
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub token: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub id: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub restore: bool,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub port: i32,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub global: bool,
    // Controls manual proxy exceptions, independently of kernel route scope.
    #[serde(default)]
    pub standalone_rules: bool,
    // Once the lease has served synthetic addresses, cached answers must
    // continue to land here even after the last domain rule is withdrawn.
    #[serde(skip)]
    pub retain_fake_routes: bool,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub exact: Vec<String>,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub suffix: Vec<String>,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub routes: Vec<String>,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub control_ips: Vec<String>,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub control_hosts: Vec<String>,
}

pub fn is_valid_token(s: &str) -> bool {
    s.len() == 48 && s.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))
}

pub fn is_valid_domain(s: &str) -> bool {
    if s.is_empty() {
        return false;
    }
    s.split('.').all(|label| {
        !label.is_empty()
            && label
                .bytes()
                .all(|b| matches!(b, b'a'..=b'z' | b'0'..=b'9' | b'_' | b'-'))
    })
}

pub fn reserved_prefixes() -> Vec<IpNet> {
    prefixes(&[
        "0.0.0.0/8",
        "127.0.0.0/8",
        "169.254.0.0/16",
        "224.0.0.0/3",
        "::/127",
        "::ffff:0:0/96",
        "fe80::/10",
        "ff00::/8",
    ])
}

impl Plan {
    pub fn port_u16(&self) -> u16 {
        self.port as u16
    }

    pub fn validate(&mut self, exact_dns: bool) -> Result<()> {
        let count = self.exact.len() + self.suffix.len() + self.routes.len();
        if !is_valid_token(&self.id)
            || !(1..=65535).contains(&self.port)
            || count > 256
            || (!exact_dns && !self.exact.is_empty())
            || self.control_ips.len() > 256
            || self.control_hosts.len() > 256
        {
            bail!("invalid TUN options");
        }
        for value in &self.control_ips {
            let Ok(ip) = IpAddr::from_str(value) else {
                bail!("invalid control address");
            };
            if ip.is_unspecified() || ip.is_multicast() {
                bail!("invalid control address");
            }
        }
        for names in [&self.exact, &self.suffix] {
            for name in names {
                if name.len() > 253
                    || !name.contains('.')
                    || !is_valid_domain(name)
                    || name.ends_with(".invalid")
                    || dns_overlap(name, "localhost")
                    || dns_overlap(name, "local")
                    || dns_overlap(name, "in-addr.arpa")
                    || dns_overlap(name, "ip6.arpa")
                {
                    bail!("invalid DNS namespace");
                }
                for label in name.split('.') {
                    if label.len() > 63 {
                        bail!("invalid DNS label");
                    }
                }
            }
        }
        let reserved = reserved_prefixes();
        for route in &mut self.routes {
            let Ok(cidr) = IpNet::from_str(route) else {
                bail!("invalid TUN route");
            };
            if cidr.prefix_len() == 0 {
                bail!("invalid TUN route");
            }
            let masked = cidr.trunc();
            if reserved
                .iter()
                .any(|block| prefixes_overlap(masked, *block))
            {
                bail!("reserved TUN route");
            }
            *route = masked.to_string();
        }
        Ok(())
    }

    pub fn has_dns(&self) -> bool {
        !self.exact.is_empty() || !self.suffix.is_empty()
    }

    pub fn uses_fake_routes(&self) -> bool {
        self.global || self.has_dns() || self.retain_fake_routes
    }

    pub fn explicit_routes(&self, addresses: AddressSet) -> Vec<String> {
        let mut routes = self.routes.clone();
        if self.uses_fake_routes() {
            routes.push(format!("{}/32", addresses.dns));
            routes.push(addresses.fake4.to_string());
            routes.push(addresses.fake6.to_string());
        }
        routes
    }

    pub fn dns_signature(&self) -> (Vec<String>, Vec<String>) {
        let mut exact = self.exact.clone();
        exact.sort();
        exact.dedup();
        let mut suffix = self.suffix.clone();
        suffix.sort();
        suffix.dedup();
        (exact, suffix)
    }

    pub fn matches_name(&self, name: &str) -> bool {
        if self.global || self.exact.iter().any(|item| item == name) {
            return true;
        }
        self.suffix.iter().any(|suffix| {
            name == suffix
                || name
                    .strip_suffix(suffix.as_str())
                    .is_some_and(|prefix| prefix.ends_with('.'))
        })
    }

    pub fn probe_domain(&self) -> String {
        let id_prefix = &self.id[..self.id.len().min(12)];
        let label = format!("ps-{id_prefix}");
        if let Some(first) = self
            .suffix
            .iter()
            .filter(|suffix| suffix.len() + label.len() < 253)
            .min()
        {
            return format!("{label}.{first}");
        }
        format!("{label}.pagashell.example")
    }

    pub fn interface_id(&self) -> &str {
        &self.id[..8]
    }

    #[cfg(target_os = "macos")]
    pub fn darwin_owner_file(&self) -> String {
        format!("/var/run/pagashell-tun-{}.owner", self.id)
    }

    pub fn resolver_domains(&self, probe: &str) -> Vec<String> {
        for domain in &self.suffix {
            if probe == domain
                || probe
                    .strip_suffix(domain.as_str())
                    .is_some_and(|prefix| prefix.ends_with('.'))
            {
                return self.suffix.clone();
            }
        }
        let mut out = Vec::with_capacity(self.suffix.len() + 1);
        out.push(probe.to_string());
        out.extend(self.suffix.iter().cloned());
        out
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HostRoute {
    pub block: IpNet,
    pub iface: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct AddressSet {
    pub link4: &'static str,
    pub link6: &'static str,
    pub dns: &'static str,
    pub fake4: &'static str,
    pub fake6: &'static str,
}

impl AddressSet {
    fn networks(self) -> Vec<IpNet> {
        prefixes(&[self.link4, self.link6, self.fake4, self.fake6])
    }

    pub fn overlaps_services(self, services: &[IpAddr]) -> bool {
        self.networks()
            .iter()
            .any(|net| services.iter().any(|ip| net.contains(ip)))
    }
}

pub const ADDRESS_SETS: [AddressSet; 2] = [
    AddressSet {
        link4: "198.19.252.1/30",
        link6: "fdac:198:19:ffff::1/126",
        dns: "198.19.252.2",
        fake4: "198.19.0.0/17",
        fake6: "fdac:198:19:e000::/64",
    },
    AddressSet {
        link4: "198.18.252.1/30",
        link6: "fdac:198:18:ffff::1/126",
        dns: "198.18.252.2",
        fake4: "198.18.0.0/17",
        fake6: "fdac:198:18:e000::/64",
    },
];

pub fn prefixes<S: AsRef<str>>(values: &[S]) -> Vec<IpNet> {
    values
        .iter()
        .map(|s| IpNet::from_str(s.as_ref()).expect("valid prefix").trunc())
        .collect()
}

pub fn prefixes_overlap(a: IpNet, b: IpNet) -> bool {
    let a = a.trunc();
    let b = b.trunc();
    match (a, b) {
        (IpNet::V4(a), IpNet::V4(b)) => a.contains(&b) || b.contains(&a),
        (IpNet::V6(a), IpNet::V6(b)) => a.contains(&b) || b.contains(&a),
        _ => false,
    }
}

pub fn unmap_ip(ip: IpAddr) -> IpAddr {
    match ip {
        IpAddr::V6(v6) => match v6.to_ipv4_mapped() {
            Some(v4) => IpAddr::V4(v4),
            None => IpAddr::V6(v6),
        },
        v4 => v4,
    }
}

pub fn plan_compatible_with_addresses(
    plan: &Plan,
    addresses: AddressSet,
    current: &[HostRoute],
) -> bool {
    let wants = prefixes(&plan.routes);
    for want in &wants {
        for existing in current {
            // A longer existing route would bypass the gateway for part of a
            // rule. Never replace a route of identical specificity either.
            if existing.block.prefix_len() >= want.prefix_len()
                && prefixes_overlap(*want, existing.block)
            {
                return false;
            }
        }
    }
    for block in addresses.networks() {
        for existing in current {
            // In rule mode an existing VPN's two /1 routes are just the
            // original default path. Only global mode competes for that path.
            let prefix = existing.block.prefix_len();
            if prefix == 0 || (prefix == 1 && !plan.global) {
                continue;
            }
            if prefixes_overlap(block, existing.block) {
                return false;
            }
        }
        for want in &wants {
            if prefixes_overlap(block, *want) {
                return false;
            }
        }
    }
    true
}

pub fn choose_addresses(
    plan: &Plan,
    current: &[HostRoute],
    services: &[IpAddr],
) -> Option<AddressSet> {
    ADDRESS_SETS.into_iter().find(|&candidate| {
        !candidate.overlaps_services(services)
            && plan_compatible_with_addresses(plan, candidate, current)
    })
}

/// The kernel sends only rule destinations and split-DNS addresses to the
/// adapter. Default coverage is exclusively for the global gateway.
pub fn capture_routes(
    plan: &Plan,
    addresses: AddressSet,
    current: &[HostRoute],
) -> Result<Vec<String>> {
    let controls = plan
        .control_ips
        .iter()
        .map(|raw| raw.parse().map(unmap_ip))
        .collect::<Result<Vec<_>, _>>()?;
    let mut result = BTreeSet::new();
    for block in prefixes(&plan.explicit_routes(addresses)) {
        if controls.iter().any(|ip| block.contains(ip)) {
            bail!("rule captures a control address");
        }
        result.insert(block.to_string());
    }
    if plan.global {
        add_default_routes(addresses, current, &controls, &mut result)?;
    }
    if result.len() > 512 {
        bail!("too many route exceptions");
    }
    Ok(result.into_iter().collect())
}

/// Keep existing on-link and VPN routes, leaving holes for control connections.
fn add_default_routes(
    addresses: AddressSet,
    current: &[HostRoute],
    controls: &[IpAddr],
    result: &mut BTreeSet<String>,
) -> Result<()> {
    let mut excluded = reserved_prefixes();
    excluded.extend(prefixes(&[addresses.link4, addresses.link6]));

    let mut protected = Vec::new();
    for route in current {
        if route.block.prefix_len() == 1 {
            bail!("an existing tunnel owns a split default route");
        }
        if route.block.prefix_len() > 1 {
            protected.push(route.block.trunc());
        }
    }

    for ip in controls {
        if !protected.iter().any(|original| original.contains(ip)) {
            excluded.push(IpNet::from(*ip));
        }
    }

    fn visit(block: IpNet, protected: &[IpNet], excluded: &[IpNet], result: &mut BTreeSet<String>) {
        for original in protected {
            if original.prefix_len() <= block.prefix_len() && original.contains(&block.addr()) {
                return;
            }
        }
        for hole in excluded {
            if !prefixes_overlap(block, *hole) {
                continue;
            }
            if hole.prefix_len() <= block.prefix_len() {
                return;
            }
            let (left, right) = split_prefix(block);
            visit(left, protected, excluded, result);
            visit(right, protected, excluded, result);
            return;
        }
        result.insert(block.to_string());
    }

    for root in prefixes(&["0.0.0.0/1", "128.0.0.0/1", "::/1", "8000::/1"]) {
        visit(root, &protected, &excluded, result);
    }
    Ok(())
}

pub fn split_prefix(block: IpNet) -> (IpNet, IpNet) {
    let block = block.trunc();
    match block {
        IpNet::V4(v4) => {
            let n = v4.prefix_len();
            let mut raw = v4.network().octets();
            raw[(n / 8) as usize] |= 1 << (7 - (n % 8));
            let left = Ipv4Net::new(v4.network(), n + 1).expect("valid v4 split");
            let right = Ipv4Net::new(Ipv4Addr::from(raw), n + 1).expect("valid v4 split");
            (IpNet::V4(left), IpNet::V4(right))
        }
        IpNet::V6(v6) => {
            let n = v6.prefix_len();
            let mut raw = v6.network().octets();
            raw[(n / 8) as usize] |= 1 << (7 - (n % 8));
            let left = Ipv6Net::new(v6.network(), n + 1).expect("valid v6 split");
            let right = Ipv6Net::new(Ipv6Addr::from(raw), n + 1).expect("valid v6 split");
            (IpNet::V6(left), IpNet::V6(right))
        }
    }
}

pub fn dns_overlap(a: &str, b: &str) -> bool {
    let a = a.to_ascii_lowercase();
    let a = a.trim_matches('.');
    let b = b.to_ascii_lowercase();
    let b = b.trim_matches('.');
    if a.is_empty() || b.is_empty() || a == b {
        return true;
    }
    a.strip_suffix(b).is_some_and(|p| p.ends_with('.'))
        || b.strip_suffix(a).is_some_and(|p| p.ends_with('.'))
}

/// BSD netstat can abbreviate IPv4 routes (e.g. 10/8) and append an IPv6 zone.
#[cfg_attr(windows, allow(dead_code))]
pub fn route_prefix(raw: &str) -> Option<IpNet> {
    let (addr_part, bits_opt) = match raw.split_once('/') {
        Some((a, b)) => (a, Some(b)),
        None => (raw, None),
    };
    let addr_part = addr_part
        .split_once('%')
        .map_or(addr_part, |(before, _)| before);
    if !addr_part.contains(':') && !addr_part.is_empty() {
        let mut parts: Vec<&str> = addr_part.split('.').collect();
        let bits = match bits_opt {
            Some(b) => b.parse::<u8>().ok()?,
            None => (parts.len() * 8) as u8,
        };
        while parts.len() < 4 {
            parts.push("0");
        }
        let full = parts.join(".");
        let ip = Ipv4Addr::from_str(&full).ok()?;
        let net = Ipv4Net::new(ip, bits).ok()?;
        return Some(IpNet::V4(net.trunc()));
    }
    if let Some(bits) = bits_opt {
        let bits = bits.parse::<u8>().ok()?;
        let ip = IpAddr::from_str(addr_part).ok()?;
        let net = IpNet::new(ip, bits).ok()?;
        return Some(net.trunc());
    }
    let ip = IpAddr::from_str(addr_part).ok()?;
    Some(IpNet::from(ip))
}

pub fn route_samples(routes: &[String]) -> Vec<String> {
    let mut samples = Vec::with_capacity(routes.len());
    for route in prefixes(routes) {
        let addr = match route {
            IpNet::V4(v4) => {
                let raw = u32::from(v4.network());
                let next = if v4.prefix_len() < 32 {
                    raw.saturating_add(1)
                } else {
                    raw
                };
                IpAddr::V4(Ipv4Addr::from(next))
            }
            IpNet::V6(v6) => {
                let raw = u128::from(v6.network());
                let next = if v6.prefix_len() < 128 {
                    raw.saturating_add(1)
                } else {
                    raw
                };
                IpAddr::V6(Ipv6Addr::from(next))
            }
        };
        samples.push(addr.to_string());
    }
    samples
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::underlay::{default_route_probe, SAMPLE4, SAMPLE6};

    const TEST_ID: &str = "1234567890abcdef1234567890abcdef1234567890abcdef";

    #[test]
    fn rule_mode_only_captures_explicit_networks_and_split_dns() {
        let addresses = ADDRESS_SETS[0];
        let mut plan = Plan {
            routes: vec!["10.110.167.11/32".into(), "2001:db8:1::/48".into()],
            suffix: vec!["gateway.test".into()],
            control_ips: vec!["192.0.2.102".into(), "2001:db8::102".into()],
            ..Default::default()
        };
        let routes = capture_routes(&plan, addresses, &[]).unwrap();
        let parsed = prefixes(&routes);
        for (address, expected) in [
            ("203.0.113.19", false),
            ("2001:db8:dead::19", false),
            ("10.110.167.12", false),
            ("2001:db8:2::1", false),
            ("192.0.2.102", false),
            ("2001:db8::102", false),
            ("127.0.0.1", false),
            ("::1", false),
            ("fe80::1", false),
            ("224.0.0.1", false),
            ("10.110.167.11", true),
            ("2001:db8:1::1", true),
            (addresses.dns, true),
            ("198.19.0.10", true),
            ("fdac:198:19:e000::10", true),
        ] {
            let ip = IpAddr::from_str(address).unwrap();
            assert_eq!(parsed.iter().any(|net| net.contains(&ip)), expected, "{ip}");
        }
        assert_eq!(routes.len(), plan.routes.len() + 3);
        assert!(plan.routes.iter().all(|route| routes.contains(route)));
        plan.standalone_rules = true;
        assert_eq!(capture_routes(&plan, addresses, &[]).unwrap(), routes);
        plan.control_ips.push("2001:db8:1::42".into());
        assert!(capture_routes(&plan, addresses, &[]).is_err());
    }

    #[test]
    fn ip_only_and_empty_rules_leave_other_vpn_and_dns_routes_alone() {
        let current: Vec<_> =
            prefixes(&["0.0.0.0/1", "128.0.0.0/1", "::/1", "8000::/1", "10.0.0.0/8"])
                .into_iter()
                .map(|block| HostRoute {
                    block,
                    iface: "vpn".into(),
                })
                .collect();
        let mut plan = Plan::default();
        let addresses = choose_addresses(&plan, &current, &[]).unwrap();
        assert!(capture_routes(&plan, addresses, &current)
            .unwrap()
            .is_empty());
        plan.routes = vec!["10.1.2.3/32".into(), "2001:db8:42::/48".into()];
        assert_eq!(
            capture_routes(&plan, addresses, &current).unwrap(),
            plan.routes
        );
        plan.suffix = vec!["office.test".into()];
        assert!(plan_compatible_with_addresses(&plan, addresses, &current));
        assert_eq!(capture_routes(&plan, addresses, &current).unwrap().len(), 5);
        plan.global = true;
        assert!(capture_routes(&plan, addresses, &current).is_err());
    }

    #[test]
    fn adapter_addresses_avoid_services_even_without_host_routes() {
        for global in [false, true] {
            let plan = Plan {
                global,
                ..Default::default()
            };
            for server in ["198.19.252.2", "198.19.0.53", "fdac:198:19:e000::1"] {
                let first = server.parse().unwrap();
                assert_eq!(
                    choose_addresses(&plan, &[], &[first]),
                    Some(ADDRESS_SETS[1])
                );
                let second = "198.18.0.81".parse().unwrap();
                assert_eq!(choose_addresses(&plan, &[], &[first, second]), None);
            }
        }
    }

    #[test]
    fn global_capture_routes_preserve_vpn_and_control() {
        let plan = Plan {
            id: TEST_ID.to_string(),
            port: 18080,
            global: true,
            routes: vec!["10.110.167.11/32".to_string()],
            suffix: vec!["gateway.test".to_string()],
            control_ips: vec!["192.0.2.102".to_string(), "2001:db8::102".to_string()],
            ..Default::default()
        };
        let old = vec![
            HostRoute {
                block: IpNet::from_str("0.0.0.0/0").unwrap(),
                iface: "primary".to_string(),
            },
            HostRoute {
                block: IpNet::from_str("::/0").unwrap(),
                iface: "primary".to_string(),
            },
            HostRoute {
                block: IpNet::from_str("10.0.0.0/8").unwrap(),
                iface: "vpn".to_string(),
            },
            HostRoute {
                block: IpNet::from_str("198.19.0.0/16").unwrap(),
                iface: "vpn".to_string(),
            },
        ];
        let selected = choose_addresses(&plan, &old, &[]).expect("should pick fallback set");
        assert_eq!(selected, ADDRESS_SETS[1]);
        let routes = capture_routes(&plan, selected, &old).expect("capture routes");
        let parsed_routes = prefixes(&routes);

        let cases = [
            ("192.0.2.103", true),
            ("192.0.2.102", false),
            ("2001:db8::103", true),
            ("2001:db8::102", false),
            ("10.110.167.11", true),
            ("10.110.167.12", false),
            ("127.0.0.1", false),
            ("2001:db8:b::9", true),
            ("8.9.10.11", true),
            ("ff02::1", false),
        ];
        for (address, want) in cases {
            let ip = IpAddr::from_str(address).unwrap();
            let mut original: i32 = -1;
            let mut new_bits: i32 = -1;
            for route in &old {
                if route.block.contains(&ip) {
                    original = original.max(route.block.prefix_len() as i32);
                }
            }
            for route in &parsed_routes {
                if route.contains(&ip) {
                    new_bits = new_bits.max(route.prefix_len() as i32);
                }
            }
            assert_eq!(
                new_bits > original,
                want,
                "{ip} has capture /{new_bits} and original /{original}, want captured: {want}"
            );
        }

        let mut with_host = old.clone();
        with_host.push(HostRoute {
            block: IpNet::from_str("10.110.167.11/32").unwrap(),
            iface: "vpn".to_string(),
        });
        assert!(choose_addresses(&plan, &with_host, &[]).is_none());

        let mut with_split = old;
        with_split.push(HostRoute {
            block: IpNet::from_str("0.0.0.0/1").unwrap(),
            iface: "vpn".to_string(),
        });
        assert!(capture_routes(&plan, selected, &with_split).is_err());
    }

    #[test]
    fn plan_rejects_unsupported_dns_and_routes() {
        type PlanMutator = Box<dyn FnOnce(&mut Plan)>;
        let mut cases: Vec<(&str, PlanMutator)> = vec![
            ("missing owner", Box::new(|p| p.id.clear())),
            (
                "exact DNS outside Windows",
                Box::new(|p| p.exact = vec!["git.gateway.test".to_string()]),
            ),
            (
                "mDNS",
                Box::new(|p| p.suffix = vec!["company.local".to_string()]),
            ),
            (
                "loopback",
                Box::new(|p| p.routes = vec!["127.0.0.1/32".to_string()]),
            ),
            (
                "default route rule",
                Box::new(|p| p.routes = vec!["::/0".to_string()]),
            ),
            (
                "unexpected control format",
                Box::new(|p| p.control_ips = vec!["https://gateway.test".to_string()]),
            ),
        ];
        for (name, change) in cases.drain(..) {
            let mut plan = Plan {
                id: TEST_ID.to_string(),
                port: 18080,
                suffix: vec!["gateway.test".to_string()],
                ..Default::default()
            };
            change(&mut plan);
            assert!(
                plan.validate(false).is_err(),
                "{name}: unsafe control request accepted"
            );
        }
    }

    #[test]
    fn default_route_probe_avoids_specific_vpn_route() {
        for (sample, vpn, family) in [
            (SAMPLE4, "192.0.2.0/24", "0.0.0.0/0"),
            (SAMPLE6, "2001:db8::/32", "2000::/3"),
        ] {
            let sample = IpAddr::from_str(sample).unwrap();
            let vpn = IpNet::from_str(vpn).unwrap();
            let family = IpNet::from_str(family).unwrap();
            let probe = default_route_probe(
                sample,
                family,
                &[HostRoute {
                    block: vpn,
                    iface: "vpn".to_string(),
                }],
            )
            .expect("probe address");
            assert!(family.contains(&probe) && !vpn.contains(&probe));
        }
    }

    #[test]
    fn route_prefix_handles_bsd_abbreviations_and_zones() {
        assert_eq!(
            route_prefix("10/8"),
            Some(IpNet::from_str("10.0.0.0/8").unwrap())
        );
        assert_eq!(
            route_prefix("192.168.1"),
            Some(IpNet::from_str("192.168.1.0/24").unwrap())
        );
        assert_eq!(
            route_prefix("fe80::1%en0/64"),
            Some(IpNet::from_str("fe80::/64").unwrap())
        );
    }

    #[test]
    fn probe_domain_and_dns_signature_are_invariant_to_suffix_reordering() {
        let first = Plan {
            id: TEST_ID.to_string(),
            port: 18080,
            suffix: vec!["zeta.example".to_string(), "alpha.example".to_string()],
            ..Default::default()
        };
        let reordered = Plan {
            suffix: vec![
                "alpha.example".to_string(),
                "zeta.example".to_string(),
                "alpha.example".to_string(),
            ],
            ..first.clone()
        };
        assert_eq!(first.dns_signature(), reordered.dns_signature());
        assert_eq!(first.probe_domain(), reordered.probe_domain());
        assert_eq!(first.probe_domain(), "ps-1234567890ab.alpha.example");
        assert_eq!(first.resolver_domains(&first.probe_domain()), first.suffix);

        let long_suffix = format!("{}.example", "a".repeat(240));
        let with_long_first = Plan {
            suffix: vec![long_suffix.clone(), "beta.example".to_string()],
            ..first.clone()
        };
        let with_long_second = Plan {
            suffix: vec!["beta.example".to_string(), long_suffix],
            ..first
        };
        assert_eq!(
            with_long_first.dns_signature(),
            with_long_second.dns_signature()
        );
        assert_eq!(
            with_long_first.probe_domain(),
            with_long_second.probe_domain()
        );
        assert_eq!(
            with_long_first.probe_domain(),
            "ps-1234567890ab.beta.example"
        );
    }
}
