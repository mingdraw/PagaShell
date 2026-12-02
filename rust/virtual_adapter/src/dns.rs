use std::collections::HashMap;
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr};
use std::str::FromStr;
use std::sync::{Mutex, RwLock};

use anyhow::{bail, Result};
use ipnet::{Ipv4Net, Ipv6Net};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};

use crate::config::{is_valid_domain, AddressSet, Plan};

pub const DNS_TYPE_A: u16 = 1;
pub const DNS_TYPE_AAAA: u16 = 28;
pub const DNS_CLASS_IN: u16 = 1;

const RCODE_NO_ERROR: u8 = 0;
const RCODE_SERVER_FAILURE: u8 = 2;
const RCODE_REFUSED: u8 = 5;

#[derive(Debug, Clone)]
pub struct DnsQuestion {
    pub raw_name: String,
    pub qtype: u16,
    pub qclass: u16,
}

#[derive(Debug, Clone)]
pub struct DnsQuery {
    pub id: u16,
    pub rd: bool,
    pub opcode: u8,
    pub question: DnsQuestion,
}

struct FakeIpTable {
    names: Vec<String>,
    index: HashMap<String, u32>,
}

pub struct SplitDns {
    plan: RwLock<Plan>,
    pub server: IpAddr,
    fake4: Ipv4Net,
    fake6: Ipv6Net,
    table: Mutex<FakeIpTable>,
}

impl SplitDns {
    pub fn new(plan: Plan, addresses: AddressSet) -> Self {
        Self {
            plan: RwLock::new(plan),
            server: IpAddr::from_str(addresses.dns).expect("valid dns ip"),
            fake4: Ipv4Net::from_str(addresses.fake4)
                .expect("valid fake4")
                .trunc(),
            fake6: Ipv6Net::from_str(addresses.fake6)
                .expect("valid fake6")
                .trunc(),
            table: Mutex::new(FakeIpTable {
                names: vec![String::new()],
                index: HashMap::new(),
            }),
        }
    }

    pub fn update_plan(&self, plan: Plan) {
        *self.plan.write().expect("dns plan lock") = plan;
    }

    pub fn in_fake_range(&self, ip: IpAddr) -> bool {
        match ip {
            IpAddr::V4(v4) => self.fake4.contains(&v4),
            IpAddr::V6(v6) => self.fake6.contains(&v6),
        }
    }

    /// Returns `(Some(hostname), true)` for a known synthetic IP,
    /// `(None, true)` for an expired or unowned IP inside the fake range,
    /// and `(None, false)` for an address outside the fake range.
    pub fn name_for(&self, ip: IpAddr) -> (Option<String>, bool) {
        if !self.in_fake_range(ip) {
            return (None, false);
        }
        let idx = match ip {
            IpAddr::V4(v4) => {
                let raw = u32::from(v4);
                let host_bits = 32 - u32::from(self.fake4.prefix_len());
                let mask = (1u32 << host_bits) - 1;
                raw & mask
            }
            IpAddr::V6(v6) => {
                let raw = v6.octets();
                if u32::from_be_bytes([raw[8], raw[9], raw[10], raw[11]]) != 0 {
                    return (None, true);
                }
                u32::from_be_bytes([raw[12], raw[13], raw[14], raw[15]])
            }
        };
        let table = self.table.lock().expect("dns table lock");
        let name = table
            .names
            .get(idx as usize)
            .filter(|s| !s.is_empty())
            .cloned();
        (name, true)
    }

    pub fn address(&self, name: &str, ipv6: bool) -> Option<IpAddr> {
        let mut table = self.table.lock().expect("dns table lock");
        let index = if let Some(&existing) = table.index.get(name) {
            existing
        } else {
            // Never reuse a synthetic address within a lease: an application can
            // keep an older DNS answer after its TTL has expired.
            let limit = (1usize << (32 - usize::from(self.fake4.prefix_len()))) - 1;
            if table.names.len() >= limit {
                return None;
            }
            let next = table.names.len() as u32;
            table.names.push(name.to_string());
            table.index.insert(name.to_string(), next);
            next
        };
        if ipv6 {
            let mut raw = self.fake6.network().octets();
            raw[12..16].copy_from_slice(&index.to_be_bytes());
            Some(IpAddr::V6(Ipv6Addr::from(raw)))
        } else {
            let base = u32::from(self.fake4.network());
            Some(IpAddr::V4(Ipv4Addr::from(base + index)))
        }
    }

    /// A `None` reply means this is an ordinary DNS request for the selected original
    /// resolver. Domain matches never require that resolver to know the private name.
    #[cfg_attr(not(test), allow(dead_code))]
    pub fn answer(&self, packet: &[u8], synthetic: bool) -> Option<Vec<u8>> {
        let query = parse_dns_query(packet)?;
        self.answer_query(&query, synthetic)
    }

    pub fn answer_query(&self, query: &DnsQuery, synthetic: bool) -> Option<Vec<u8>> {
        let host = query
            .question
            .raw_name
            .to_ascii_lowercase()
            .trim_end_matches('.')
            .to_string();
        let (control, matched) = {
            let plan = self.plan.read().expect("dns plan lock");
            let control = plan
                .control_hosts
                .iter()
                .any(|value| value.trim_end_matches('.').eq_ignore_ascii_case(&host));
            let matched = !control && (host == plan.probe_domain() || plan.matches_name(&host));
            (control, matched)
        };
        let _ = control;
        if !synthetic && !matched {
            return None;
        }
        if !matched
            || !is_valid_domain(&host)
            || host.len() > 253
            || query.question.qclass != DNS_CLASS_IN
            || query.opcode != 0
        {
            return pack_dns_reply(query, RCODE_REFUSED, None);
        }
        if query.question.qtype == DNS_TYPE_A || query.question.qtype == DNS_TYPE_AAAA {
            let Some(ip) = self.address(&host, query.question.qtype == DNS_TYPE_AAAA) else {
                return pack_dns_reply(query, RCODE_SERVER_FAILURE, None);
            };
            return pack_dns_reply(query, RCODE_NO_ERROR, Some(ip));
        }
        pack_dns_reply(query, RCODE_NO_ERROR, None)
    }
}

pub fn parse_dns_query(packet: &[u8]) -> Option<DnsQuery> {
    if packet.len() < 12 {
        return None;
    }
    let id = u16::from_be_bytes([packet[0], packet[1]]);
    let flags = u16::from_be_bytes([packet[2], packet[3]]);
    let qr = (flags & 0x8000) != 0;
    let opcode = ((flags >> 11) & 0x0f) as u8;
    let rd = (flags & 0x0100) != 0;
    let qdcount = u16::from_be_bytes([packet[4], packet[5]]);
    if qr || qdcount != 1 {
        return None;
    }
    let (raw_name, next_offset) = decode_dns_name(packet, 12)?;
    if next_offset + 4 > packet.len() {
        return None;
    }
    let qtype = u16::from_be_bytes([packet[next_offset], packet[next_offset + 1]]);
    let qclass = u16::from_be_bytes([packet[next_offset + 2], packet[next_offset + 3]]);
    Some(DnsQuery {
        id,
        rd,
        opcode,
        question: DnsQuestion {
            raw_name,
            qtype,
            qclass,
        },
    })
}

fn decode_dns_name(packet: &[u8], start: usize) -> Option<(String, usize)> {
    let mut offset = start;
    let mut jumped = false;
    let mut end_offset = start;
    let mut jumps = 0usize;
    let mut labels: Vec<String> = Vec::new();
    let mut wire_len = 0usize;

    loop {
        if offset >= packet.len() {
            return None;
        }
        let len = packet[offset];
        if len == 0 {
            if !jumped {
                end_offset = offset + 1;
            }
            break;
        }
        if (len & 0xc0) == 0xc0 {
            if offset + 1 >= packet.len() {
                return None;
            }
            let ptr = (((len & 0x3f) as usize) << 8) | (packet[offset + 1] as usize);
            if ptr >= packet.len() {
                return None;
            }
            if !jumped {
                end_offset = offset + 2;
                jumped = true;
            }
            jumps += 1;
            if jumps > 16 {
                return None;
            }
            offset = ptr;
            continue;
        }
        if (len & 0xc0) != 0 {
            return None;
        }
        let label_len = len as usize;
        offset += 1;
        if offset + label_len > packet.len() {
            return None;
        }
        wire_len += label_len + 1;
        if wire_len > 254 {
            return None;
        }
        let label = std::str::from_utf8(&packet[offset..offset + label_len]).ok()?;
        labels.push(label.to_string());
        offset += label_len;
    }

    let name = if labels.is_empty() {
        ".".to_string()
    } else {
        format!("{}.", labels.join("."))
    };
    Some((name, end_offset))
}

fn encode_dns_name(name: &str, out: &mut Vec<u8>) -> Option<()> {
    let trimmed = name.trim_end_matches('.');
    if trimmed.is_empty() {
        out.push(0);
        return Some(());
    }
    let mut total = 1usize;
    for label in trimmed.split('.') {
        let bytes = label.as_bytes();
        if bytes.is_empty() || bytes.len() > 63 {
            return None;
        }
        total += 1 + bytes.len();
        if total > 255 {
            return None;
        }
        out.push(bytes.len() as u8);
        out.extend_from_slice(bytes);
    }
    out.push(0);
    Some(())
}

pub fn pack_dns_reply(query: &DnsQuery, rcode: u8, answer: Option<IpAddr>) -> Option<Vec<u8>> {
    let mut buf = Vec::with_capacity(64);
    buf.extend_from_slice(&query.id.to_be_bytes());
    let mut flags: u16 = 0x8000 | 0x0080; // QR = 1, RA = 1
    flags |= u16::from(query.opcode & 0x0f) << 11;
    if query.rd {
        flags |= 0x0100;
    }
    flags |= u16::from(rcode & 0x0f);
    buf.extend_from_slice(&flags.to_be_bytes());
    buf.extend_from_slice(&1u16.to_be_bytes()); // QDCOUNT
    let ancount: u16 = u16::from(answer.is_some());
    buf.extend_from_slice(&ancount.to_be_bytes());
    buf.extend_from_slice(&0u16.to_be_bytes()); // NSCOUNT
    buf.extend_from_slice(&0u16.to_be_bytes()); // ARCOUNT

    encode_dns_name(&query.question.raw_name, &mut buf)?;
    buf.extend_from_slice(&query.question.qtype.to_be_bytes());
    buf.extend_from_slice(&query.question.qclass.to_be_bytes());

    if let Some(ip) = answer {
        // Pointer to the question name at offset 12.
        buf.extend_from_slice(&[0xc0, 0x0c]);
        match ip {
            IpAddr::V4(v4) => {
                buf.extend_from_slice(&DNS_TYPE_A.to_be_bytes());
                buf.extend_from_slice(&DNS_CLASS_IN.to_be_bytes());
                buf.extend_from_slice(&5u32.to_be_bytes()); // TTL = 5s
                buf.extend_from_slice(&4u16.to_be_bytes());
                buf.extend_from_slice(&v4.octets());
            }
            IpAddr::V6(v6) => {
                buf.extend_from_slice(&DNS_TYPE_AAAA.to_be_bytes());
                buf.extend_from_slice(&DNS_CLASS_IN.to_be_bytes());
                buf.extend_from_slice(&5u32.to_be_bytes()); // TTL = 5s
                buf.extend_from_slice(&16u16.to_be_bytes());
                buf.extend_from_slice(&v6.octets());
            }
        }
    }
    Some(buf)
}

#[cfg(test)]
pub fn pack_dns_query(id: u16, host: &str, qtype: u16) -> Vec<u8> {
    let mut buf = Vec::with_capacity(64);
    buf.extend_from_slice(&id.to_be_bytes());
    buf.extend_from_slice(&0x0100u16.to_be_bytes()); // RD = 1
    buf.extend_from_slice(&1u16.to_be_bytes()); // QDCOUNT = 1
    buf.extend_from_slice(&[0u8; 6]);
    encode_dns_name(host, &mut buf).expect("valid query name");
    buf.extend_from_slice(&qtype.to_be_bytes());
    buf.extend_from_slice(&DNS_CLASS_IN.to_be_bytes());
    buf
}

#[cfg(test)]
pub fn extract_first_answer_ip(reply: &[u8]) -> Option<IpAddr> {
    if reply.len() < 12 {
        return None;
    }
    let ancount = u16::from_be_bytes([reply[6], reply[7]]);
    if ancount < 1 {
        return None;
    }
    let (_, mut pos) = decode_dns_name(reply, 12)?;
    pos += 4; // qtype + qclass
    let (_, next) = decode_dns_name(reply, pos)?;
    pos = next;
    if pos + 10 > reply.len() {
        return None;
    }
    let rtype = u16::from_be_bytes([reply[pos], reply[pos + 1]]);
    let rdlen = u16::from_be_bytes([reply[pos + 8], reply[pos + 9]]) as usize;
    pos += 10;
    if pos + rdlen > reply.len() {
        return None;
    }
    match (rtype, rdlen) {
        (DNS_TYPE_A, 4) => Some(IpAddr::V4(Ipv4Addr::new(
            reply[pos],
            reply[pos + 1],
            reply[pos + 2],
            reply[pos + 3],
        ))),
        (DNS_TYPE_AAAA, 16) => {
            let mut octets = [0u8; 16];
            octets.copy_from_slice(&reply[pos..pos + 16]);
            Some(IpAddr::V6(Ipv6Addr::from(octets)))
        }
        _ => None,
    }
}

pub async fn read_dns_frame<R: AsyncRead + Unpin>(reader: &mut R, max: usize) -> Result<Vec<u8>> {
    let mut len_buf = [0u8; 2];
    reader.read_exact(&mut len_buf).await?;
    let n = u16::from_be_bytes(len_buf) as usize;
    if n > max {
        bail!("DNS frame exceeds limit");
    }
    let mut buf = vec![0u8; n];
    reader.read_exact(&mut buf).await?;
    Ok(buf)
}

pub async fn write_dns_frame<W: AsyncWrite + Unpin>(writer: &mut W, data: &[u8]) -> Result<()> {
    if data.len() > u16::MAX as usize {
        bail!("DNS frame too large");
    }
    let mut frame = Vec::with_capacity(2 + data.len());
    frame.extend_from_slice(&(data.len() as u16).to_be_bytes());
    frame.extend_from_slice(data);
    writer.write_all(&frame).await?;
    writer.flush().await?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::config::ADDRESS_SETS;

    const TEST_ID: &str = "1234567890abcdef1234567890abcdef1234567890abcdef";

    fn sample_dns() -> SplitDns {
        let plan = Plan {
            id: TEST_ID.to_string(),
            port: 18080,
            suffix: vec!["corp.example".to_string()],
            control_hosts: vec!["ssh.corp.example".to_string()],
            ..Default::default()
        };
        SplitDns::new(plan, ADDRESS_SETS[0])
    }

    #[test]
    fn parses_query_with_edns0_opt_record() {
        let mut query = pack_dns_query(0x4242, "git.corp.example.", DNS_TYPE_A);
        // Set ARCOUNT = 1 and append a minimal EDNS0 OPT record.
        query[10] = 0;
        query[11] = 1;
        query.extend_from_slice(&[
            0x00, 0x00, 0x29, 0x04, 0xd0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        ]);
        let parsed = parse_dns_query(&query).expect("query with EDNS0 should parse");
        assert_eq!(parsed.id, 0x4242);
        assert_eq!(parsed.question.raw_name, "git.corp.example.");
        assert_eq!(parsed.question.qtype, DNS_TYPE_A);
    }

    #[test]
    fn rejects_response_and_compression_loop() {
        let mut response = pack_dns_query(1, "git.corp.example.", DNS_TYPE_A);
        response[2] |= 0x80; // QR = 1
        assert!(parse_dns_query(&response).is_none());

        // Self-referencing compression pointer at offset 12 -> 0xC0 0x0C.
        let loop_pkt = vec![
            0x00, 0x01, 0x01, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xc0, 0x0c,
            0x00, 0x01, 0x00, 0x01,
        ];
        assert!(parse_dns_query(&loop_pkt).is_none());
    }

    #[test]
    fn split_dns_handles_refused_nodata_and_control_hosts() {
        let dns = sample_dns();
        // Unmatched domain on synthetic server -> REFUSED (rcode = 5).
        let unmatched = pack_dns_query(7, "public.example.org.", DNS_TYPE_A);
        let reply = dns.answer(&unmatched, true).expect("synthetic reply");
        assert_eq!(reply[3] & 0x0f, RCODE_REFUSED);
        assert_eq!(u16::from_be_bytes([reply[6], reply[7]]), 0);

        // Unmatched domain on non-synthetic DNS -> None (relay upstream).
        assert!(dns.answer(&unmatched, false).is_none());

        // Control host is refused on synthetic DNS and relayed on non-synthetic DNS.
        let ctrl = pack_dns_query(8, "ssh.corp.example.", DNS_TYPE_A);
        let ctrl_reply = dns.answer(&ctrl, true).expect("control refused");
        assert_eq!(ctrl_reply[3] & 0x0f, RCODE_REFUSED);
        assert!(dns.answer(&ctrl, false).is_none());

        // Matched domain with non-A/AAAA type (e.g. HTTPS = 65) -> NOERROR with 0 answers.
        let https_q = pack_dns_query(9, "git.corp.example.", 65);
        let nodata = dns.answer(&https_q, true).expect("nodata reply");
        assert_eq!(nodata[3] & 0x0f, RCODE_NO_ERROR);
        assert_eq!(u16::from_be_bytes([nodata[6], nodata[7]]), 0);
    }
}
