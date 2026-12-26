//! Process collection, identity checks, interval accounting and presentation indexes.
use std::collections::HashMap;

use anyhow::{anyhow, ensure, Result};
use flutter_rust_bridge::frb;

pub use super::operation_rows::RowIndexes;
use super::operation_rows::{page, RowSelection};
use crate::frb_generated::RustOpaque;

const INVALID: &str = "进程数据格式无效";
const CHANGED: &str = "进程已变化，请刷新后重试";

#[derive(Clone, Debug)]
pub struct ProcessRecord {
    pub pid: u32,
    pub user: String,
    pub name: String,
    pub started_at: String,
    pub cpu_seconds: f64,
    pub cpu_percent: f64,
    pub memory_bytes: i64,
    pub memory_percent: f64,
}

#[derive(Debug)]
pub struct ProcessInformation {
    pub process: ProcessRecord,
    pub parent_pid: u32,
    pub state: String,
    pub nice: i32,
    pub elapsed: String,
    pub virtual_memory_bytes: i64,
    pub executable_path: Option<String>,
}

/// No process or session globals. Each panel supplies its own last accepted
/// sample, so hidden panels, other tools and late responses cannot reset it.
pub struct ProcessTable {
    session_id: Option<u32>,
    sampled_at_seconds: f64,
    rows: Vec<ProcessRecord>,
    pid_index: HashMap<u32, usize>,
    cpu: Vec<u32>,
    memory: Vec<u32>,
}

pub struct ProcessSample {
    pub sampled_at_seconds: f64,
    pub memory_total: i64,
    pub count: u32,
    pub table: RustOpaque<ProcessTable>,
}

impl ProcessTable {
    fn order(&self, by_memory: bool) -> &[u32] {
        if by_memory {
            &self.memory
        } else {
            &self.cpu
        }
    }

    pub(crate) fn sorted(&self, by_memory: bool) -> impl Iterator<Item = &ProcessRecord> {
        self.order(by_memory)
            .iter()
            .map(|&index| &self.rows[index as usize])
    }

    fn lookup(&self, pid: u32) -> Option<&ProcessRecord> {
        self.pid_index.get(&pid).map(|&index| &self.rows[index])
    }
}

#[frb(sync)]
pub fn process_by_pid(table: RustOpaque<ProcessTable>, pid: u32) -> Option<ProcessRecord> {
    table.lookup(pid).cloned()
}

fn format_u32_stack(mut value: u32, buf: &mut [u8; 10]) -> &str {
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

/// Filter on the bridge worker pool. Matching row indexes stay in Rust.
pub fn process_matches(
    table: RustOpaque<ProcessTable>,
    by_memory: bool,
    term: String,
) -> RowSelection {
    let query = term.trim().to_lowercase();
    let ascii = query.is_ascii();
    let numeric = query.bytes().all(|c| c.is_ascii_digit());
    let mut pid_buf = [0u8; 10];
    table
        .order(by_memory)
        .iter()
        .copied()
        .filter(|&index| {
            let row = &table.rows[index as usize];
            contains_query(&row.name, &query, ascii)
                || contains_query(&row.user, &query, ascii)
                || (numeric && format_u32_stack(row.pid, &mut pid_buf).contains(&query))
        })
        .collect()
}

/// A synchronous page only copies bounded, immutable, already parsed rows.
/// Without an order, retain ps order. A filtered page supplies source indexes.
#[frb(sync)]
pub fn process_page(
    table: RustOpaque<ProcessTable>,
    offset: u32,
    by_memory: Option<bool>,
    indices: Option<RustOpaque<RowIndexes>>,
) -> Vec<ProcessRecord> {
    page(
        &table.rows,
        offset,
        by_memory.map(|mem| table.order(mem)),
        indices.as_deref(),
    )
}

fn next<'a>(line: &mut &'a str) -> Option<&'a str> {
    let (field, tail) = line.trim_start().split_once(char::is_whitespace)?;
    *line = tail;
    Some(field)
}

fn unsigned(value: &str) -> Option<u32> {
    if !value.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    value.parse().ok()
}

fn percent(value: &str) -> Option<f64> {
    if !value.bytes().all(|b| b.is_ascii_digit() || b == b'.') {
        return None;
    }
    value
        .parse::<f64>()
        .ok()
        .filter(|v| v.is_finite() && *v >= 0.0)
}

fn rss(value: &str) -> Option<i64> {
    value
        .parse::<i64>()
        .ok()
        .filter(|&n| n >= 0)?
        .checked_mul(1024)
}

fn cpu_seconds(value: &str) -> Option<f64> {
    let (days, time) = if let Some((days, rest)) = value.split_once('-') {
        (days.parse::<u64>().ok()? as f64, rest)
    } else {
        (0.0, value)
    };
    let mut fields = time.rsplit(':');
    let seconds = percent(fields.next()?)?;
    let minutes = percent(fields.next()?)?;
    let hours = match fields.next() {
        Some(h) => percent(h)?,
        None => 0.0,
    };
    let total = days * 86400.0 + hours * 3600.0 + minutes * 60.0 + seconds;
    (fields.next().is_none() && total.is_finite()).then_some(total)
}

fn start_time(line: &mut &str) -> Option<String> {
    let fields = [
        next(line)?,
        next(line)?,
        next(line)?,
        next(line)?,
        next(line)?,
    ];
    let [weekday, month, day, time, year] = fields;
    let valid_name = |s: &str| s.len() == 3 && s.bytes().all(|c| c.is_ascii_alphabetic());
    if !valid_name(weekday)
        || !valid_name(month)
        || !(1..=2).contains(&day.len())
        || unsigned(day).is_none()
        || year.len() != 4
        || unsigned(year).is_none()
        || time.len() != 8
        || !time.bytes().enumerate().all(|(i, c)| {
            if i == 2 || i == 5 {
                c == b':'
            } else {
                c.is_ascii_digit()
            }
        })
    {
        return None;
    }
    Some(fields.join(" "))
}

fn display_text(value: &str) -> String {
    if !value.bytes().any(|b| b.is_ascii_control()) {
        return value.to_owned();
    }
    value
        .chars()
        .map(|c| if c.is_ascii_control() { '\u{fffd}' } else { c })
        .collect()
}

fn parse_row(mut line: &str, details: bool) -> Option<(ProcessRecord, Option<DetailFields>)> {
    let pid = unsigned(next(&mut line)?)?;
    if pid == 0 || pid > i32::MAX as u32 {
        return None;
    }
    let parent = if details {
        unsigned(next(&mut line)?)?
    } else {
        0
    };
    let user = next(&mut line)?;
    let cpu_percent = percent(next(&mut line)?)?;
    let memory_percent = if details {
        percent(next(&mut line)?)?
    } else {
        0.0
    };
    let memory_bytes = rss(next(&mut line)?)?;
    let extra = if details {
        Some(DetailFields {
            parent,
            virtual_bytes: rss(next(&mut line)?)?,
            state: next(&mut line)?.into(),
            nice: next(&mut line)?.parse().ok()?,
            elapsed: next(&mut line)?.into(),
        })
    } else {
        None
    };
    let cpu_seconds = cpu_seconds(next(&mut line)?)?;
    let started_at = start_time(&mut line)?;
    let name = line.trim();
    if name.is_empty() || name.contains(['\n', '\r']) {
        return None;
    }
    Some((
        ProcessRecord {
            pid,
            user: user.into(),
            name: display_text(name),
            started_at,
            cpu_seconds,
            cpu_percent,
            memory_bytes,
            memory_percent,
        },
        extra,
    ))
}

struct DetailFields {
    parent: u32,
    virtual_bytes: i64,
    state: String,
    nice: i32,
    elapsed: String,
}

/// Parse a captured sample with the same limits and checks as the SSH collector.
pub fn decode_processes(
    output: Vec<u8>,
    previous: Option<RustOpaque<ProcessTable>>,
) -> Result<ProcessSample> {
    parse_processes(&output, None, previous.as_deref())
}

#[frb(ignore)]
pub(crate) fn parse_processes(
    output: &[u8],
    session_id: Option<u32>,
    previous: Option<&ProcessTable>,
) -> Result<ProcessSample> {
    ensure!(output.len() <= 4 * 1024 * 1024, "进程数据过大");
    let output = String::from_utf8_lossy(output);
    let mut lines = output.lines();
    ensure!(lines.any(|l| l == "PAGA_PROCESSES_V1"), INVALID);
    let mut sampled_at_seconds = 0.0_f64;
    let mut memory_total = 0_i64;
    let mut unsupported = false;
    for line in lines.by_ref() {
        match line {
            "PROCESSES" => break,
            "PAGA_PROCESSES_END" if unsupported => {
                return Err(anyhow!("进程管理仅支持 Linux 和 macOS"))
            }
            "PAGA_PROCESSES_END" => return Err(anyhow!(INVALID)),
            "UNSUPPORTED" => unsupported = true,
            _ => {
                if let Some(time) = line.strip_prefix("TIME ") {
                    sampled_at_seconds = time.parse().unwrap_or_default();
                }
                if let Some(total) = line.strip_prefix("MEMORY ") {
                    memory_total = total.parse().unwrap_or_default();
                }
            }
        }
    }
    ensure!(
        !unsupported
            && sampled_at_seconds.is_finite()
            && sampled_at_seconds > 0.0
            && memory_total > 0,
        INVALID
    );
    let previous = previous
        .filter(|p| p.session_id == session_id && p.sampled_at_seconds < sampled_at_seconds);
    let mut rows = Vec::new();
    let mut pid_index = HashMap::new();
    let mut saw_row = false;
    let mut complete = false;
    for line in lines {
        if line == "PAGA_PROCESSES_END" {
            complete = true;
            break;
        }
        if line.trim().is_empty() {
            continue;
        }
        saw_row = true;
        let Some((mut row, _)) = parse_row(line, false) else {
            continue;
        };
        let std::collections::hash_map::Entry::Vacant(slot) = pid_index.entry(row.pid) else {
            continue;
        };
        if let Some(prev) = previous {
            if let Some(old) = prev.lookup(row.pid) {
                if old.started_at == row.started_at && row.cpu_seconds >= old.cpu_seconds {
                    let cpu = (row.cpu_seconds - old.cpu_seconds)
                        / (sampled_at_seconds - prev.sampled_at_seconds)
                        * 100.0;
                    if cpu.is_finite() {
                        row.cpu_percent = cpu;
                    }
                }
            }
        }
        row.memory_percent = row.memory_bytes as f64 / memory_total as f64 * 100.0;
        slot.insert(rows.len());
        rows.push(row);
    }
    ensure!(complete && (!saw_row || !rows.is_empty()), INVALID);
    let count = rows.len() as u32;
    let mut cpu: Vec<_> = (0..count).collect();
    let mut memory = cpu.clone();
    cpu.sort_unstable_by(|&a, &b| {
        let (a, b) = (&rows[a as usize], &rows[b as usize]);
        b.cpu_percent
            .total_cmp(&a.cpu_percent)
            .then_with(|| a.pid.cmp(&b.pid))
    });
    memory.sort_unstable_by_key(|&i| {
        let row = &rows[i as usize];
        (std::cmp::Reverse(row.memory_bytes), row.pid)
    });
    Ok(ProcessSample {
        sampled_at_seconds,
        memory_total,
        count,
        table: RustOpaque::new(ProcessTable {
            session_id,
            sampled_at_seconds,
            rows,
            pid_index,
            cpu,
            memory,
        }),
    })
}

pub fn decode_process_details(
    output: Vec<u8>,
    pid: u32,
    started_at: String,
) -> Result<ProcessInformation> {
    ensure!(output.len() <= 4 * 1024 * 1024, "进程数据过大");
    let text = String::from_utf8_lossy(&output);
    let (_, body) = text
        .split_once("PAGA_PROCESS_DETAILS_V1\n")
        .ok_or_else(|| anyhow!(INVALID))?;
    let (row, tail) = body
        .split_once("\nPAGA_PROCESS_PATH\0")
        .ok_or_else(|| anyhow!(INVALID))?;
    let path = tail
        .trim_end()
        .strip_suffix("\0\nPAGA_PROCESS_DETAILS_END")
        .ok_or_else(|| anyhow!(INVALID))?;
    ensure!(!path.contains('\0'), INVALID);
    let Some((process, Some(extra))) = parse_row(row, true) else {
        return Err(anyhow!(INVALID));
    };
    ensure!(
        process.pid == pid && process.started_at == started_at,
        CHANGED
    );
    Ok(ProcessInformation {
        process,
        parent_pid: extra.parent,
        state: extra.state,
        nice: extra.nice,
        elapsed: extra.elapsed,
        virtual_memory_bytes: extra.virtual_bytes,
        executable_path: path.starts_with('/').then(|| display_text(path)),
    })
}

#[cfg(test)]
#[path = "processes_tests.rs"]
mod tests;
