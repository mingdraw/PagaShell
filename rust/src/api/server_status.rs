//! Shared server status parser. Counters stay in the engine. A panel passes
//! only the last sample it accepted, so another reader cannot reset its rates.
use std::collections::{BTreeMap, HashMap};
use std::sync::Arc;

use anyhow::{anyhow, ensure, Result};
use flutter_rust_bridge::frb;

use crate::frb_generated::RustOpaque;

mod storage;

const INVALID: &str = "无法解析服务状态，请检查远端系统及读取权限";
type Sections<'a> = HashMap<&'a str, Vec<&'a str>>;

pub struct StatusFilesystem {
    pub mount: String,
    pub device: String,
    pub name: Option<String>,
    pub total: i64,
    pub used: i64,
    pub available: i64,
}

pub struct StatusDisk {
    pub id: String,
    pub name: String,
    pub devices: Vec<String>,
    pub total: i64,
    pub used: Option<i64>,
    pub available: Option<i64>,
    pub filesystem_indices: Vec<u32>,
}

pub struct StatusStorage {
    pub filesystems: Vec<StatusFilesystem>,
    pub disks: Vec<StatusDisk>,
}

pub struct StatusCore {
    pub id: u32,
    pub fraction: Option<f64>,
}

pub struct StatusThroughput {
    pub name: String,
    pub read_per_second: Option<f64>,
    pub write_per_second: Option<f64>,
}

pub struct StatusSample {
    pub system: String,
    pub system_release: Option<String>,
    pub architecture: Option<String>,
    pub uptime_seconds: f64,
    pub load_average: Vec<f64>,
    pub memory_total: i64,
    pub memory_available: i64,
    pub swap_total: Option<i64>,
    pub swap_used: Option<i64>,
    pub cpu_fraction: Option<f64>,
    pub cores: Vec<StatusCore>,
    pub network: Vec<StatusThroughput>,
    pub disks: Vec<StatusThroughput>,
    /// None means the caller can reuse its exact preceding storage view.
    pub storage: Option<StatusStorage>,
    pub baseline: RustOpaque<StatusBaseline>,
}

#[frb(ignore)]
#[derive(Clone, Copy, Default)]
struct Cpu {
    total: i64,
    idle: i64,
}

impl Cpu {
    fn fraction(self, previous: Self) -> Option<f64> {
        let total = self.total - previous.total;
        let idle = self.idle - previous.idle;
        (total > 0 && (0..=total).contains(&idle)).then(|| (total - idle) as f64 / total as f64)
    }

    fn linux(mut fields: std::str::SplitWhitespace<'_>) -> Option<Self> {
        let mut counters = Self::default();
        let mut count = 0;
        // guest and guest_nice are already included in user and nice.
        for (index, value) in fields.by_ref().take(8).enumerate() {
            let tick = positive_or_zero(value)?;
            counters.total = counters.total.checked_add(tick)?;
            if index == 3 || index == 4 {
                counters.idle += tick;
            }
            count += 1;
        }
        (count >= 4).then_some(counters)
    }
}

#[frb(ignore)]
#[derive(Default)]
struct Devices {
    entries: HashMap<String, (i64, i64)>,
    // Preserve the collector order without sorting on every poll.
    order: Vec<String>,
}

impl Devices {
    fn insert(&mut self, name: &str, read: i64, write: i64) {
        if let Some(old) = self.entries.get_mut(name) {
            *old = (read, write);
        } else {
            self.order.push(name.into());
            self.entries.insert(name.into(), (read, write));
        }
    }

    fn rates(&mut self, old: Option<&Self>, elapsed: f64) -> Vec<StatusThroughput> {
        std::mem::take(&mut self.order)
            .into_iter()
            .map(|name| {
                let (read, write) = self.entries[&name];
                let prev = old.and_then(|d| d.entries.get(&name));
                let rate = |now: i64, prior: i64| {
                    (now >= prior && elapsed > 0.0)
                        .then(|| (now - prior) as f64 / elapsed)
                        .filter(|n| n.is_finite())
                };
                StatusThroughput {
                    name,
                    read_per_second: prev.and_then(|p| rate(read, p.0)),
                    write_per_second: prev.and_then(|p| rate(write, p.1)),
                }
            })
            .collect()
    }
}

#[frb(ignore)]
#[derive(Default)]
struct Counters {
    cpu: Cpu,
    cores: BTreeMap<u32, Cpu>,
    network: Devices,
    disks: Devices,
}

pub struct StatusBaseline {
    session_id: Option<u32>,
    mac: bool,
    uptime: f64,
    counters: Counters,
    storage: Arc<storage::Source>,
    storage_version: Option<u64>,
}

impl StatusBaseline {
    #[frb(ignore)]
    pub(crate) fn matches_storage_version(&self, session_id: u32, version: u64) -> bool {
        self.session_id == Some(session_id) && self.storage_version == Some(version)
    }
}

#[frb(ignore)]
#[derive(Default)]
struct Reading {
    counters: Counters,
    measured_cpu: Option<f64>,
    total: i64,
    available: i64,
    swap_total: Option<i64>,
    swap_used: Option<i64>,
    release: Option<String>,
}

fn positive_or_zero(text: &str) -> Option<i64> {
    text.parse().ok().filter(|n| *n >= 0)
}

fn first<'a>(sections: &Sections<'a>, key: &str) -> Option<&'a str> {
    sections.get(key)?.first().copied()
}

pub fn decode_server_status(
    output: Vec<u8>,
    previous: Option<RustOpaque<StatusBaseline>>,
) -> Result<StatusSample> {
    ensure!(output.len() <= 512 * 1024, "服务状态数据过大");
    let text = std::str::from_utf8(&output).map_err(|_| anyhow!("服务状态输出格式无效"))?;
    parse_status(text, None, previous.as_deref())
}

#[frb(ignore)]
pub(crate) fn parse_status(
    output: &str,
    session_id: Option<u32>,
    previous: Option<&StatusBaseline>,
) -> Result<StatusSample> {
    parse_status_with_storage_hint(output, session_id, previous, None, false)
}

#[frb(ignore)]
pub(crate) fn parse_status_with_storage_hint(
    output: &str,
    session_id: Option<u32>,
    previous: Option<&StatusBaseline>,
    storage_version: Option<u64>,
    reuse_storage: bool,
) -> Result<StatusSample> {
    let mut sections = Sections::new();
    let mut current = None;
    let mut ended = false;
    for line in output.lines().map(str::trim).filter(|s| !s.is_empty()) {
        if let Some(section) = line.strip_prefix("PAGASHELL_STATUS_") {
            if section == "END" {
                ended = true;
                break;
            }
            let part = sections.entry(section).or_default();
            part.clear();
            current = Some(part);
        } else if let Some(part) = current.as_mut() {
            part.push(line);
        }
    }
    let mac = match first(&sections, "OS") {
        Some("Linux") => false,
        Some("Darwin") => true,
        Some(_) => return Err(anyhow!("服务状态仅支持 Linux 和 macOS")),
        None => return Err(anyhow!(INVALID)),
    };
    ensure!(ended, INVALID);
    let uptime = sections
        .get("UPTIME")
        .filter(|v| v.len() == 1)
        .and_then(|v| v[0].split_whitespace().next()?.parse::<f64>().ok())
        .filter(|v| v.is_finite() && *v > 0.0)
        .ok_or_else(|| anyhow!(INVALID))?;
    let reading = if mac {
        mac_status(&sections)
    } else {
        linux_status(&sections)
    }
    .ok_or_else(|| anyhow!(INVALID))?;
    ensure!(reading.total > 0, INVALID);
    let mut counters = reading.counters;
    let same_source = previous.filter(|p| p.session_id == session_id && p.mac == mac);
    let before = same_source.filter(|p| uptime > p.uptime);
    let elapsed = before.map_or(0.0, |p| uptime - p.uptime);
    let cpu_fraction = reading
        .measured_cpu
        .or_else(|| counters.cpu.fraction(before?.counters.cpu));
    let cores = counters
        .cores
        .iter()
        .map(|(&id, c)| StatusCore {
            id,
            fraction: before.and_then(|p| c.fraction(*p.counters.cores.get(&id)?)),
        })
        .collect();
    let network = counters
        .network
        .rates(before.map(|p| &p.counters.network), elapsed);
    let disks = counters
        .disks
        .rates(before.map(|p| &p.counters.disks), elapsed);
    let (key, storage) = if reuse_storage {
        if let Some(prev) = same_source {
            (prev.storage.clone(), None)
        } else {
            storage::read(&sections, mac, None)
        }
    } else {
        storage::read(&sections, mac, same_source.map(|p| &p.storage))
    };
    Ok(StatusSample {
        system: if mac { "macOS" } else { "Linux" }.into(),
        system_release: reading.release,
        architecture: first(&sections, "ARCHITECTURE").map(str::to_owned),
        uptime_seconds: uptime,
        load_average: load_average(first(&sections, "LOAD").unwrap_or_default()),
        memory_total: reading.total,
        memory_available: reading.available.clamp(0, reading.total),
        swap_total: reading.swap_total,
        swap_used: reading.swap_used,
        cpu_fraction,
        cores,
        network,
        disks,
        storage,
        baseline: RustOpaque::new(StatusBaseline {
            session_id,
            mac,
            uptime,
            counters,
            storage: key,
            storage_version,
        }),
    })
}

fn load_average(line: &str) -> Vec<f64> {
    let values: Vec<_> = line
        .split(|c: char| !c.is_ascii_digit() && c != '.')
        .filter_map(|n| n.parse::<f64>().ok().filter(|v| v.is_finite()))
        .take(3)
        .collect();
    if values.len() == 3 {
        values
    } else {
        Vec::new()
    }
}

fn linux_status(sections: &Sections<'_>) -> Option<Reading> {
    let mut reading = Reading::default();
    let mut rows = sections.get("CPU")?.iter();
    let mut first = rows.next()?.split_whitespace();
    if first.next()? != "cpu" {
        return None;
    }
    reading.counters.cpu = Cpu::linux(first)?;
    for row in rows {
        let mut fields = row.split_whitespace();
        let id = fields
            .next()
            .and_then(|n| n.strip_prefix("cpu")?.parse::<u32>().ok());
        if let (Some(id), Some(cpu)) = (id, Cpu::linux(fields)) {
            reading.counters.cores.insert(id, cpu);
        }
    }

    let mut mem = HashMap::new();
    for line in sections.get("MEMORY")? {
        let mut fields = line.split_whitespace();
        if let (Some(key), Some(value)) = (fields.next(), fields.next()) {
            let field = key.trim_end_matches(':');
            if matches!(
                field,
                "MemTotal"
                    | "MemAvailable"
                    | "MemFree"
                    | "Buffers"
                    | "Cached"
                    | "SReclaimable"
                    | "Shmem"
                    | "SwapTotal"
                    | "SwapFree"
            ) {
                mem.insert(field, positive_or_zero(value)?.checked_mul(1024)?);
            }
        }
    }
    reading.total = *mem.get("MemTotal")?;
    reading.available = match mem.get("MemAvailable") {
        Some(&value) => value,
        None => {
            let mut sum = *mem.get("MemFree")?;
            for key in ["Buffers", "Cached", "SReclaimable"] {
                sum = sum.checked_add(mem.get(key).copied().unwrap_or(0))?;
            }
            sum - mem.get("Shmem").copied().unwrap_or(0)
        }
    };
    reading.swap_total = mem.get("SwapTotal").copied();
    reading.swap_used = reading
        .swap_total
        .zip(mem.get("SwapFree"))
        .map(|(total, free)| (total - free).clamp(0, total));
    reading.release = linux_release(
        sections
            .get("OS_RELEASE")
            .map(Vec::as_slice)
            .unwrap_or_default(),
    );

    for line in sections.get("NETWORK").into_iter().flatten() {
        let Some((name, rest)) = line.split_once(':') else {
            continue;
        };
        let name = name.trim();
        if name.is_empty() || name == "lo" {
            continue;
        }
        let mut fields = rest.split_whitespace();
        let read = fields.next();
        let write = fields.nth(7);
        if fields.nth(6).is_some() {
            reading.counters.network.insert(
                name,
                positive_or_zero(read?)?,
                positive_or_zero(write?)?,
            );
        }
    }
    for line in sections.get("DISKS").into_iter().flatten() {
        let mut fields = line.split_whitespace();
        let name = fields.next()?;
        let read = fields.nth(2);
        let write = fields.nth(3);
        // Linux block statistics are always in 512-byte sectors.
        if fields.nth(3).is_some() {
            reading.counters.disks.insert(
                name,
                positive_or_zero(read?)?.checked_mul(512)?,
                positive_or_zero(write?)?.checked_mul(512)?,
            );
        }
    }
    Some(reading)
}

fn linux_release(lines: &[&str]) -> Option<String> {
    let mut values = HashMap::new();
    for line in lines {
        let Some((key, raw)) = line.split_once('=') else {
            continue;
        };
        let value = raw.trim();
        let value = if let Some(inner) = value.strip_prefix('"').and_then(|v| v.strip_suffix('"')) {
            let mut text = String::with_capacity(inner.len());
            let mut chars = inner.chars().peekable();
            while let Some(c) = chars.next() {
                if c == '\\' && matches!(chars.peek(), Some('"' | '\\' | '$' | '\x60')) {
                    text.push(chars.next()?);
                } else {
                    text.push(c);
                }
            }
            text
        } else {
            value
                .strip_prefix('\'')
                .and_then(|v| v.strip_suffix('\''))
                .unwrap_or(value)
                .to_owned()
        };
        if !value.is_empty() {
            values.insert(key, value);
        }
    }
    match (values.get("NAME"), values.get("VERSION_ID")) {
        (Some(name), Some(version)) => Some(format!("{name} {version}")),
        _ => values
            .remove("PRETTY_NAME")
            .or_else(|| values.remove("NAME")),
    }
}

fn mac_status(sections: &Sections<'_>) -> Option<Reading> {
    let mut reading = Reading::default();
    let counters = &mut reading.counters;
    for line in sections.get("MAC_CPU_CORES").into_iter().flatten() {
        let mut fields = line.split_whitespace();
        let id = fields
            .next()
            .and_then(|f| f.strip_prefix("cpu")?.parse::<u32>().ok());
        let total = fields.next().and_then(positive_or_zero);
        let idle = fields.next().and_then(positive_or_zero);
        if let (Some(id), Some(total), Some(idle), None) = (id, total, idle, fields.next()) {
            if idle <= total {
                counters.cores.insert(id, Cpu { total, idle });
            }
        }
    }
    for core in counters.cores.values() {
        counters.cpu.total = counters.cpu.total.checked_add(core.total)?;
        counters.cpu.idle = counters.cpu.idle.checked_add(core.idle)?;
    }
    // Older recordings used the last top sample instead of Mach ticks.
    reading.measured_cpu = sections.get("MAC_CPU").and_then(|lines| {
        let line = lines.iter().rfind(|l| l.starts_with("CPU usage:"))?;
        let pct = line
            .split_once("% idle")?
            .0
            .split_whitespace()
            .next_back()?
            .parse::<f64>()
            .ok()?;
        Some(1.0 - pct / 100.0)
    });
    if reading
        .measured_cpu
        .is_some_and(|n| !(0.0..=1.0).contains(&n))
    {
        return None;
    }
    let mut lines = sections.get("MAC_MEMORY")?.iter().copied();
    let total = first(sections, "MAC_MEMORY_TOTAL").or_else(|| lines.next())?;
    reading.total = positive_or_zero(total)?;
    let page_size = positive_or_zero(
        lines
            .next()?
            .split_once("page size of ")?
            .1
            .split_once(" bytes")?
            .0,
    )?;
    let mut pages = HashMap::new();
    for line in lines {
        if let Some((name, value)) = line.split_once(':') {
            if let Some(number) = value.trim().strip_suffix('.').and_then(positive_or_zero) {
                pages.insert(name, number);
            }
        }
    }
    reading.available = pages
        .get("Pages free")?
        .checked_add(*pages.get("Pages inactive")?)?
        .checked_add(pages.get("Pages speculative").copied().unwrap_or(0))?
        .checked_mul(page_size)?;
    if let Some(swap) = sections.get("MAC_SWAP") {
        let line = swap.join(" ");
        if let (Some(total), Some(used)) =
            (swap_bytes(&line, "total = "), swap_bytes(&line, "used = "))
        {
            reading.swap_total = Some(total);
            reading.swap_used = Some(used.min(total));
        }
    }
    reading.release = first(sections, "MAC_VERSION").map(|v| format!("macOS {v}"));

    for line in sections.get("MAC_NETWORK").into_iter().flatten() {
        if !line.contains("<Link#") {
            continue;
        }
        let mut fields = line.split_whitespace();
        let name = fields.next()?;
        if name.ends_with('*') || name == "lo0" {
            continue;
        }
        // Link records may omit their hardware address; count from the right.
        let write = fields.nth_back(1);
        let read = fields.nth_back(2);
        if fields.nth(3).is_some() {
            counters
                .network
                .insert(name, positive_or_zero(read?)?, positive_or_zero(write?)?);
        }
    }
    let mut pending = None;
    for &line in sections.get("MAC_DISKS").into_iter().flatten() {
        if line.contains("<class IOBlockStorageDriver,") {
            pending = None;
        }
        if line.contains("\"Statistics\"") {
            let field = |key| {
                let rest = line.split_once(key)?.1;
                positive_or_zero(&rest[..rest.bytes().take_while(u8::is_ascii_digit).count()])
            };
            pending = field("\"Bytes (Read)\"=").zip(field("\"Bytes (Write)\"="));
        }
        if let Some(name) = line
            .split_once("\"BSD Name\" = \"")
            .and_then(|(_, tail)| tail.split_once('"').map(|s| s.0))
        {
            if name
                .strip_prefix("disk")
                .is_some_and(|id| !id.is_empty() && id.bytes().all(|b| b.is_ascii_digit()))
            {
                if let Some((read, write)) = pending.take() {
                    counters.disks.insert(name, read, write);
                }
            }
        }
    }
    Some(reading)
}

fn swap_bytes(line: &str, label: &str) -> Option<i64> {
    let rest = line.split_once(label)?.1;
    let end = rest
        .find(|c: char| !c.is_ascii_digit() && c != '.')
        .unwrap_or(rest.len());
    let amount = rest[..end].parse::<f64>().ok()?;
    let shift = match rest[end..].chars().next() {
        Some('K') => 10,
        Some('M') => 20,
        Some('G') => 30,
        Some('T') => 40,
        _ => 0,
    };
    let bytes = amount * (1i64 << shift) as f64;
    (bytes.is_finite() && (0.0..i64::MAX as f64).contains(&bytes)).then(|| bytes.round() as i64)
}

#[cfg(test)]
#[path = "server_status_tests.rs"]
mod tests;
