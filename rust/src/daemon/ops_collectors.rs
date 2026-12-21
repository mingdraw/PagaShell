//! Pure-Rust parsers for SSH server profile, status, processes, ports, and Docker outputs.
use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};

use serde_json::{json, Map, Value};

use crate::api::docker::DockerResourceKind;
use crate::api::port_table::clean_text as clean_port_text;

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
// Server status uses the desktop decoder. Only the MCP projection is limited.
// =============================================================================

pub(crate) fn parse_server_status_snapshot(
    session_id: &str,
    output: &str,
) -> Result<Value, String> {
    let sample = crate::api::server_status::parse_status(output, None, None)
        .map_err(|error| error.to_string())?;
    let volumes = sample
        .storage
        .expect("standalone status always includes storage");
    let cpu_cores_len = sample.cores.len();
    Ok(json!({
        "session_id": session_id,
        "system": sample.system_release.unwrap_or(sample.system),
        "architecture": sample.architecture,
        "uptimeSeconds": sample.uptime_seconds,
        "cpuFraction": sample.cpu_fraction,
        "cpuCores": if cpu_cores_len == 0 { Value::Null } else { Value::from(cpu_cores_len) },
        "cpuNote": "null means unavailable from a single sample; do not interpret as zero.",
        "loadAverage": sample.load_average,
        "memoryTotalBytes": sample.memory_total,
        "memoryAvailableBytes": sample.memory_available,
        "swapTotalBytes": sample.swap_total,
        "swapUsedBytes": sample.swap_used,
        "storage": volumes.disks.iter().take(24).map(|d| {
            json!({
                "name": d.name,
                "devices": d.devices.iter().take(12).collect::<Vec<_>>(),
                "totalBytes": d.total,
                "usedBytes": d.used,
                "availableBytes": d.available,
            })
        }).collect::<Vec<_>>(),
        "filesystems": volumes.filesystems.iter().take(24).map(|fs| {
            let usable = fs.used as f64 + fs.available as f64;
            json!({
                "mount": fs.mount,
                "totalBytes": fs.total,
                "availableBytes": fs.available,
                "usedFraction": if usable > 0.0 { (fs.used as f64 / usable).clamp(0.0, 1.0) } else { 0.0 },
            })
        }).collect::<Vec<_>>(),
    }))
}

// =============================================================================
// Desktop and MCP share the Rust tables. Only tool responses are truncated.
// =============================================================================

pub(crate) fn process_summary(
    sample: &crate::api::processes::ProcessSample,
    by_memory: bool,
    limit: usize,
) -> Value {
    let rows: Vec<_> = sample
        .table
        .sorted(by_memory)
        .take(limit)
        .map(|p| {
            json!({
                "pid": p.pid, "user": p.user, "name": p.name,
                "cpuPercent": p.cpu_percent, "memoryBytes": p.memory_bytes,
            })
        })
        .collect();
    json!({
        "total": sample.count, "sort": if by_memory { "memory" } else { "cpu" },
        "sampledAtSeconds": sample.sampled_at_seconds, "processes": rows,
    })
}

pub(crate) fn port_summary(sample: &crate::api::port_table::PortSample) -> Value {
    let ports: Vec<_> = sample.table.rows.iter().take(100).map(|row| json!({
        "protocol": row.protocol.name(), "port": row.port,
        "addresses": row.addresses.iter().take(12).map(|a| &a.address).collect::<Vec<_>>(),
        "processes": row.processes.iter().take(8).map(|p| json!({ "pid": p.pid, "name": p.name })).collect::<Vec<_>>(),
    })).collect();
    json!({"limited": sample.limited, "total": sample.count, "ports": ports})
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

        let procs = crate::api::processes::parse_processes(
            b"PAGA_PROCESSES_V1\nTIME 100.0\nMEMORY 1024000\nPROCESSES\n  42 root 12.5 2048 00:01:23 Mon Jan  1 00:00:00 2024 nginx\nPAGA_PROCESSES_END\n",
            None, None,
        )
        .unwrap();
        let procs = process_summary(&procs, false, 10);
        assert_eq!(procs["processes"][0]["pid"], 42);
        assert_eq!(procs["processes"][0]["name"], "nginx");

        let ports = crate::api::port_table::parse_ports(
            "PAGA_NETWORK_PORTS_V1\nACCESS FULL\nSS4\ntcp LISTEN 0 128 0.0.0.0:22 0.0.0.0:* users:((\"sshd\",pid=100,fd=3))\nEND_PORTS\n",
        )
        .unwrap();
        let ports = port_summary(&ports);
        assert_eq!(ports["ports"][0]["port"], 22);
        assert_eq!(ports["ports"][0]["processes"][0]["name"], "sshd");
    }
}
