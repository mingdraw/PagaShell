//! Pure-Rust parsers for SSH server profile, status, processes, ports, and Docker outputs.
use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};

use serde_json::{json, Map, Value};

use crate::api::docker::DockerResourceKind;

use super::ops_parsers::{scrub_agent_output, truncate_tool_output};

// =============================================================================
// Server Profile Parser (`lib/infrastructure/ssh/server_profile_parser.dart`)
// =============================================================================

pub(crate) fn parse_server_profile(raw: &str) -> Value {
    let mut fields: HashMap<String, String> = HashMap::new();
    let mut sysctl: Map<String, Value> = Map::new();
    let mut packages: BTreeSet<String> = BTreeSet::new();
    let mut disks: Vec<Value> = Vec::new();
    let mut services: Vec<Value> = Vec::new();

    for line in raw.split('\n') {
        let Some((key, raw_val)) = line.split_once('=') else {
            continue;
        };
        if key.is_empty() {
            continue;
        }
        let value = raw_val.trim();
        if value.is_empty() {
            continue;
        }
        if let Some(sub) = key.strip_prefix("sysctl.") {
            if sysctl.len() < 32 {
                sysctl.insert(sub.to_owned(), Value::String(value.to_owned()));
            }
            continue;
        }
        match key {
            "package" => {
                if packages.len() < 10 {
                    packages.insert(value.to_owned());
                }
            }
            "disk" => {
                let parts: Vec<&str> = value.split('|').collect();
                if parts.len() == 3 && disks.len() < 64 {
                    let size_bytes = parts[1].parse::<i64>().ok().map(Value::from);
                    let rotational = match parts[2] {
                        "0" => Some(false),
                        "1" => Some(true),
                        _ => None,
                    };
                    let medium = match rotational {
                        Some(true) => Value::String("HDD".into()),
                        Some(false) => Value::String("SSD".into()),
                        None => Value::Null,
                    };
                    disks.push(json!({
                        "name": parts[0],
                        "sizeBytes": size_bytes,
                        "rotational": rotational,
                        "medium": medium,
                    }));
                }
            }
            "service" => {
                let parts: Vec<&str> = value.split('|').collect();
                if parts.len() == 3 && services.len() < 32 {
                    services.push(json!({
                        "name": parts[0],
                        "version": if parts[1].is_empty() { Value::Null } else { Value::String(parts[1].to_owned()) },
                        "status": if parts[2].is_empty() { Value::Null } else { Value::String(parts[2].to_owned()) },
                    }));
                }
            }
            _ => {
                if fields.len() < 24 {
                    fields.insert(key.to_owned(), value.to_owned());
                }
            }
        }
    }

    let field = |k: &str| -> Option<String> {
        let v = fields.get(k)?;
        if v.len() >= 2
            && ((v.starts_with('"') && v.ends_with('"'))
                || (v.starts_with('\'') && v.ends_with('\'')))
        {
            Some(v[1..v.len() - 1].to_owned())
        } else {
            Some(v.clone())
        }
    };
    let number = |k: &str| -> Option<i64> { field(k)?.parse::<i64>().ok() };
    let darwin_swap = |field_name: &str| -> Option<i64> {
        let swap_usage = field("swap_usage")?;
        let needle = field_name;
        let pos = swap_usage.find(needle)?;
        let after = swap_usage[pos + needle.len()..].trim_start();
        let after = after.strip_prefix('=')?.trim_start();
        let num_end = after
            .find(|c: char| !(c.is_ascii_digit() || c == '.'))
            .unwrap_or(after.len());
        let amount = after[..num_end].parse::<f64>().ok()?;
        if !amount.is_finite() || amount > 1e9 {
            return None;
        }
        let unit = after[num_end..].trim_start().chars().next()?;
        let shift = match unit {
            'K' => 10,
            'M' => 20,
            'G' => 30,
            'T' => 40,
            'P' => 50,
            _ => return None,
        };
        Some((amount * ((1u64 << shift) as f64)).round() as i64)
    };

    json!({
        "system": field("system").unwrap_or_else(|| "unknown".into()),
        "kernel": field("kernel"),
        "architecture": field("architecture"),
        "distribution": field("PRETTY_NAME"),
        "distributionId": field("ID"),
        "distributionVersion": field("VERSION_ID"),
        "virtualization": field("virtualization"),
        "initSystem": field("init"),
        "user": field("user"),
        "privilege": field("privilege"),
        "packageManagers": packages.into_iter().collect::<Vec<_>>(),
        "cpuCores": number("cpu_cores"),
        "memoryBytes": number("memory_bytes"),
        "memoryAvailableBytes": number("available_bytes"),
        "swapBytes": number("swap_bytes").or_else(|| darwin_swap("total")),
        "swapFreeBytes": number("swap_free_bytes").or_else(|| darwin_swap("free")),
        "softOpenFiles": field("nofile_soft"),
        "hardOpenFiles": field("nofile_hard"),
        "transparentHugePages": field("thp"),
        "sysctl": Value::Object(sysctl),
        "disks": disks,
        "services": services,
    })
}

// =============================================================================
// Server Status Parser (`server_status_parser.dart` + `server_status_storage_parser.dart`)
// =============================================================================

#[derive(Clone)]
struct FsUsage {
    mount: String,
    device: Option<String>,
    total: i64,
    used: i64,
    available: i64,
}

impl FsUsage {
    fn fraction(&self) -> f64 {
        if self.used + self.available > 0 {
            ((self.used as f64) / ((self.used + self.available) as f64)).clamp(0.0, 1.0)
        } else {
            0.0
        }
    }
}

struct DiskUsageItem {
    name: String,
    devices: Vec<String>,
    total: i64,
    used: Option<i64>,
    available: Option<i64>,
}

struct DiskGroup {
    devices: Vec<String>,
    name: Option<String>,
    device_capacity: Option<i64>,
    counted: HashSet<String>,
    mounts: HashSet<String>,
    filesystems: Vec<FsUsage>,
    total: i64,
    used: i64,
    available: i64,
}

impl DiskGroup {
    fn new(devices: Vec<String>) -> Self {
        Self {
            devices,
            name: None,
            device_capacity: None,
            counted: HashSet::new(),
            mounts: HashSet::new(),
            filesystems: Vec::new(),
            total: 0,
            used: 0,
            available: 0,
        }
    }

    fn add(
        &mut self,
        fs: &FsUsage,
        identity: String,
        total: Option<i64>,
        used: Option<i64>,
        available: Option<i64>,
    ) {
        if self.mounts.insert(fs.mount.clone()) {
            self.filesystems.push(fs.clone());
        }
        if !self.counted.insert(identity) {
            return;
        }
        self.total += total.unwrap_or(fs.total);
        self.used += used.unwrap_or(fs.used);
        self.available += available.unwrap_or(fs.available);
    }

    fn build(self) -> DiskUsageItem {
        let name = self.name.unwrap_or_else(|| self.devices.join(" + "));
        if self.counted.is_empty() {
            DiskUsageItem {
                name,
                devices: self.devices,
                total: self.device_capacity.unwrap_or(0),
                used: None,
                available: None,
            }
        } else {
            DiskUsageItem {
                name,
                devices: self.devices,
                total: self.total,
                used: Some(self.used),
                available: Some(self.available),
            }
        }
    }
}

pub(crate) fn parse_server_status_snapshot(
    session_id: &str,
    output: &str,
) -> Result<Value, String> {
    let mut sections: HashMap<String, Vec<String>> = HashMap::new();
    let mut section: Option<String> = None;
    let mut ended = false;
    for line in output.split('\n') {
        let text = line.trim();
        if let Some(name) = text.strip_prefix("PAGASHELL_STATUS_") {
            if name == "END" {
                ended = true;
                break;
            }
            section = Some(name.to_owned());
            sections.entry(name.to_owned()).or_default();
        } else if let Some(sec) = &section {
            if !text.is_empty() {
                sections
                    .entry(sec.clone())
                    .or_default()
                    .push(text.to_owned());
            }
        }
    }
    let os = sections
        .get("OS")
        .and_then(|v| v.first())
        .map(String::as_str);
    if let Some(o) = os {
        if o != "Linux" && o != "Darwin" {
            return Err("服务状态仅支持 Linux 和 macOS".into());
        }
    }
    if !ended || os.is_none() {
        return Err("无法解析服务状态，请检查远端系统及读取权限".into());
    }

    let parse_err = || "无法解析服务状态，请检查远端系统及读取权限".to_owned();
    if os == Some("Darwin") {
        return parse_mac_status(session_id, &sections).ok_or_else(parse_err);
    }

    let uptime: f64 = sections
        .get("UPTIME")
        .and_then(|v| {
            if v.len() == 1 {
                v[0].split_whitespace().next()
            } else {
                None
            }
        })
        .and_then(|s| s.parse().ok())
        .ok_or_else(parse_err)?;
    let cpu_lines = sections
        .get("CPU")
        .filter(|v| !v.is_empty())
        .ok_or_else(parse_err)?;
    let cpu_fields: Vec<&str> = cpu_lines[0].split_whitespace().collect();
    if cpu_fields.first().copied() != Some("cpu") || uptime <= 0.0 {
        return Err(parse_err());
    }
    let mut ticks = Vec::new();
    for tok in cpu_fields.iter().skip(1).take(8) {
        ticks.push(tok.parse::<i64>().map_err(|_| parse_err())?);
    }
    if ticks.len() < 4 {
        return Err(parse_err());
    }
    let mut core_ids = HashSet::new();
    for line in cpu_lines.iter().skip(1) {
        let f: Vec<&str> = line.split_whitespace().collect();
        if let Some(rest) = f.first().and_then(|s| s.strip_prefix("cpu")) {
            if let Ok(id) = rest.parse::<usize>() {
                let mut valid = true;
                let mut count = 0;
                for tok in f.iter().skip(1).take(8) {
                    if tok.parse::<i64>().ok().is_some_and(|n| n >= 0) {
                        count += 1;
                    } else {
                        valid = false;
                        break;
                    }
                }
                if valid && count >= 4 {
                    core_ids.insert(id);
                }
            }
        }
    }

    let mut memory: HashMap<String, i64> = HashMap::new();
    for line in sections.get("MEMORY").ok_or_else(parse_err)? {
        let f: Vec<&str> = line.split_whitespace().collect();
        if f.len() >= 2 {
            let k = f[0].replace(':', "");
            let v = f[1].parse::<i64>().map_err(|_| parse_err())? * 1024;
            memory.insert(k, v);
        }
    }
    let total = *memory.get("MemTotal").ok_or_else(parse_err)?;
    if total <= 0 {
        return Err(parse_err());
    }
    let available = if let Some(&v) = memory.get("MemAvailable") {
        v
    } else {
        let free = *memory.get("MemFree").ok_or_else(parse_err)?;
        free + memory.get("Buffers").copied().unwrap_or(0)
            + memory.get("Cached").copied().unwrap_or(0)
            + memory.get("SReclaimable").copied().unwrap_or(0)
            - memory.get("Shmem").copied().unwrap_or(0)
    };
    let swap_total = memory.get("SwapTotal").copied();
    let swap_used = match (swap_total, memory.get("SwapFree").copied()) {
        (Some(st), Some(sf)) => Some((st - sf).clamp(0, st)),
        _ => None,
    };

    let filesystems = parse_filesystems(sections.get("FILESYSTEMS"));
    let storage = parse_linux_storage(
        sections.get("LINUX_STORAGE"),
        &filesystems,
        sections.get("LINUX_DEVICE_ALIASES"),
    );
    let system_label = linux_release(sections.get("OS_RELEASE")).unwrap_or_else(|| "Linux".into());
    let architecture = sections
        .get("ARCHITECTURE")
        .and_then(|v| v.first())
        .cloned();
    let load_avg = parse_load_average(sections.get("LOAD"));

    Ok(format_server_status_json(
        session_id,
        &system_label,
        architecture.as_deref(),
        uptime,
        None,
        core_ids.len(),
        &load_avg,
        total,
        available.clamp(0, total),
        swap_total,
        swap_used,
        &storage,
        &filesystems,
    ))
}

fn parse_filesystems(lines: Option<&Vec<String>>) -> Vec<FsUsage> {
    let mut result = Vec::new();
    let Some(lines) = lines else {
        return result;
    };
    for line in lines {
        let fields: Vec<&str> = line.split_whitespace().collect();
        if fields.len() < 6 {
            continue;
        }
        let Ok(blocks) = fields[1].parse::<i64>() else {
            continue;
        };
        let total = blocks * 1024;
        if total <= 0 {
            continue;
        }
        let (Ok(used_b), Ok(avail_b)) = (fields[2].parse::<i64>(), fields[3].parse::<i64>()) else {
            continue;
        };
        let mount_idx = if fields.len() >= 9 && fields[7].ends_with('%') {
            8
        } else {
            5
        };
        result.push(FsUsage {
            mount: fields[mount_idx..].join(" "),
            device: Some(fields[0].to_owned()),
            total,
            used: used_b * 1024,
            available: avail_b * 1024,
        });
    }
    result
}

fn linux_release(lines: Option<&Vec<String>>) -> Option<String> {
    let lines = lines?;
    let mut values: HashMap<String, String> = HashMap::new();
    for line in lines {
        let Some((k, raw)) = line.split_once('=') else {
            continue;
        };
        if k.is_empty() {
            continue;
        }
        let mut val = raw.trim().to_owned();
        if val.len() >= 2 && val.starts_with('"') && val.ends_with('"') {
            let inner = &val[1..val.len() - 1];
            val = inner
                .replace("\\\"", "\"")
                .replace("\\\\", "\\")
                .replace("\\$", "$")
                .replace("\\`", "`");
        } else if val.len() >= 2 && val.starts_with('\'') && val.ends_with('\'') {
            val = val[1..val.len() - 1].to_owned();
        }
        if !val.is_empty() {
            values.insert(k.to_owned(), val);
        }
    }
    match (values.get("NAME"), values.get("VERSION_ID")) {
        (Some(n), Some(v)) => Some(format!("{n} {v}")),
        _ => values
            .get("PRETTY_NAME")
            .or_else(|| values.get("NAME"))
            .cloned(),
    }
}

fn parse_load_average(lines: Option<&Vec<String>>) -> Vec<f64> {
    let Some(first) = lines.and_then(|l| l.first()) else {
        return Vec::new();
    };
    let mut vals = Vec::new();
    let bytes = first.as_bytes();
    let mut i = 0;
    while i < bytes.len() && vals.len() < 3 {
        if bytes[i].is_ascii_digit() {
            let start = i;
            while i < bytes.len() && bytes[i].is_ascii_digit() {
                i += 1;
            }
            if i + 1 < bytes.len() && bytes[i] == b'.' && bytes[i + 1].is_ascii_digit() {
                i += 1;
                while i < bytes.len() && bytes[i].is_ascii_digit() {
                    i += 1;
                }
            }
            if let Ok(v) = first[start..i].parse::<f64>() {
                vals.push(v);
            }
        } else {
            i += 1;
        }
    }
    if vals.len() == 3 {
        vals
    } else {
        Vec::new()
    }
}

fn strip_dev(val: Option<&Value>) -> String {
    match val.and_then(Value::as_str) {
        Some(s) => s.strip_prefix("/dev/").unwrap_or(s).to_owned(),
        None => String::new(),
    }
}

fn parse_json_section(lines: Option<&Vec<String>>) -> Value {
    let Some(lines) = lines else {
        return Value::Object(Map::new());
    };
    if lines.is_empty() {
        return Value::Object(Map::new());
    }
    serde_json::from_str(&lines.join("\n")).unwrap_or_else(|_| Value::Object(Map::new()))
}

fn json_int(val: Option<&Value>) -> Option<i64> {
    match val? {
        Value::Number(n) => n.as_i64().or_else(|| n.as_f64().map(|f| f as i64)),
        Value::String(s) => s.parse().ok(),
        _ => None,
    }
}

fn parse_linux_storage(
    lines: Option<&Vec<String>>,
    filesystems: &[FsUsage],
    device_aliases: Option<&Vec<String>>,
) -> Vec<DiskUsageItem> {
    let data = parse_json_section(lines);
    let mut nodes: HashMap<String, Value> = HashMap::new();
    let mut aliases: HashMap<String, String> = HashMap::new();
    let mut parents: HashMap<String, HashSet<String>> = HashMap::new();

    fn visit(
        val: &Value,
        parent: Option<&str>,
        nodes: &mut HashMap<String, Value>,
        aliases: &mut HashMap<String, String>,
        parents: &mut HashMap<String, HashSet<String>>,
    ) {
        let Some(obj) = val.as_object() else {
            return;
        };
        let id = strip_dev(obj.get("kname").or_else(|| obj.get("name")));
        if id.is_empty() {
            return;
        }
        let name_id = strip_dev(obj.get("name"));
        let parent_id = strip_dev(obj.get("pkname"));
        nodes.insert(id.clone(), val.clone());
        aliases.insert(name_id, id.clone());
        aliases.insert(id.clone(), id.clone());
        if let Some(p) = parent {
            parents.entry(id.clone()).or_default().insert(p.to_owned());
        }
        if !parent_id.is_empty() {
            parents.entry(id.clone()).or_default().insert(parent_id);
        }
        if let Some(children) = obj.get("children").and_then(Value::as_array) {
            for child in children {
                visit(child, Some(&id), nodes, aliases, parents);
            }
        }
    }

    if let Some(bds) = data.get("blockdevices").and_then(Value::as_array) {
        for node in bds {
            visit(node, None, &mut nodes, &mut aliases, &mut parents);
        }
    }
    if let Some(alias_lines) = device_aliases {
        for line in alias_lines {
            let fields: Vec<&str> = line.split('\t').collect();
            if fields.len() != 2 {
                continue;
            }
            let src = fields[0].strip_prefix("/dev/").unwrap_or(fields[0]);
            let dst = fields[1].strip_prefix("/dev/").unwrap_or(fields[1]);
            if !src.is_empty() && !dst.is_empty() {
                let resolved = aliases.get(dst).cloned().unwrap_or_else(|| dst.to_owned());
                aliases.insert(src.to_owned(), resolved);
            }
        }
    }

    fn roots(
        id: &str,
        visited: &mut HashSet<String>,
        aliases: &HashMap<String, String>,
        nodes: &HashMap<String, Value>,
        parents: &HashMap<String, HashSet<String>>,
    ) -> HashSet<String> {
        let resolved = aliases.get(id).map(String::as_str).unwrap_or(id);
        if !visited.insert(resolved.to_owned()) {
            return HashSet::new();
        }
        if nodes
            .get(resolved)
            .and_then(|v| v.get("type"))
            .and_then(Value::as_str)
            == Some("disk")
        {
            let mut set = HashSet::new();
            set.insert(resolved.to_owned());
            return set;
        }
        let mut out = HashSet::new();
        if let Some(ps) = parents.get(resolved) {
            for p in ps {
                let mut v2 = visited.clone();
                out.extend(roots(p, &mut v2, aliases, nodes, parents));
            }
        }
        out
    }

    let mut uuid_devices: HashMap<String, HashSet<String>> = HashMap::new();
    for (k, node) in &nodes {
        if let Some(uuid) = node.get("uuid").and_then(Value::as_str) {
            if !uuid.is_empty() {
                let mut vis = HashSet::new();
                uuid_devices
                    .entry(uuid.to_owned())
                    .or_default()
                    .extend(roots(k, &mut vis, &aliases, &nodes, &parents));
            }
        }
    }

    let mut groups: BTreeMap<String, DiskGroup> = BTreeMap::new();
    let mut order: Vec<String> = Vec::new();
    for fs in filesystems {
        let dev = fs
            .device
            .as_deref()
            .map(|d| d.strip_prefix("/dev/").unwrap_or(d))
            .unwrap_or("");
        let id = aliases
            .get(dev)
            .map(String::as_str)
            .unwrap_or(dev)
            .to_owned();
        let uuid = nodes
            .get(&id)
            .and_then(|n| n.get("uuid"))
            .and_then(Value::as_str);
        let physical = uuid
            .and_then(|u| uuid_devices.get(u))
            .cloned()
            .unwrap_or_else(|| {
                let mut vis = HashSet::new();
                roots(&id, &mut vis, &aliases, &nodes, &parents)
            });
        let mut devices: Vec<String> = physical.into_iter().collect();
        devices.sort();
        let key = if devices.is_empty() {
            id.clone()
        } else {
            devices.join("+")
        };
        if !groups.contains_key(&key) {
            order.push(key.clone());
            groups.insert(
                key.clone(),
                DiskGroup::new(if devices.is_empty() {
                    vec![id.clone()]
                } else {
                    devices
                }),
            );
        }
        let identity = uuid.filter(|u| !u.is_empty()).unwrap_or(&id).to_owned();
        groups
            .get_mut(&key)
            .unwrap()
            .add(fs, identity, None, None, None);
    }

    let grouped_devs: HashSet<String> = groups
        .values()
        .flat_map(|g| g.devices.iter().cloned())
        .collect();
    for (k, node) in &nodes {
        if node.get("type").and_then(Value::as_str) != Some("disk") || grouped_devs.contains(k) {
            continue;
        }
        order.push(k.clone());
        let mut g = DiskGroup::new(vec![k.clone()]);
        g.device_capacity = json_int(node.get("size"));
        groups.insert(k.clone(), g);
    }

    order
        .into_iter()
        .filter_map(|k| groups.remove(&k))
        .map(DiskGroup::build)
        .collect()
}

fn parse_mac_status(session_id: &str, sections: &HashMap<String, Vec<String>>) -> Option<Value> {
    let mut core_ids = HashSet::new();
    if let Some(lines) = sections.get("MAC_CPU_CORES") {
        for line in lines {
            let f: Vec<&str> = line.split_whitespace().collect();
            if f.len() != 3 {
                continue;
            }
            if let Some(id_str) = f[0].strip_prefix("cpu") {
                if let (Ok(id), Ok(t), Ok(idle)) = (
                    id_str.parse::<usize>(),
                    f[1].parse::<i64>(),
                    f[2].parse::<i64>(),
                ) {
                    if t >= 0 && idle >= 0 && idle <= t {
                        core_ids.insert(id);
                    }
                }
            }
        }
    }

    let legacy_cpu = sections
        .get("MAC_CPU")
        .and_then(|lines| lines.iter().rfind(|l| l.starts_with("CPU usage:")));
    let cpu = legacy_cpu.and_then(|line| {
        let idx = line.find("% idle")?;
        let prefix = line[..idx].trim_end();
        let start = prefix
            .rfind(|c: char| !(c.is_ascii_digit() || c == '.'))
            .map_or(0, |p| p + 1);
        let pct = prefix[start..].parse::<f64>().ok()?;
        Some(1.0 - pct / 100.0)
    });

    let mem_lines = sections.get("MAC_MEMORY")?;
    if mem_lines.is_empty() {
        return None;
    }
    let cached_total = sections.get("MAC_MEMORY_TOTAL").and_then(|v| v.first());
    let total: i64 = match cached_total {
        Some(t) => t.parse().ok()?,
        None => mem_lines.first()?.parse().ok()?,
    };
    let vm_start = if cached_total.is_some() { 0 } else { 1 };
    let header_line = mem_lines.get(vm_start)?;
    let page_marker = "page size of ";
    let marker_pos = header_line.find(page_marker)?;
    let after_marker = &header_line[marker_pos + page_marker.len()..];
    let bytes_pos = after_marker.find(" bytes")?;
    let page_size: i64 = after_marker[..bytes_pos].parse().ok()?;

    let mut pages: HashMap<&str, i64> = HashMap::new();
    for line in mem_lines.iter().skip(vm_start + 1) {
        if let Some((k, rest)) = line.split_once(':') {
            if k.starts_with("Pages ") {
                if let Some(num_str) = rest.trim().strip_suffix('.') {
                    if let Ok(v) = num_str.parse::<i64>() {
                        pages.insert(k, v);
                    }
                }
            }
        }
    }
    let available = (pages.get("Pages free")?
        + pages.get("Pages inactive")?
        + pages.get("Pages speculative").copied().unwrap_or(0))
        * page_size;

    let uptime: f64 = sections
        .get("UPTIME")
        .and_then(|v| {
            if v.len() == 1 {
                v[0].split_whitespace().next()
            } else {
                None
            }
        })
        .and_then(|s| s.parse().ok())?;
    if uptime <= 0.0 || total <= 0 || cpu.is_some_and(|c| !(0.0..=1.0).contains(&c)) {
        return None;
    }

    let raw_fs = parse_filesystems(sections.get("FILESYSTEMS"));
    let legacy_root = sections
        .get("MAC_DISK_NAME")
        .and_then(|v| v.first())
        .map(String::as_str);
    let (mounted_fs, storage) = parse_mac_storage(
        sections.get("MAC_STORAGE"),
        sections.get("MAC_APFS"),
        &raw_fs,
        legacy_root,
    );

    let swap = parse_mac_swap(sections.get("MAC_SWAP"));
    let system_label = sections
        .get("MAC_VERSION")
        .and_then(|v| v.first())
        .map(|v| format!("macOS {v}"))
        .unwrap_or_else(|| "macOS".into());
    let arch = sections
        .get("ARCHITECTURE")
        .and_then(|v| v.first())
        .cloned();
    let load = parse_load_average(sections.get("LOAD"));

    Some(format_server_status_json(
        session_id,
        &system_label,
        arch.as_deref(),
        uptime,
        cpu,
        core_ids.len(),
        &load,
        total,
        available.clamp(0, total),
        swap.map(|s| s.0),
        swap.map(|s| s.1),
        &storage,
        &mounted_fs,
    ))
}

fn parse_mac_swap(lines: Option<&Vec<String>>) -> Option<(i64, i64)> {
    let text = lines?.join(" ");
    let extract = |label: &str| -> Option<i64> {
        let needle = format!("{label} = ");
        let pos = text.find(&needle)?;
        let rest = &text[pos + needle.len()..];
        let num_end = rest
            .find(|c: char| !(c.is_ascii_digit() || c == '.'))
            .unwrap_or(rest.len());
        let val = rest[..num_end].parse::<f64>().ok()?;
        if !val.is_finite() || val < 0.0 {
            return None;
        }
        let factor = match rest[num_end..].chars().next() {
            Some('K') => 1024i64,
            Some('M') => 1024 * 1024,
            Some('G') => 1024 * 1024 * 1024,
            Some('T') => 1024 * 1024 * 1024 * 1024,
            _ => 1,
        };
        Some((val * (factor as f64)).round() as i64)
    };
    let total = extract("total")?;
    let used = extract("used")?;
    Some((total, used.clamp(0, total)))
}

fn is_mac_snapshot_dev(s: &str) -> bool {
    let Some(rest) = s.strip_prefix("disk") else {
        return false;
    };
    let parts: Vec<&str> = rest.split('s').collect();
    parts.len() == 3
        && parts
            .iter()
            .all(|p| !p.is_empty() && p.bytes().all(|b| b.is_ascii_digit()))
}

fn strip_mac_slice_suffix(s: &str) -> &str {
    if let Some(pos) = s.rfind('s') {
        if !s[pos + 1..].is_empty() && s[pos + 1..].bytes().all(|b| b.is_ascii_digit()) {
            return &s[..pos];
        }
    }
    s
}

fn mac_whole_device(s: &str) -> String {
    if let Some(rest) = s.strip_prefix("disk") {
        let digits: String = rest.chars().take_while(char::is_ascii_digit).collect();
        if !digits.is_empty() {
            return format!("disk{digits}");
        }
    }
    s.to_owned()
}

fn parse_mac_storage(
    disk_lines: Option<&Vec<String>>,
    apfs_lines: Option<&Vec<String>>,
    filesystems: &[FsUsage],
    legacy_root_name: Option<&str>,
) -> (Vec<FsUsage>, Vec<DiskUsageItem>) {
    let disks = parse_json_section(disk_lines);
    let apfs = parse_json_section(apfs_lines);

    let mut physical: HashMap<String, Value> = HashMap::new();
    let mut owners: HashMap<String, String> = HashMap::new();
    let mut names: HashMap<String, String> = HashMap::new();

    if let Some(items) = disks.get("AllDisksAndPartitions").and_then(Value::as_array) {
        for item in items {
            let id = strip_dev(item.get("DeviceIdentifier"));
            if id.is_empty() {
                continue;
            }
            physical.insert(id.clone(), item.clone());
            owners.insert(id.clone(), id.clone());
            let mut parts = vec![item];
            if let Some(arr) = item.get("Partitions").and_then(Value::as_array) {
                parts.extend(arr.iter());
            }
            for p in parts {
                let dev = strip_dev(p.get("DeviceIdentifier"));
                if !dev.is_empty() {
                    owners.insert(dev.clone(), id.clone());
                    if let Some(vn) = p.get("VolumeName").and_then(Value::as_str) {
                        if !vn.is_empty() {
                            names.insert(dev, vn.to_owned());
                        }
                    }
                }
            }
        }
    }

    let mut containers: HashMap<String, Value> = HashMap::new();
    let mut volume_containers: HashMap<String, String> = HashMap::new();
    let mut hidden_volumes: HashSet<String> = HashSet::new();

    if let Some(c_arr) = apfs.get("Containers").and_then(Value::as_array) {
        for c in c_arr {
            let cid = strip_dev(c.get("ContainerReference"));
            if cid.is_empty() {
                continue;
            }
            containers.insert(cid.clone(), c.clone());
            if let Some(vols) = c.get("Volumes").and_then(Value::as_array) {
                for vol in vols {
                    let dev = strip_dev(vol.get("DeviceIdentifier"));
                    if dev.is_empty() {
                        continue;
                    }
                    volume_containers.insert(dev.clone(), cid.clone());
                    if let Some(vn) = vol.get("Name").and_then(Value::as_str) {
                        if !vn.is_empty() {
                            names.insert(dev.clone(), vn.to_owned());
                        }
                    }
                    if let Some(roles) = vol.get("Roles").and_then(Value::as_array) {
                        if !roles.is_empty()
                            && !roles.iter().any(|r| r == "System")
                            && !roles.iter().any(|r| r == "Data")
                        {
                            hidden_volumes.insert(dev);
                        }
                    }
                }
            }
        }
    }

    let fallback_containers: HashSet<String> = filesystems
        .iter()
        .filter_map(|fs| {
            let d = fs
                .device
                .as_deref()
                .map(|v| v.strip_prefix("/dev/").unwrap_or(v))?;
            is_mac_snapshot_dev(d).then(|| mac_whole_device(d))
        })
        .collect();

    let mut groups: HashMap<String, DiskGroup> = HashMap::new();
    let mut group_order: Vec<String> = Vec::new();
    let mut mounted: Vec<FsUsage> = Vec::new();

    for fs in filesystems {
        let source = fs
            .device
            .as_deref()
            .map(|v| v.strip_prefix("/dev/").unwrap_or(v))
            .unwrap_or("");
        if !source.starts_with("disk") {
            continue;
        }
        let volume = if volume_containers.contains_key(source) {
            source.to_owned()
        } else {
            strip_mac_slice_suffix(source).to_owned()
        };
        if hidden_volumes.contains(&volume)
            || (fs.mount.starts_with("/System/Volumes/") && fs.mount != "/System/Volumes/Data")
        {
            continue;
        }
        let cid = volume_containers.get(&volume);
        let container = cid.and_then(|id| containers.get(id));
        let mut devs_set: BTreeSet<String> = BTreeSet::new();
        if let Some(stores) = container
            .and_then(|c| c.get("PhysicalStores"))
            .and_then(Value::as_array)
        {
            for st in stores {
                let did = strip_dev(st.get("DeviceIdentifier"));
                let mapped = owners
                    .get(&did)
                    .cloned()
                    .unwrap_or_else(|| mac_whole_device(&did));
                if !mapped.is_empty() {
                    devs_set.insert(mapped);
                }
            }
        }
        let mut devices: Vec<String> = devs_set.into_iter().collect();
        if devices.is_empty() {
            devices.push(
                owners
                    .get(source)
                    .cloned()
                    .unwrap_or_else(|| mac_whole_device(source)),
            );
        }
        if !physical.is_empty() && devices.iter().any(|d| !physical.contains_key(d)) {
            continue;
        }
        let name = names
            .get(source)
            .cloned()
            .or_else(|| names.get(&volume).cloned())
            .or_else(|| {
                if fs.mount == "/" {
                    legacy_root_name.map(ToOwned::to_owned)
                } else {
                    None
                }
            });
        let named = FsUsage {
            mount: fs.mount.clone(),
            device: fs.device.clone(),
            total: fs.total,
            used: fs.used,
            available: fs.available,
        };
        mounted.push(named.clone());
        let key = devices.join("+");
        if !groups.contains_key(&key) {
            group_order.push(key.clone());
            groups.insert(key.clone(), DiskGroup::new(devices));
        }
        let g = groups.get_mut(&key).unwrap();
        if let Some(n) = name {
            if g.name.is_none() || fs.mount == "/" {
                g.name = Some(n);
            }
        }
        let cap = json_int(container.and_then(|c| c.get("CapacityCeiling")));
        let free = json_int(container.and_then(|c| c.get("CapacityFree")));
        if let (Some(c_id), Some(capacity), Some(f)) = (cid, cap, free) {
            if capacity > 0 {
                let cl_free = f.clamp(0, capacity);
                g.add(
                    &named,
                    c_id.clone(),
                    Some(capacity),
                    Some(capacity - cl_free),
                    Some(cl_free),
                );
                continue;
            }
        }
        let shared =
            volume_containers.is_empty() && fallback_containers.contains(&mac_whole_device(source));
        let identity = cid.cloned().unwrap_or_else(|| {
            if shared {
                mac_whole_device(source)
            } else {
                source.to_owned()
            }
        });
        g.add(
            &named,
            identity,
            None,
            Some(if shared {
                fs.total - fs.available.clamp(0, fs.total)
            } else {
                fs.used
            }),
            None,
        );
    }

    let grouped_devs: HashSet<String> = groups
        .values()
        .flat_map(|g| g.devices.iter().cloned())
        .collect();
    for (k, val) in &physical {
        if grouped_devs.contains(k) {
            continue;
        }
        group_order.push(k.clone());
        let mut g = DiskGroup::new(vec![k.clone()]);
        g.device_capacity = json_int(val.get("Size"));
        groups.insert(k.clone(), g);
    }

    let storage = group_order
        .into_iter()
        .filter_map(|k| groups.remove(&k))
        .map(DiskGroup::build)
        .collect();
    (mounted, storage)
}

#[allow(clippy::too_many_arguments)]
fn format_server_status_json(
    session_id: &str,
    system_label: &str,
    architecture: Option<&str>,
    uptime_seconds: f64,
    cpu_fraction: Option<f64>,
    cpu_cores_len: usize,
    load_average: &[f64],
    memory_total: i64,
    memory_available: i64,
    swap_total: Option<i64>,
    swap_used: Option<i64>,
    storage: &[DiskUsageItem],
    filesystems: &[FsUsage],
) -> Value {
    json!({
        "session_id": session_id,
        "system": system_label,
        "architecture": architecture,
        "uptimeSeconds": uptime_seconds,
        "cpuFraction": cpu_fraction,
        "cpuCores": if cpu_cores_len == 0 { Value::Null } else { Value::from(cpu_cores_len) },
        "cpuNote": "null means unavailable from a single sample; do not interpret as zero.",
        "loadAverage": load_average,
        "memoryTotalBytes": memory_total,
        "memoryAvailableBytes": memory_available,
        "swapTotalBytes": swap_total,
        "swapUsedBytes": swap_used,
        "storage": storage.iter().take(24).map(|d| {
            json!({
                "name": d.name,
                "devices": d.devices.iter().take(12).collect::<Vec<_>>(),
                "totalBytes": d.total,
                "usedBytes": d.used,
                "availableBytes": d.available,
            })
        }).collect::<Vec<_>>(),
        "filesystems": filesystems.iter().take(24).map(|fs| {
            json!({
                "mount": fs.mount,
                "totalBytes": fs.total,
                "availableBytes": fs.available,
                "usedFraction": fs.fraction(),
            })
        }).collect::<Vec<_>>(),
    })
}

// =============================================================================
// Process Parser (`lib/infrastructure/ssh/process_parser.dart`)
// =============================================================================

struct ParsedProcess {
    pid: i64,
    user: String,
    name: String,
    cpu_percent: f64,
    memory_bytes: i64,
}

fn parse_cpu_seconds(value: &str) -> Option<f64> {
    let mut parts_day = value.split('-');
    let first = parts_day.next()?;
    let second = parts_day.next();
    if parts_day.next().is_some() {
        return None;
    }
    let (day, time_str) = match second {
        Some(t) => (first.parse::<i64>().ok()?, t),
        None => (0, first),
    };
    if day < 0 {
        return None;
    }
    let parts: Vec<&str> = time_str.split(':').collect();
    if !(2..=3).contains(&parts.len()) {
        return None;
    }
    let mut seconds = (day as f64) * 86400.0;
    for (idx, part) in parts.iter().enumerate() {
        let num: f64 = part.parse().ok()?;
        if !num.is_finite() || num < 0.0 {
            return None;
        }
        let weight = parts.len() - idx - 1;
        let mul = match weight {
            2 => 3600.0,
            1 => 60.0,
            _ => 1.0,
        };
        seconds += num * mul;
    }
    Some(seconds)
}

fn is_valid_lstart(tokens: &[&str]) -> bool {
    if tokens.len() != 5 {
        return false;
    }
    let wday_ok = tokens[0].len() == 3 && tokens[0].bytes().all(|b| b.is_ascii_alphanumeric());
    let mon_ok = tokens[1].len() == 3 && tokens[1].bytes().all(|b| b.is_ascii_alphanumeric());
    let day_ok =
        (1..=2).contains(&tokens[2].len()) && tokens[2].bytes().all(|b| b.is_ascii_digit());
    let t = tokens[3].as_bytes();
    let time_ok = t.len() == 8
        && t[2] == b':'
        && t[5] == b':'
        && t[0].is_ascii_digit()
        && t[1].is_ascii_digit()
        && t[3].is_ascii_digit()
        && t[4].is_ascii_digit()
        && t[6].is_ascii_digit()
        && t[7].is_ascii_digit();
    let year_ok = tokens[4].len() == 4 && tokens[4].bytes().all(|b| b.is_ascii_digit());
    wday_ok && mon_ok && day_ok && time_ok && year_ok
}

fn parse_process_row(line: &str) -> Option<ParsedProcess> {
    let trimmed = line.trim_start();
    // Tokens 0..=4 are pid, user, %cpu, rss, cputime
    let mut rest = trimmed;
    let mut head_toks = Vec::with_capacity(5);
    for _ in 0..5 {
        let mut iter = rest.splitn(2, char::is_whitespace);
        let tok = iter.next()?;
        if tok.is_empty() {
            return None;
        }
        head_toks.push(tok);
        rest = iter.next()?.trim_start();
    }
    // Next 5 tokens are lstart (Www Mmm DD HH:MM:SS YYYY)
    let mut lstart_toks = Vec::with_capacity(5);
    for _ in 0..5 {
        let mut iter = rest.splitn(2, char::is_whitespace);
        let tok = iter.next()?;
        if tok.is_empty() {
            return None;
        }
        lstart_toks.push(tok);
        rest = iter.next()?.trim_start();
    }
    if !is_valid_lstart(&lstart_toks) {
        return None;
    }
    let name_raw = rest.trim_end();
    if name_raw.is_empty() {
        return None;
    }
    let pid = head_toks[0].parse::<i64>().ok()?;
    let cpu = head_toks[2].parse::<f64>().ok()?;
    let mem_kb = head_toks[3].parse::<i64>().ok()?;
    let _secs = parse_cpu_seconds(head_toks[4])?;
    if pid < 1 || !cpu.is_finite() || cpu < 0.0 {
        return None;
    }
    let name: String = name_raw
        .chars()
        .map(|c| {
            if matches!(c as u32, 0x00..=0x1f | 0x7f) {
                '\u{fffd}'
            } else {
                c
            }
        })
        .collect();
    Some(ParsedProcess {
        pid,
        user: head_toks[1].to_owned(),
        name,
        cpu_percent: cpu,
        memory_bytes: mem_kb * 1024,
    })
}

pub(crate) fn parse_processes(
    output: &str,
    sort_by_memory: bool,
    limit: usize,
) -> Result<Value, String> {
    let lines: Vec<&str> = output.split('\n').collect();
    let begin = lines
        .iter()
        .position(|&l| l == "PAGA_PROCESSES_V1")
        .ok_or_else(|| "进程数据格式无效".to_owned())?;
    let end = lines[begin + 1..]
        .iter()
        .position(|&l| l == "PAGA_PROCESSES_END")
        .map(|i| begin + 1 + i)
        .ok_or_else(|| "进程数据格式无效".to_owned())?;

    let mut sampled_at: Option<f64> = None;
    let mut memory_total: Option<i64> = None;
    let mut in_table = false;
    let mut saw_row = false;
    let mut processes = Vec::new();
    let mut seen = HashSet::new();

    for &line in &lines[begin + 1..end] {
        if line == "PROCESSES" {
            in_table = true;
            continue;
        }
        if !in_table {
            if let Some(rest) = line.strip_prefix("TIME ") {
                sampled_at = rest.parse::<f64>().ok();
            } else if let Some(rest) = line.strip_prefix("MEMORY ") {
                memory_total = rest.parse::<i64>().ok();
            } else if line == "UNSUPPORTED" {
                return Err("进程管理仅支持 Linux 和 macOS".into());
            }
            continue;
        }
        if line.trim().is_empty() {
            continue;
        }
        saw_row = true;
        if let Some(p) = parse_process_row(line) {
            if seen.insert(p.pid) {
                processes.push(p);
            }
        }
    }

    let Some(sampled) = sampled_at.filter(|v| v.is_finite() && *v > 0.0) else {
        return Err("进程数据格式无效".into());
    };
    let Some(_mem_total) = memory_total.filter(|&m| m > 0) else {
        return Err("进程数据格式无效".into());
    };
    if !in_table || (saw_row && processes.is_empty()) {
        return Err("进程数据格式无效".into());
    }

    if sort_by_memory {
        processes.sort_by_key(|p| std::cmp::Reverse(p.memory_bytes));
    } else {
        processes.sort_by(|a, b| b.cpu_percent.total_cmp(&a.cpu_percent));
    }

    let total = processes.len();
    let rows: Vec<Value> = processes
        .into_iter()
        .take(limit)
        .map(|p| {
            json!({
                "pid": p.pid,
                "user": p.user,
                "name": p.name,
                "cpuPercent": p.cpu_percent,
                "memoryBytes": p.memory_bytes,
            })
        })
        .collect();

    Ok(json!({
        "total": total,
        "sort": if sort_by_memory { "memory" } else { "cpu" },
        "sampledAtSeconds": sampled,
        "processes": rows,
    }))
}

// =============================================================================
// Network Ports Parser (`lib/infrastructure/ssh/network_ports_parser.dart`)
// =============================================================================

#[derive(Clone)]
struct PortProcess {
    pid: i64,
    name: String,
}

#[derive(Clone)]
struct PortAddress {
    address: String,
    ipv6: bool,
}

struct PortBinding {
    protocol: &'static str,
    port: u16,
    address: PortAddress,
    processes: Vec<PortProcess>,
}

fn clean_port_text(value: &str) -> String {
    value
        .chars()
        .filter(|&c| {
            !matches!(
                c as u32,
                0x00..=0x1f | 0x7f..=0x9f | 0x202a..=0x202e | 0x2066..=0x2069
            )
        })
        .collect::<String>()
        .trim()
        .to_owned()
}

fn is_valid_ipv4(host: &str) -> bool {
    let parts: Vec<&str> = host.split('.').collect();
    parts.len() == 4
        && parts
            .iter()
            .all(|p| !p.is_empty() && p.len() <= 3 && p.parse::<u8>().is_ok())
}

fn parse_port_binding(
    protocol: &'static str,
    endpoint: &str,
    mut ipv6: bool,
    processes: Vec<PortProcess>,
) -> Result<PortBinding, ()> {
    let (raw_host, port_str) = endpoint.rsplit_once(':').ok_or(())?;
    if raw_host.is_empty() {
        return Err(());
    }
    let port: u16 = port_str.parse().map_err(|_| ())?;
    if port == 0 {
        return Err(());
    }
    let mut host = raw_host.to_owned();
    if let Some(after_open) = host.strip_prefix('[') {
        let (inside, suffix) = after_open.split_once(']').ok_or(())?;
        if !suffix.is_empty() && !suffix.starts_with('%') {
            return Err(());
        }
        host = format!("{inside}{suffix}");
    }
    let (bare_host, scope) = match host.find('%') {
        Some(idx) => {
            let sc = &host[idx..];
            let iface = &sc[1..];
            if iface.is_empty()
                || iface.chars().any(|c| {
                    c.is_whitespace()
                        || matches!(c, '/' | '%' | '[' | ']')
                        || matches!(c as u32, 0x00..=0x1f | 0x7f..=0x9f | 0x202a..=0x202e | 0x2066..=0x2069)
                })
            {
                return Err(());
            }
            (&host[..idx], sc)
        }
        None => (host.as_str(), ""),
    };
    let normalized_host = if bare_host == "*" {
        if ipv6 {
            "::"
        } else {
            "0.0.0.0"
        }
    } else {
        bare_host
    };
    if ipv6 && is_valid_ipv4(normalized_host) {
        ipv6 = false;
    }
    if ipv6 {
        if !normalized_host.contains(':')
            || !normalized_host
                .bytes()
                .all(|b| b.is_ascii_hexdigit() || matches!(b, b':' | b'.'))
        {
            return Err(());
        }
    } else if !is_valid_ipv4(normalized_host) {
        return Err(());
    }
    Ok(PortBinding {
        protocol,
        port,
        address: PortAddress {
            address: format!("{normalized_host}{scope}"),
            ipv6,
        },
        processes,
    })
}

fn parse_ss_processes(tail: &str) -> Result<Vec<PortProcess>, ()> {
    let mut map: BTreeMap<i64, String> = BTreeMap::new();
    let mut rest = tail;
    while let Some(pos) = rest.find("(\"") {
        let mut cursor = &rest[pos + 2..];
        let mut escaped = false;
        let mut name_raw = String::new();
        let mut found_end = false;
        let mut consumed = 0;
        for (idx, ch) in cursor.char_indices() {
            if escaped {
                name_raw.push(ch);
                escaped = false;
            } else if ch == '\\' {
                name_raw.push(ch);
                escaped = true;
            } else if ch == '"' {
                consumed = idx + 1;
                found_end = true;
                break;
            } else {
                name_raw.push(ch);
            }
        }
        if !found_end {
            break;
        }
        cursor = &cursor[consumed..];
        if let Some(after_pid) = cursor.strip_prefix(",pid=") {
            let digits: String = after_pid.chars().take_while(char::is_ascii_digit).collect();
            if !digits.is_empty() && after_pid[digits.len()..].starts_with(',') {
                let pid = digits.parse::<i64>().map_err(|_| ())?;
                if pid <= 0 {
                    return Err(());
                }
                let decoded = serde_json::from_str::<String>(&format!("\"{name_raw}\""))
                    .unwrap_or_else(|_| name_raw.replace('\\', ""));
                map.insert(pid, clean_port_text(&decoded));
                rest = &after_pid[digits.len()..];
                continue;
            }
        }
        rest = cursor;
    }
    Ok(map
        .into_iter()
        .map(|(pid, name)| PortProcess { pid, name })
        .collect())
}

fn parse_lsof_bindings(lines: &[&str]) -> Result<Vec<PortBinding>, ()> {
    let mut result = Vec::new();
    let mut pid: Option<i64> = None;
    let mut name = String::new();
    let mut file: HashMap<char, String> = HashMap::new();

    let flush = |file: &mut HashMap<char, String>,
                 pid: Option<i64>,
                 name: &str,
                 out: &mut Vec<PortBinding>|
     -> Result<(), ()> {
        if file.is_empty() {
            return Ok(());
        }
        let proto = file.get(&'P').map(String::as_str);
        let endpoint = file.get(&'n').map(String::as_str).ok_or(())?;
        let family = file.get(&'t').map(String::as_str).ok_or(())?;
        if (family != "IPv4" && family != "IPv6") || pid.is_none() {
            return Err(());
        }
        let is_tcp_listen =
            proto == Some("TCP") && file.get(&'T').map(String::as_str) == Some("ST=LISTEN");
        let is_udp = proto == Some("UDP") && !endpoint.contains("->");
        if (is_tcp_listen || is_udp) && !endpoint.ends_with(":*") && !endpoint.ends_with(":0") {
            out.push(parse_port_binding(
                if proto == Some("TCP") { "tcp" } else { "udp" },
                endpoint,
                family == "IPv6",
                vec![PortProcess {
                    pid: pid.unwrap(),
                    name: name.to_owned(),
                }],
            )?);
        }
        file.clear();
        Ok(())
    };

    for &line in lines {
        if line.is_empty() {
            continue;
        }
        let mut chars = line.chars();
        let field = chars.next().unwrap();
        let val = chars.as_str();
        match field {
            'p' => {
                flush(&mut file, pid, &name, &mut result)?;
                let parsed = val.parse::<i64>().map_err(|_| ())?;
                if parsed <= 0 {
                    return Err(());
                }
                pid = Some(parsed);
                name.clear();
            }
            'c' => name = clean_port_text(val),
            'f' => {
                flush(&mut file, pid, &name, &mut result)?;
                file.insert('f', val.to_owned());
            }
            't' | 'P' | 'n' | 'T' => {
                if field != 'T' || val.starts_with("ST=") {
                    file.insert(field, val.to_owned());
                }
            }
            _ => return Err(()),
        }
    }
    flush(&mut file, pid, &name, &mut result)?;
    Ok(result)
}

pub(crate) fn parse_network_ports(raw: &str) -> Result<Value, String> {
    let err = || "网络端口数据格式无效，请重试".to_owned();
    let normalized = raw.replace("\r\n", "\n");
    let lines: Vec<&str> = normalized.split('\n').collect();
    // Match Dart LineSplitter behavior (ignore trailing empty line after final \n)
    let lines = match lines.last() {
        Some(&"") => &lines[..lines.len() - 1],
        _ => &lines[..],
    };
    if lines.len() < 3
        || lines.first() != Some(&"PAGA_NETWORK_PORTS_V1")
        || lines.last() != Some(&"END_PORTS")
    {
        return Err(err());
    }
    let limited = match lines[1] {
        "ACCESS FULL" => false,
        "ACCESS LIMITED" => true,
        _ => return Err(err()),
    };

    let mut bindings = Vec::new();
    let mut format = "";
    let mut lsof_lines = Vec::new();
    for &line in &lines[2..lines.len() - 1] {
        if matches!(line, "SS4" | "SS6" | "LSOF") {
            format = line;
        } else if format == "LSOF" {
            lsof_lines.push(line);
        } else if !line.trim().is_empty() {
            if format != "SS4" && format != "SS6" {
                return Err(err());
            }
            let trimmed = line.trim();
            let mut toks = trimmed.split_whitespace();
            let proto = match toks.next() {
                Some("tcp") => "tcp",
                Some("udp") => "udp",
                _ => return Err(err()),
            };
            let state = toks.next().ok_or_else(err)?;
            let _recv = toks
                .next()
                .and_then(|s| s.parse::<u64>().ok())
                .ok_or_else(err)?;
            let _send = toks
                .next()
                .and_then(|s| s.parse::<u64>().ok())
                .ok_or_else(err)?;
            let local_ep = toks.next().ok_or_else(err)?;
            let _peer_ep = toks.next().ok_or_else(err)?;
            let rest = toks.collect::<Vec<_>>().join(" ");
            let expected_state = if proto == "tcp" { "LISTEN" } else { "UNCONN" };
            if state != expected_state {
                continue;
            }
            if local_ep.ends_with(":*") || local_ep.ends_with(":0") {
                continue;
            }
            let procs = parse_ss_processes(&rest).map_err(|_| err())?;
            bindings.push(
                parse_port_binding(proto, local_ep, format == "SS6", procs).map_err(|_| err())?,
            );
        }
    }
    if format.is_empty() {
        return Err(err());
    }
    if !lsof_lines.is_empty() {
        bindings.extend(parse_lsof_bindings(&lsof_lines).map_err(|_| err())?);
    }

    struct Group {
        protocol: &'static str,
        port: u16,
        identity: String,
        processes: Vec<PortProcess>,
        addresses: BTreeMap<(bool, String), PortAddress>,
    }

    let mut groups: HashMap<String, Group> = HashMap::new();
    for mut b in bindings {
        b.processes.sort_by_key(|p| p.pid);
        let proc_sig: String = b
            .processes
            .iter()
            .map(|p| format!("{}:{}", p.pid, p.name))
            .collect::<Vec<_>>()
            .join(",");
        let key = format!("{}:{}:{}", b.protocol, b.port, proc_sig);
        let g = groups.entry(key.clone()).or_insert_with(|| Group {
            protocol: b.protocol,
            port: b.port,
            identity: key,
            processes: b.processes.clone(),
            addresses: BTreeMap::new(),
        });
        g.addresses
            .insert((b.address.ipv6, b.address.address.clone()), b.address);
    }

    let mut sorted_groups: Vec<Group> = groups.into_values().collect();
    sorted_groups.sort_by(|a, b| {
        a.port
            .cmp(&b.port)
            .then_with(|| a.identity.cmp(&b.identity))
    });

    let total = sorted_groups.len();
    let ports: Vec<Value> = sorted_groups
        .into_iter()
        .take(100)
        .map(|g| {
            json!({
                "protocol": g.protocol,
                "port": g.port,
                "addresses": g.addresses.into_values().take(12).map(|a| a.address).collect::<Vec<_>>(),
                "processes": g.processes.into_iter().take(8).map(|p| json!({
                    "pid": p.pid,
                    "name": p.name,
                })).collect::<Vec<_>>(),
            })
        })
        .collect();

    Ok(json!({
        "limited": limited,
        "total": total,
        "ports": ports,
    }))
}

// =============================================================================
// Docker Parser (`lib/infrastructure/ssh/docker_parser.dart`)
// =============================================================================

#[derive(Clone, Debug)]
pub(crate) struct DockerParsedResource {
    pub kind_name: &'static str,
    pub id: String,
    pub name: String,
    pub fields: BTreeMap<String, String>,
}

fn kind_name(kind: DockerResourceKind) -> &'static str {
    match kind {
        DockerResourceKind::Container => "container",
        DockerResourceKind::Image => "image",
        DockerResourceKind::Network => "network",
        DockerResourceKind::Volume => "volume",
        DockerResourceKind::Compose => "compose",
    }
}

fn docker_text(val: Option<&Value>) -> Result<String, ()> {
    match val {
        None | Some(Value::Null) => Ok(String::new()),
        Some(Value::String(s)) => Ok(clean_port_text(s)),
        _ => Err(()),
    }
}

fn docker_req_text(val: Option<&Value>) -> Result<String, ()> {
    let t = docker_text(val)?;
    if t.is_empty() {
        Err(())
    } else {
        Ok(t)
    }
}

fn docker_id(val: Option<&Value>, kind: DockerResourceKind) -> Result<String, ()> {
    let s = val.and_then(Value::as_str).ok_or(())?;
    match kind {
        DockerResourceKind::Compose => {
            let bytes = s.as_bytes();
            let ok = (1..=255).contains(&bytes.len())
                && (bytes[0].is_ascii_lowercase() || bytes[0].is_ascii_digit())
                && bytes[1..].iter().all(|b| {
                    b.is_ascii_lowercase() || b.is_ascii_digit() || matches!(b, b'_' | b'-')
                });
            if ok {
                Ok(s.to_owned())
            } else {
                Err(())
            }
        }
        DockerResourceKind::Volume => {
            let bytes = s.as_bytes();
            let ok = (1..=255).contains(&bytes.len())
                && bytes[0].is_ascii_alphanumeric()
                && bytes[1..]
                    .iter()
                    .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'.' | b'-'));
            if ok {
                Ok(s.to_owned())
            } else {
                Err(())
            }
        }
        DockerResourceKind::Image => {
            let hex = s.strip_prefix("sha256:").unwrap_or(s);
            if (12..=64).contains(&hex.len()) && hex.bytes().all(|b| b.is_ascii_hexdigit()) {
                Ok(format!("sha256:{}", hex.to_ascii_lowercase()))
            } else {
                Err(())
            }
        }
        DockerResourceKind::Container | DockerResourceKind::Network => {
            if (12..=64).contains(&s.len()) && s.bytes().all(|b| b.is_ascii_hexdigit()) {
                Ok(s.to_ascii_lowercase())
            } else {
                Err(())
            }
        }
    }
}

fn docker_num(val: &Value) -> Result<i64, ()> {
    val.as_i64().filter(|&n| n >= 0).ok_or(())
}

fn copy_docker_strings(
    obj: &Map<String, Value>,
    fields: &mut BTreeMap<String, String>,
    pairs: &[(&str, &str)],
) -> Result<(), ()> {
    for &(field_key, json_key) in pairs {
        let v = docker_text(obj.get(json_key))?;
        if !v.is_empty() {
            fields.insert(field_key.to_owned(), v);
        }
    }
    Ok(())
}

pub(crate) fn parse_docker_resources(
    raw: &str,
    kind: DockerResourceKind,
) -> Result<Vec<DockerParsedResource>, String> {
    parse_docker_resources_inner(raw, kind).map_err(|_| "Docker 数据格式无效".to_owned())
}

fn parse_docker_resources_inner(
    raw: &str,
    kind: DockerResourceKind,
) -> Result<Vec<DockerParsedResource>, ()> {
    if matches!(kind, DockerResourceKind::Compose) {
        return parse_compose_resources(raw);
    }
    let mut resources: HashMap<String, DockerParsedResource> = HashMap::new();
    let mut order: Vec<String> = Vec::new();
    let mut used_images = HashSet::new();
    let mut image_usage_complete = false;

    for line in raw.lines() {
        if line.trim().is_empty() {
            continue;
        }
        let val: Value = serde_json::from_str(line).map_err(|_| ())?;
        let obj = val.as_object().ok_or(())?;
        if matches!(kind, DockerResourceKind::Image) && !obj.contains_key("id") {
            if let Some(u) = obj.get("usedImageId") {
                used_images.insert(docker_id(Some(u), DockerResourceKind::Image)?);
            } else if obj.get("imageUsageComplete") == Some(&Value::Bool(true)) {
                image_usage_complete = true;
            } else {
                return Err(());
            }
            continue;
        }
        let id = docker_id(obj.get("id"), kind)?;
        let mut fields = BTreeMap::new();
        let name: String;
        match kind {
            DockerResourceKind::Container => {
                name = docker_req_text(obj.get("name"))?;
                copy_docker_strings(
                    obj,
                    &mut fields,
                    &[
                        ("image", "image"),
                        ("state", "state"),
                        ("status", "status"),
                        ("ports", "ports"),
                        ("networks", "networks"),
                        ("createdAt", "createdAt"),
                    ],
                )?;
            }
            DockerResourceKind::Image => {
                let repo = docker_text(obj.get("repository"))?;
                let tag = docker_text(obj.get("tag"))?;
                let reference =
                    if repo.is_empty() || repo == "<none>" || tag.is_empty() || tag == "<none>" {
                        String::new()
                    } else {
                        format!("{repo}:{tag}")
                    };
                let mut tags: Vec<String> = resources
                    .get(&id)
                    .and_then(|old| old.fields.get("tags"))
                    .map(|s| s.split('\n').map(ToOwned::to_owned).collect())
                    .unwrap_or_default();
                if !reference.is_empty() && !tags.contains(&reference) {
                    tags.push(reference);
                }
                let digest = docker_text(obj.get("digest"))?;
                let mut digests: Vec<String> = resources
                    .get(&id)
                    .and_then(|old| old.fields.get("digests"))
                    .map(|s| s.split('\n').map(ToOwned::to_owned).collect())
                    .unwrap_or_default();
                if !digest.is_empty() && digest != "<none>" && !digests.contains(&digest) {
                    digests.push(digest);
                }
                name = if tags.is_empty() {
                    id.strip_prefix("sha256:")
                        .unwrap_or(&id)
                        .chars()
                        .take(12)
                        .collect()
                } else {
                    tags[0].clone()
                };
                fields.insert("tags".into(), tags.join("\n"));
                fields.insert("digests".into(), digests.join("\n"));
                copy_docker_strings(
                    obj,
                    &mut fields,
                    &[("createdAt", "createdAt"), ("size", "size")],
                )?;
            }
            DockerResourceKind::Network | DockerResourceKind::Volume => {
                name = docker_req_text(obj.get("name"))?;
                if matches!(kind, DockerResourceKind::Volume) && name != id {
                    return Err(());
                }
                copy_docker_strings(
                    obj,
                    &mut fields,
                    &[("driver", "driver"), ("scope", "scope")],
                )?;
            }
            DockerResourceKind::Compose => unreachable!(),
        }
        if !resources.contains_key(&id) {
            order.push(id.clone());
        }
        resources.insert(
            id.clone(),
            DockerParsedResource {
                kind_name: kind_name(kind),
                id,
                name,
                fields,
            },
        );
    }

    Ok(order
        .into_iter()
        .filter_map(|id| resources.remove(&id))
        .map(|mut r| {
            if matches!(kind, DockerResourceKind::Image) && image_usage_complete {
                r.fields.insert(
                    "usage".into(),
                    if used_images.contains(&r.id) {
                        "used".into()
                    } else {
                        "unused".into()
                    },
                );
            }
            r
        })
        .collect())
}

fn parse_compose_resources(raw: &str) -> Result<Vec<DockerParsedResource>, ()> {
    let mut groups: BTreeMap<String, HashMap<String, Map<String, Value>>> = BTreeMap::new();
    for line in raw.lines() {
        if line.trim().is_empty() {
            continue;
        }
        let val: Value = serde_json::from_str(line).map_err(|_| ())?;
        let obj = val.as_object().ok_or(())?;
        let project = docker_id(obj.get("id"), DockerResourceKind::Compose)?;
        if docker_text(obj.get("oneoff"))?.eq_ignore_ascii_case("true") {
            continue;
        }
        let container = docker_id(obj.get("containerId"), DockerResourceKind::Container)?;
        docker_req_text(obj.get("name"))?;
        docker_req_text(obj.get("service"))?;
        groups
            .entry(project)
            .or_default()
            .insert(container, obj.clone());
    }
    let mut out = Vec::with_capacity(groups.len());
    for (name, map) in groups {
        let mut rows: Vec<Map<String, Value>> = map.into_values().collect();
        rows.sort_by(|a, b| {
            docker_text(a.get("name"))
                .unwrap_or_default()
                .cmp(&docker_text(b.get("name")).unwrap_or_default())
        });
        let mut services = BTreeSet::new();
        let mut configs: Vec<String> = Vec::new();
        let mut dirs: Vec<String> = Vec::new();
        let mut versions: Vec<String> = Vec::new();
        let mut counts: BTreeMap<String, usize> = BTreeMap::new();
        for row in &rows {
            services.insert(docker_req_text(row.get("service"))?);
            for part in docker_text(row.get("configFiles"))?.split(',') {
                let t = part.trim().to_owned();
                if !t.is_empty() && !configs.contains(&t) {
                    configs.push(t);
                }
            }
            let dir = docker_text(row.get("workingDirectory"))?;
            if !dir.is_empty() && !dirs.contains(&dir) {
                dirs.push(dir);
            }
            let ver = docker_text(row.get("composeVersion"))?;
            if !ver.is_empty() && !versions.contains(&ver) {
                versions.push(ver);
            }
            let state = docker_req_text(row.get("state"))?;
            *counts.entry(state).or_insert(0) += 1;
        }
        let active = counts
            .keys()
            .any(|k| matches!(k.as_str(), "running" | "restarting" | "paused"));
        let mut fields = BTreeMap::new();
        fields.insert(
            "state".into(),
            if active {
                "running".into()
            } else {
                "exited".into()
            },
        );
        fields.insert(
            "status".into(),
            counts
                .iter()
                .map(|(k, v)| format!("{k} ({v})"))
                .collect::<Vec<_>>()
                .join(" · "),
        );
        fields.insert("serviceCount".into(), services.len().to_string());
        fields.insert("containerCount".into(), rows.len().to_string());
        fields.insert(
            "services".into(),
            services.into_iter().collect::<Vec<_>>().join("\n"),
        );
        fields.insert(
            "containers".into(),
            rows.iter()
                .map(|r| {
                    format!(
                        "{} · {}",
                        docker_text(r.get("name")).unwrap_or_default(),
                        docker_text(r.get("state")).unwrap_or_default()
                    )
                })
                .collect::<Vec<_>>()
                .join("\n"),
        );
        if !dirs.is_empty() {
            fields.insert("workingDirectory".into(), dirs.join("\n"));
        }
        if !configs.is_empty() {
            fields.insert("configFiles".into(), configs.join("\n"));
        }
        if !versions.is_empty() {
            fields.insert("composeVersion".into(), versions.join(" · "));
        }
        out.push(DockerParsedResource {
            kind_name: "compose",
            id: name.clone(),
            name,
            fields,
        });
    }
    Ok(out)
}

pub(crate) fn parse_docker_details(
    raw: &str,
    requested: &DockerParsedResource,
    kind: DockerResourceKind,
) -> Result<DockerParsedResource, String> {
    if matches!(kind, DockerResourceKind::Compose) {
        let projects = parse_docker_resources(raw, kind)?;
        if projects.is_empty() {
            return Err("Docker 资源可能已移除，请刷新后重试".into());
        }
        if projects.len() != 1 || projects[0].id != requested.id {
            return Err("Docker 详情格式无效，请刷新后重试".into());
        }
        return Ok(projects.into_iter().next().unwrap());
    }
    parse_docker_details_inner(raw, requested, kind)
        .map_err(|_| "Docker 详情格式无效，请刷新后重试".to_owned())
}

fn format_docker_bytes(value: i64) -> String {
    const UNITS: &[&str] = &["B", "KiB", "MiB", "GiB", "TiB"];
    let mut amount = value as f64;
    let mut idx = 0;
    while amount >= 1024.0 && idx < UNITS.len() - 1 {
        amount /= 1024.0;
        idx += 1;
    }
    if idx == 0 {
        format!("{:.0} {}", amount, UNITS[idx])
    } else {
        format!("{:.1} {}", amount, UNITS[idx])
    }
}

fn parse_docker_details_inner(
    raw: &str,
    requested: &DockerParsedResource,
    kind: DockerResourceKind,
) -> Result<DockerParsedResource, ()> {
    let val: Value = serde_json::from_str(raw).map_err(|_| ())?;
    let obj = val.as_object().ok_or(())?;
    let id = docker_id(obj.get("id"), kind)?;
    if id != docker_id(Some(&Value::String(requested.id.clone())), kind)? {
        return Err(());
    }
    let mut fields = BTreeMap::new();
    copy_docker_strings(obj, &mut fields, &[("createdAt", "createdAt")])?;
    let mut name = docker_text(obj.get("name"))?;
    match kind {
        DockerResourceKind::Container => {
            name = name.strip_prefix('/').unwrap_or(&name).to_owned();
            copy_docker_strings(
                obj,
                &mut fields,
                &[
                    ("image", "image"),
                    ("state", "state"),
                    ("health", "health"),
                    ("startedAt", "startedAt"),
                    ("finishedAt", "finishedAt"),
                ],
            )?;
            for (fk, jk) in [("exitCode", "exitCode"), ("restartCount", "restartCount")] {
                if let Some(v) = obj.get(jk) {
                    if !v.is_null() {
                        fields.insert(fk.into(), docker_num(v)?.to_string());
                    }
                }
            }
            if let Some(ports_val) = obj.get("ports").filter(|v| !v.is_null()) {
                let pmap = ports_val.as_object().ok_or(())?;
                let mut lines = Vec::new();
                for (k, v) in pmap {
                    let bindings = match v {
                        Value::Null => Vec::new(),
                        Value::Array(arr) => arr
                            .iter()
                            .map(|b| {
                                let bo = b.as_object().ok_or(())?;
                                let host = docker_text(bo.get("HostIp"))?;
                                let hp = docker_text(bo.get("HostPort"))?;
                                Ok(if host.contains(':') {
                                    format!("[{host}]:{hp}")
                                } else {
                                    format!("{host}:{hp}")
                                })
                            })
                            .collect::<Result<Vec<String>, ()>>()?,
                        _ => return Err(()),
                    };
                    let key_t = clean_port_text(k);
                    if bindings.is_empty() {
                        lines.push(key_t);
                    } else {
                        lines.push(format!("{key_t} ← {}", bindings.join(", ")));
                    }
                }
                fields.insert("ports".into(), lines.join("\n"));
            } else {
                fields.insert("ports".into(), String::new());
            }
            if let Some(nets_val) = obj.get("networks").filter(|v| !v.is_null()) {
                let nmap = nets_val.as_object().ok_or(())?;
                let mut lines = Vec::new();
                for (k, v) in nmap {
                    let no = v.as_object().ok_or(())?;
                    let addrs: Vec<String> = [
                        docker_text(no.get("IPAddress"))?,
                        docker_text(no.get("GlobalIPv6Address"))?,
                    ]
                    .into_iter()
                    .filter(|s| !s.is_empty())
                    .collect();
                    let kt = clean_port_text(k);
                    if addrs.is_empty() {
                        lines.push(kt);
                    } else {
                        lines.push(format!("{kt} · {}", addrs.join(" · ")));
                    }
                }
                fields.insert("networks".into(), lines.join("\n"));
            } else {
                fields.insert("networks".into(), String::new());
            }
        }
        DockerResourceKind::Image => {
            let tags: Vec<String> = match obj.get("tags") {
                None | Some(Value::Null) => Vec::new(),
                Some(Value::Array(arr)) => arr
                    .iter()
                    .map(|x| docker_req_text(Some(x)))
                    .collect::<Result<Vec<_>, ()>>()?,
                _ => return Err(()),
            };
            fields.insert("tags".into(), tags.join("\n"));
            if let Some(size_v) = obj.get("size").filter(|v| !v.is_null()) {
                fields.insert("size".into(), format_docker_bytes(docker_num(size_v)?));
            }
            copy_docker_strings(
                obj,
                &mut fields,
                &[("platform", "platform"), ("architecture", "architecture")],
            )?;
            if !tags.is_empty() {
                name = tags[0].clone();
            }
        }
        DockerResourceKind::Network => {
            copy_docker_strings(
                obj,
                &mut fields,
                &[("driver", "driver"), ("scope", "scope")],
            )?;
        }
        DockerResourceKind::Volume => {
            if !name.is_empty() && name != id {
                return Err(());
            }
            copy_docker_strings(
                obj,
                &mut fields,
                &[("driver", "driver"), ("scope", "scope")],
            )?;
        }
        DockerResourceKind::Compose => return Err(()),
    }

    Ok(DockerParsedResource {
        kind_name: kind_name(kind),
        id,
        name: if name.is_empty() {
            requested.name.clone()
        } else {
            name
        },
        fields,
    })
}

pub(crate) fn docker_resource_summary(resource: &DockerParsedResource) -> Value {
    const ALLOWED_FIELDS: &[&str] = &[
        "image",
        "state",
        "status",
        "ports",
        "networks",
        "size",
        "tags",
        "driver",
        "health",
        "exitCode",
        "restartCount",
        "platform",
        "services",
        "serviceCount",
        "containerCount",
    ];
    let mut fields_map = Map::new();
    for (k, v) in &resource.fields {
        if ALLOWED_FIELDS.contains(&k.as_str()) {
            fields_map.insert(
                k.clone(),
                Value::String(truncate_tool_output(&scrub_agent_output(v), 1200)),
            );
        }
    }
    json!({
        "kind": resource.kind_name,
        "id": resource.id,
        "name": resource.name,
        "fields": Value::Object(fields_map),
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_profile_processes_ports_and_status() {
        let profile = parse_server_profile(
            "system=Linux\nPRETTY_NAME=\"Ubuntu 24.04\"\ncpu_cores=4\npackage=apt\ndisk=nvme0n1|100000|0\nsysctl.fs.file-max=65536\n",
        );
        assert_eq!(profile["system"], "Linux");
        assert_eq!(profile["distribution"], "Ubuntu 24.04");
        assert_eq!(profile["cpuCores"], 4);
        assert_eq!(profile["disks"][0]["medium"], "SSD");

        let status = parse_server_status_snapshot(
            "s1",
            "PAGASHELL_STATUS_OS\nLinux\nPAGASHELL_STATUS_UPTIME\n123.5 10.0\nPAGASHELL_STATUS_CPU\ncpu  10 1 5 100 0 0 0 0\ncpu0 5 0 2 50 0 0 0 0\nPAGASHELL_STATUS_MEMORY\nMemTotal: 1000 kB\nMemAvailable: 500 kB\nPAGASHELL_STATUS_FILESYSTEMS\n/dev/sda1 100 40 60 40% /\nPAGASHELL_STATUS_END\n",
        )
        .unwrap();
        assert_eq!(status["session_id"], "s1");
        assert_eq!(status["memoryTotalBytes"], 1000 * 1024);
        assert_eq!(status["cpuCores"], 1);

        let procs = parse_processes(
            "PAGA_PROCESSES_V1\nTIME 100.0\nMEMORY 1024000\nPROCESSES\n  42 root 12.5 2048 00:01:23 Mon Jan  1 00:00:00 2024 nginx\nPAGA_PROCESSES_END\n",
            false,
            10,
        )
        .unwrap();
        assert_eq!(procs["processes"][0]["pid"], 42);
        assert_eq!(procs["processes"][0]["name"], "nginx");

        let ports = parse_network_ports(
            "PAGA_NETWORK_PORTS_V1\nACCESS FULL\nSS4\ntcp LISTEN 0 128 0.0.0.0:22 0.0.0.0:* users:((\"sshd\",pid=100,fd=3))\nEND_PORTS\n",
        )
        .unwrap();
        assert_eq!(ports["ports"][0]["port"], 22);
        assert_eq!(ports["ports"][0]["processes"][0]["name"], "sshd");
    }
}
