//! Static storage topology. Most polls reuse both the parsed view in the UI
//! and the immutable source identity in Rust, including across equal refreshes.
use super::{Sections, StatusDisk, StatusFilesystem as Fs, StatusStorage};
use serde_json::Value;
use std::collections::{BTreeSet, HashMap, HashSet};
use std::sync::Arc;

const KEYS: [&str; 6] = [
    "FILESYSTEMS",
    "LINUX_STORAGE",
    "LINUX_DEVICE_ALIASES",
    "MAC_STORAGE",
    "MAC_APFS",
    "MAC_DISK_NAME",
];

pub(super) type Source = [String; KEYS.len()];

pub(super) fn read(
    sections: &Sections<'_>,
    mac: bool,
    previous: Option<&Arc<Source>>,
) -> (Arc<Source>, Option<StatusStorage>) {
    // Check the full contents; identical byte counts or mount names do not
    // imply identical free space. Avoid retaining the original runtime sample.
    if let Some(old) = previous {
        if KEYS.iter().zip(old.iter()).all(|(key, value)| {
            value
                .lines()
                .eq(sections.get(key).into_iter().flatten().copied())
        }) {
            return (old.clone(), None);
        }
    }
    let source =
        Arc::new(KEYS.map(|key| sections.get(key).map(|v| v.join("\n")).unwrap_or_default()));
    let rows = source[0].lines().filter_map(filesystem);
    let storage = if mac {
        mac_storage(&source, rows)
    } else {
        linux_storage(&source, rows.collect())
    };
    (source, Some(storage))
}

fn filesystem(line: &str) -> Option<Fs> {
    let mut fields = line.split_whitespace();
    let device = fields.next()?;
    let kib = |s: &str| s.parse::<i64>().ok()?.checked_mul(1024);
    let total = kib(fields.next()?)?;
    if total <= 0 {
        return None;
    }
    let used = kib(fields.next()?)?;
    let available = kib(fields.next()?)?;
    fields.next()?;
    // macOS df may add iused, ifree and %iused before the mount path.
    if fields.clone().nth(2).is_some_and(|s| s.ends_with('%')) && fields.clone().nth(3).is_some() {
        fields.nth(2);
    }
    let mount = fields.collect::<Vec<_>>().join(" ");
    (!mount.is_empty()).then(|| Fs {
        mount,
        name: None,
        device: device.into(),
        total,
        used,
        available,
    })
}

fn json(value: &str) -> Value {
    serde_json::from_str(value).unwrap_or(Value::Null)
}

fn number(v: &Value) -> Option<i64> {
    v.as_i64()
        .or_else(|| v.as_str()?.parse().ok())
        .or_else(|| v.as_f64().map(|n| n as i64))
}

fn device(s: &str) -> &str {
    s.strip_prefix("/dev/").unwrap_or(s)
}

fn id(value: &Value) -> &str {
    device(value.as_str().unwrap_or_default())
}

fn array(v: &Value) -> &[Value] {
    v.as_array().map(Vec::as_slice).unwrap_or_default()
}

#[derive(Default)]
struct Groups {
    ids: HashMap<String, usize>,
    disks: Vec<StatusDisk>,
    counted: HashSet<(usize, String)>,
    mounts: HashSet<(usize, String)>,
}

impl Groups {
    fn group(&mut self, devices: Vec<String>, capacity: Option<i64>) -> usize {
        let id = devices.join("+");
        if let Some(index) = self.ids.get(&id) {
            return *index;
        }
        let index = self.disks.len();
        self.ids.insert(id.clone(), index);
        self.disks.push(StatusDisk {
            id,
            devices,
            name: String::new(),
            total: capacity.unwrap_or(0),
            used: None,
            available: None,
            filesystem_indices: Vec::new(),
        });
        index
    }

    fn add(&mut self, group: usize, index: usize, fs: &Fs, identity: &str, usage: (i64, i64, i64)) {
        let disk = &mut self.disks[group];
        if let Some(name) = &fs.name {
            if disk.name.is_empty() || fs.mount == "/" {
                disk.name.clone_from(name);
            }
        }
        if self.mounts.insert((group, fs.mount.clone())) {
            disk.filesystem_indices.push(index as u32);
        }
        if !self.counted.insert((group, identity.into())) {
            return;
        }
        disk.total = disk.total.saturating_add(usage.0);
        disk.used = Some(disk.used.unwrap_or(0).saturating_add(usage.1));
        disk.available = Some(disk.available.unwrap_or(0).saturating_add(usage.2));
    }

    fn finish<'a>(
        mut self,
        filesystems: Vec<Fs>,
        devices: impl Iterator<Item = (&'a str, Option<i64>)>,
    ) -> StatusStorage {
        let mounted: HashSet<_> = self
            .disks
            .iter()
            .flat_map(|d| d.devices.iter().cloned())
            .collect();
        for (id, capacity) in devices {
            if !mounted.contains(id) {
                self.group(vec![id.into()], capacity);
            }
        }
        for disk in &mut self.disks {
            if disk.name.is_empty() {
                disk.name = disk.devices.join(" + ");
            }
        }
        StatusStorage {
            filesystems,
            disks: self.disks,
        }
    }
}

#[derive(Default)]
struct Topology<'a> {
    nodes: HashMap<&'a str, &'a Value>,
    aliases: HashMap<&'a str, &'a str>,
    parents: HashMap<&'a str, Vec<&'a str>>,
    disks: Vec<&'a str>,
}

impl<'a> Topology<'a> {
    fn visit(&mut self, node: &'a Value, parent: Option<&'a str>) {
        let name = id(&node["name"]);
        let key = node["kname"].as_str().map(device).unwrap_or(name);
        if key.is_empty() {
            return;
        }
        if self.nodes.insert(key, node).is_none() && node["type"] == "disk" {
            self.disks.push(key);
        }
        if !name.is_empty() {
            self.aliases.insert(name, key);
        }
        self.aliases.insert(key, key);
        let pk = id(&node["pkname"]);
        let parents = self.parents.entry(key).or_default();
        if let Some(parent) = parent {
            parents.push(parent);
        }
        if !pk.is_empty() && Some(pk) != parent {
            parents.push(pk);
        }
        for child in array(&node["children"]) {
            self.visit(child, Some(key));
        }
    }

    // Multi-parent LVM and RAID nodes can form a graph. Walk each ancestor
    // only once, including malformed cycles and long pkname chains.
    fn roots(&self, start: &str) -> BTreeSet<&'a str> {
        let mut roots = BTreeSet::new();
        let mut visited = HashSet::new();
        let mut next = vec![start];
        while let Some(node) = next.pop() {
            let Some(&key) = self.aliases.get(node) else {
                continue;
            };
            if !visited.insert(key) {
                continue;
            }
            if self.nodes.get(key).is_some_and(|v| v["type"] == "disk") {
                roots.insert(key);
            } else if let Some(parents) = self.parents.get(key) {
                next.extend(parents);
            }
        }
        roots
    }
}

fn linux_storage(source: &Source, filesystems: Vec<Fs>) -> StatusStorage {
    let data = json(&source[1]);
    let mut graph = Topology::default();
    for node in array(&data["blockdevices"]) {
        graph.visit(node, None);
    }
    for line in source[2].lines() {
        let Some((from, to)) = line.split_once('\t') else {
            continue;
        };
        let (from, to) = (device(from), device(to));
        if !from.is_empty() && !to.is_empty() {
            graph
                .aliases
                .insert(from, graph.aliases.get(to).copied().unwrap_or(to));
        }
    }
    let mut by_uuid = HashMap::<&str, BTreeSet<&str>>::new();
    fn uuid<'a>(node: &&'a Value) -> Option<&'a str> {
        node["uuid"].as_str().filter(|s| !s.is_empty())
    }
    for (&key, node) in &graph.nodes {
        if let Some(identity) = uuid(node) {
            by_uuid
                .entry(identity)
                .or_default()
                .extend(graph.roots(key));
        }
    }
    let mut groups = Groups::default();
    for (index, fs) in filesystems.iter().enumerate() {
        let name = device(&fs.device);
        let key = graph.aliases.get(name).copied().unwrap_or(name);
        let identity = graph.nodes.get(key).and_then(uuid);
        let roots = identity
            .and_then(|s| by_uuid.get(s))
            .cloned()
            .unwrap_or_else(|| graph.roots(key));
        let devices = if roots.is_empty() {
            vec![key.to_owned()]
        } else {
            roots.into_iter().map(str::to_owned).collect()
        };
        let group = groups.group(devices, None);
        groups.add(
            group,
            index,
            fs,
            identity.unwrap_or(key),
            (fs.total, fs.used, fs.available),
        );
    }
    groups.finish(
        filesystems,
        graph
            .disks
            .iter()
            .map(|&d| (d, number(&graph.nodes[d]["size"]))),
    )
}

fn whole(s: &str) -> &str {
    let Some(number) = s.strip_prefix("disk") else {
        return s;
    };
    let len = number.bytes().take_while(u8::is_ascii_digit).count();
    if len == 0 {
        s
    } else {
        &s[..4 + len]
    }
}

fn base_volume(s: &str) -> &str {
    s.rsplit_once('s')
        .filter(|(_, part)| !part.is_empty() && part.bytes().all(|b| b.is_ascii_digit()))
        .map_or(s, |(base, _)| base)
}

fn mac_storage(source: &Source, rows: impl Iterator<Item = Fs>) -> StatusStorage {
    let disks = json(&source[3]);
    let apfs = json(&source[4]);
    let mut physical = HashSet::new();
    let mut capacities = Vec::new();
    let mut owners = HashMap::new();
    let mut names = HashMap::new();
    for disk in array(&disks["AllDisksAndPartitions"]) {
        let root = id(&disk["DeviceIdentifier"]);
        if root.is_empty() {
            continue;
        }
        physical.insert(root);
        capacities.push((root, number(&disk["Size"])));
        for part in std::iter::once(disk).chain(array(&disk["Partitions"])) {
            let key = id(&part["DeviceIdentifier"]);
            owners.insert(key, root);
            if let Some(name) = part["VolumeName"].as_str().filter(|s| !s.is_empty()) {
                names.insert(key, name);
            }
        }
    }
    let mut volumes = HashMap::new();
    let mut hidden = HashSet::new();
    for container in array(&apfs["Containers"]) {
        let key = id(&container["ContainerReference"]);
        if key.is_empty() {
            continue;
        }
        for v in array(&container["Volumes"]) {
            let vol = id(&v["DeviceIdentifier"]);
            if vol.is_empty() {
                continue;
            }
            volumes.insert(vol, (key, container));
            if let Some(name) = v["Name"].as_str().filter(|s| !s.is_empty()) {
                names.insert(vol, name);
            }
            let roles = array(&v["Roles"]);
            if !roles.is_empty() && !roles.iter().any(|r| r == "System" || r == "Data") {
                hidden.insert(vol);
            }
        }
    }
    let rows: Vec<_> = rows.collect();
    let snapshots: HashSet<String> = if volumes.is_empty() {
        rows.iter()
            .map(|fs| device(&fs.device))
            .filter(|d| {
                let base = base_volume(d);
                d.starts_with("disk")
                    && *d != base
                    && base != base_volume(base)
                    && base_volume(base) == whole(d)
            })
            .map(|d| whole(d).into())
            .collect()
    } else {
        HashSet::new()
    };
    let mut filesystems = vec![];
    let mut groups = Groups::default();
    for mut fs in rows {
        let dev = device(&fs.device);
        if !dev.starts_with("disk") {
            continue;
        }
        let volume = if volumes.contains_key(dev) {
            dev
        } else {
            base_volume(dev)
        };
        if hidden.contains(volume)
            || (fs.mount.starts_with("/System/Volumes/") && fs.mount != "/System/Volumes/Data")
        {
            continue;
        }
        let container = volumes.get(volume).copied();
        let mut ids = BTreeSet::new();
        if let Some((_, entry)) = container {
            for store in array(&entry["PhysicalStores"]) {
                let name = id(&store["DeviceIdentifier"]);
                if !name.is_empty() {
                    ids.insert(owners.get(name).copied().unwrap_or_else(|| whole(name)));
                }
            }
        }
        if ids.is_empty() {
            ids.insert(owners.get(dev).copied().unwrap_or_else(|| whole(dev)));
        }
        if !physical.is_empty() && ids.iter().any(|d| !physical.contains(d)) {
            continue;
        }
        fs.name = names
            .get(dev)
            .or_else(|| names.get(volume))
            .copied()
            .or_else(|| {
                (fs.mount == "/")
                    .then_some(source[5].as_str())
                    .filter(|v| !v.is_empty())
            })
            .map(str::to_owned);
        let group = groups.group(ids.into_iter().map(str::to_owned).collect(), None);
        // APFS data and system volumes share the capacity of the container.
        let capacity = container.and_then(|(_, c)| {
            let total = number(&c["CapacityCeiling"]).filter(|n| *n > 0)?;
            let free = number(&c["CapacityFree"])?.clamp(0, total);
            Some((total, total - free, free))
        });
        let shared = snapshots.contains(whole(dev));
        let identity =
            container
                .map(|(key, _)| key)
                .unwrap_or(if shared { whole(dev) } else { dev });
        let used = if shared {
            fs.total - fs.available.clamp(0, fs.total)
        } else {
            fs.used
        };
        groups.add(
            group,
            filesystems.len(),
            &fs,
            identity,
            capacity.unwrap_or((fs.total, used, fs.available)),
        );
        filesystems.push(fs);
    }
    groups.finish(filesystems, capacities.into_iter())
}
