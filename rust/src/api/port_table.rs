//! One native ss/lsof decoder for desktop panels and headless operations.
use anyhow::{anyhow, ensure, Result};
use flutter_rust_bridge::frb;
use std::collections::{BTreeMap, HashMap};

pub use super::operation_rows::RowIndexes;
use super::operation_rows::{page, RowSelection};
use crate::frb_generated::RustOpaque;

const INVALID: &str = "网络端口数据格式无效，请重试";

#[derive(Debug, Copy, Clone, PartialEq, Eq, Ord, PartialOrd, Hash)]
pub enum PortProtocol {
    Tcp,
    Udp,
}

impl PortProtocol {
    pub(crate) fn name(self) -> &'static str {
        match self {
            Self::Tcp => "tcp",
            Self::Udp => "udp",
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Ord, PartialOrd, Hash)]
pub struct PortOwner {
    pub pid: u32,
    pub name: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Ord, PartialOrd)]
pub struct PortAddress {
    pub ipv6: bool,
    pub address: String,
}

#[derive(Debug, Clone)]
pub struct PortRecord {
    pub protocol: PortProtocol,
    pub port: u16,
    pub processes: Vec<PortOwner>,
    pub addresses: Vec<PortAddress>,
    pub terminable: bool,
}

pub struct PortTable {
    pub(crate) rows: Vec<PortRecord>,
}

pub struct PortSample {
    pub count: u32,
    pub limited: bool,
    pub missing_owners: bool,
    pub table: RustOpaque<PortTable>,
}

#[frb(sync)]
pub fn network_port_page(
    table: RustOpaque<PortTable>,
    offset: u32,
    indices: Option<RustOpaque<RowIndexes>>,
) -> Vec<PortRecord> {
    page(&table.rows, offset, None, indices.as_deref())
}

#[frb(sync)]
pub fn network_port_group(
    table: RustOpaque<PortTable>,
    protocol: PortProtocol,
    port: u16,
) -> Vec<PortRecord> {
    let start = table.rows.partition_point(|row| row.port < port);
    table.rows[start..]
        .iter()
        .take_while(|row| row.port == port)
        .filter(|row| row.protocol == protocol)
        .cloned()
        .collect()
}

fn format_u16_stack(mut value: u16, buf: &mut [u8; 5]) -> &str {
    let mut i = buf.len();
    loop {
        i -= 1;
        buf[i] = b'0' + (value % 10) as u8;
        value /= 10;
        if value == 0 {
            break;
        }
    }
    std::str::from_utf8(&buf[i..]).unwrap_or("")
}

fn contains_query(haystack: &str, query_lower: &str, ascii: bool) -> bool {
    if query_lower.is_empty() {
        return true;
    }
    if ascii {
        let h = haystack.as_bytes();
        let n = query_lower.as_bytes();
        if h.len() < n.len() {
            return false;
        }
        let first = n[0];
        let limit = h.len() - n.len();
        let mut i = 0;
        while i <= limit {
            if h[i].to_ascii_lowercase() == first && h[i..i + n.len()].eq_ignore_ascii_case(n) {
                return true;
            }
            i += 1;
        }
        false
    } else {
        haystack.to_lowercase().contains(query_lower)
    }
}

pub fn network_port_matches(
    table: RustOpaque<PortTable>,
    protocol: Option<PortProtocol>,
    term: String,
) -> RowSelection {
    let query = term.trim().to_lowercase();
    let ascii = query.is_ascii();
    let numeric = query.bytes().all(|b| b.is_ascii_digit());
    let mut port_buf = [0u8; 5];
    table
        .rows
        .iter()
        .enumerate()
        .filter_map(|(i, row)| {
            (protocol.is_none_or(|p| p == row.protocol)
                && (query.is_empty()
                    || (numeric && format_u16_stack(row.port, &mut port_buf).contains(&query))
                    || row
                        .processes
                        .iter()
                        .any(|owner| contains_query(&owner.name, &query, ascii))))
            .then_some(i as u32)
        })
        .collect()
}

fn control(c: char) -> bool {
    c.is_control() || matches!(c as u32, 0x202a..=0x202e | 0x2066..=0x2069)
}

pub(crate) fn clean_text(value: &str) -> String {
    if !value.chars().any(control) {
        return value.trim().to_owned();
    }
    value
        .chars()
        .filter(|c| !control(*c))
        .collect::<String>()
        .trim()
        .to_owned()
}

fn ipv4(host: &str) -> bool {
    let mut parts = host.split('.');
    (0..4).all(|_| {
        parts.next().is_some_and(|p| {
            p.len() <= 3 && p.bytes().all(|b| b.is_ascii_digit()) && p.parse::<u8>().is_ok()
        })
    }) && parts.next().is_none()
}

fn parse_endpoint(endpoint: &str, mut v6: bool) -> Option<(u16, PortAddress)> {
    let (host, port) = endpoint.rsplit_once(':')?;
    let port = port.parse::<u16>().ok().filter(|&p| p > 0)?;
    let (inside, outside) = if let Some(open) = host.strip_prefix('[') {
        let (inside, suffix) = open.split_once(']')?;
        if !suffix.is_empty() && !suffix.starts_with('%') {
            return None;
        }
        (inside, suffix)
    } else {
        (host, "")
    };
    let (bare, scope) = match inside.find('%') {
        Some(i) if outside.is_empty() => inside.split_at(i),
        Some(_) => return None,
        None => (inside, outside),
    };
    if let Some(interface) = scope.strip_prefix('%') {
        if interface.is_empty()
            || interface
                .chars()
                .any(|c| c.is_whitespace() || control(c) || matches!(c, '/' | '%' | '[' | ']'))
        {
            return None;
        }
    }
    let address = match bare {
        "*" if v6 => "::",
        "*" => "0.0.0.0",
        // lsof may report a mapped IPv4 literal for an IPv6 socket.
        _ if ipv4(bare) => {
            v6 = false;
            bare
        }
        _ if v6 && bare.parse::<std::net::Ipv6Addr>().is_ok() => bare,
        _ => return None,
    };
    Some((
        port,
        PortAddress {
            ipv6: v6,
            address: format!("{address}{scope}"),
        },
    ))
}

fn parse_pid(value: &str) -> Option<u32> {
    value
        .parse()
        .ok()
        .filter(|&n| n > 0 && n <= i32::MAX as u32)
}

fn ss_owners(mut rest: &str) -> Option<Vec<PortOwner>> {
    let mut owners = Vec::new();
    while let Some((_, quoted)) = rest.split_once("(\"") {
        let mut escaped = false;
        let end = quoted.bytes().position(|c| {
            if escaped {
                escaped = false;
                return false;
            }
            if c == b'\\' {
                escaped = true;
            }
            c == b'"'
        })?;
        let name = &quoted[..end];
        rest = &quoted[end + 1..];
        let Some(tail) = rest.strip_prefix(",pid=") else {
            continue;
        };
        let (digits, tail) = tail.split_once(',')?;
        let pid = parse_pid(digits)?;
        let name = if name.contains('\\') {
            let escaped = serde_json::from_str::<String>(&format!("\"{name}\""))
                .unwrap_or_else(|_| name.replace('\\', ""));
            clean_text(&escaped)
        } else {
            clean_text(name)
        };
        owners.push(PortOwner { pid, name });
        rest = tail;
    }
    // One process can own multiple descriptors. Match the final report per PID.
    if owners.len() > 1 {
        owners.reverse();
        owners.sort_by_key(|owner| owner.pid);
        owners.dedup_by_key(|owner| owner.pid);
    }
    Some(owners)
}

type Groups = BTreeMap<(u16, PortProtocol, Vec<PortOwner>), Vec<PortAddress>>;

fn add_binding(
    groups: &mut Groups,
    protocol: PortProtocol,
    endpoint: &str,
    v6: bool,
    owners: Vec<PortOwner>,
) -> Option<()> {
    if endpoint.ends_with(":*") || endpoint.ends_with(":0") {
        return Some(());
    }
    let (port, address) = parse_endpoint(endpoint, v6)?;
    groups
        .entry((port, protocol, owners))
        .or_default()
        .push(address);
    Some(())
}

fn parse_ss(mut line: &str, v6: bool, groups: &mut Groups) -> Option<()> {
    // Consume just the six fixed columns. Process names can contain spaces.
    let mut field = || {
        line = line.trim_start();
        let end = line.find(char::is_whitespace).unwrap_or(line.len());
        let (field, tail) = line.split_at(end);
        line = tail;
        (!field.is_empty()).then_some(field)
    };
    let (protocol, expected) = match field()? {
        "tcp" => (PortProtocol::Tcp, "LISTEN"),
        "udp" => (PortProtocol::Udp, "UNCONN"),
        _ => return None,
    };
    let state = field()?;
    field()?.parse::<u64>().ok()?;
    field()?.parse::<u64>().ok()?;
    let local = field()?;
    field()?;
    if state == expected {
        add_binding(groups, protocol, local, v6, ss_owners(line)?)?;
    }
    Some(())
}

#[derive(Default)]
struct LsofFile<'a> {
    present: bool,
    family: &'a str,
    protocol: &'a str,
    endpoint: &'a str,
    listen: bool,
}

impl LsofFile<'_> {
    fn flush(&mut self, groups: &mut Groups, pid: Option<u32>, name: &str) -> Option<()> {
        if !self.present {
            return Some(());
        }
        let file = std::mem::take(self);
        let pid = pid?;
        if !matches!(file.family, "IPv4" | "IPv6") || file.endpoint.is_empty() {
            return None;
        }
        let protocol = match file.protocol {
            "TCP" if file.listen => PortProtocol::Tcp,
            "UDP" if !file.endpoint.contains("->") => PortProtocol::Udp,
            _ => return Some(()),
        };
        add_binding(
            groups,
            protocol,
            file.endpoint,
            file.family == "IPv6",
            vec![PortOwner {
                pid,
                name: name.into(),
            }],
        )
    }
}

fn collect(raw: &str) -> Option<(Groups, bool)> {
    let mut lines = raw.lines();
    if lines.next()? != "PAGA_NETWORK_PORTS_V1" {
        return None;
    }
    let limited = match lines.next()? {
        "ACCESS FULL" => false,
        "ACCESS LIMITED" => true,
        _ => return None,
    };
    let mut groups = Groups::new();
    let mut format = "";
    let mut file = LsofFile::default();
    let mut pid = None;
    let mut name = String::new();
    for line in lines.by_ref() {
        match line {
            "END_PORTS" if !format.is_empty() => {
                file.flush(&mut groups, pid, &name)?;
                return lines.next().is_none().then_some((groups, limited));
            }
            "SS4" | "SS6" | "LSOF" => {
                file.flush(&mut groups, pid, &name)?;
                format = line;
            }
            "" => continue,
            _ if format == "LSOF" => {
                let mut chars = line.chars();
                let tag = chars.next()?;
                let value = chars.as_str();
                match tag {
                    'p' => {
                        file.flush(&mut groups, pid, &name)?;
                        pid = Some(parse_pid(value)?);
                        name.clear();
                    }
                    'c' => name = clean_text(value),
                    'f' => {
                        file.flush(&mut groups, pid, &name)?;
                        file.present = true;
                    }
                    'P' | 't' | 'n' | 'T' => {
                        file.present = true;
                        match tag {
                            'P' => file.protocol = value,
                            't' => file.family = value,
                            'n' => file.endpoint = value,
                            _ if value.starts_with("ST=") => file.listen = value == "ST=LISTEN",
                            _ => {}
                        }
                    }
                    _ => return None,
                }
            }
            _ if line.trim().is_empty() => continue,
            _ if matches!(format, "SS4" | "SS6") => parse_ss(line, format == "SS6", &mut groups)?,
            _ => return None,
        }
    }
    None
}

pub fn decode_network_ports(output: Vec<u8>) -> Result<PortSample> {
    ensure!(
        output.len() <= 2 * 1024 * 1024,
        "网络端口数据过大，无法读取"
    );
    parse_ports(&String::from_utf8_lossy(&output))
}

#[frb(ignore)]
pub(crate) fn parse_ports(raw: &str) -> Result<PortSample> {
    let (groups, limited) = collect(raw).ok_or_else(|| anyhow!(INVALID))?;
    let mut rows = Vec::with_capacity(groups.len());
    let mut missing_owners = false;
    for ((port, protocol, processes), mut addresses) in groups {
        addresses.sort_unstable();
        addresses.dedup();
        missing_owners |= processes.is_empty();
        rows.push(PortRecord {
            protocol,
            port,
            addresses,
            processes,
            terminable: false,
        });
    }
    // A partially identified binding disqualifies the entire (protocol,port).
    for same in rows.chunk_by_mut(|a, b| (a.port, a.protocol) == (b.port, b.protocol)) {
        let mut owners = HashMap::new();
        let valid = same.iter().all(|row| {
            !row.processes.is_empty()
                && row.processes.iter().all(|owner| {
                    owner.pid > 1
                        && !owner.name.is_empty()
                        && *owners.entry(owner.pid).or_insert(owner.name.as_str()) == owner.name
                })
        });
        for row in same {
            row.terminable = valid;
        }
    }
    Ok(PortSample {
        count: rows.len() as u32,
        missing_owners,
        limited,
        table: RustOpaque::new(PortTable { rows }),
    })
}

#[cfg(test)]
#[path = "port_table_tests.rs"]
mod tests;
