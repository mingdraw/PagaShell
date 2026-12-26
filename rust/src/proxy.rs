//! Explicit HTTP / HTTPS CONNECT / SOCKS5 TCP proxies. Never decrypt website TLS.
use std::collections::{BTreeMap, HashMap, HashSet};
use std::convert::Infallible;
use std::future::Future;
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr};
use std::pin::Pin;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex as StdMutex, RwLock as StdRwLock};
use std::task::{Context as TaskContext, Poll};
use std::time::Duration;

use anyhow::{bail, ensure, Context, Result};
use http_body_util::{combinators::BoxBody, BodyExt, Empty, Full};
use hyper::body::{Body as HttpBody, Bytes, Frame, Incoming, SizeHint};
use hyper::header::{HeaderValue, CONNECTION, HOST};
use hyper::service::service_fn;
use hyper::{Method, Request, Response, StatusCode, Uri, Version};
use hyper_util::rt::{TokioIo, TokioTimer};
use ipnet::IpNet;
use serde::Deserialize;
use sha2::{Digest, Sha256};
use tokio::io::{
    copy_bidirectional_with_sizes, AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt, ReadBuf,
};
use tokio::net::{lookup_host, TcpListener, TcpStream};
use tokio::sync::{watch, OwnedSemaphorePermit, Semaphore};
use tokio::task::{JoinHandle, JoinSet};
use tokio::time::{timeout, timeout_at, Instant};
use tokio_util::sync::CancellationToken;
use tokio_util::task::TaskTracker;

use crate::api::page::PageGateway;
use crate::api::proxy::ProxyGatewayBinding;
use crate::api::ssh::{ssh_gateway_handle, SshGatewayHandle};
use crate::page::{PageConnector, TargetProtocol};

const OPEN_TIMEOUT: Duration = Duration::from_secs(15);
const HEADER_TIMEOUT: Duration = Duration::from_secs(15);
const RESPONSE_TIMEOUT: Duration = Duration::from_secs(60);
const UPSTREAM_DNS_PROBE_TIMEOUT: Duration = Duration::from_secs(2);
const UPSTREAM_CONNECT_MAX_HEADER: usize = 16 * 1024;
const DNS_TTL: Duration = Duration::from_secs(30);
const DNS_NEGATIVE_TTL: Duration = Duration::from_secs(5);
const DNS_CACHE_LIMIT: usize = 256;
const HAPPY_EYEBALLS_DELAY: Duration = Duration::from_millis(250);
const HTTP_POOL_IDLE_TTL: Duration = Duration::from_secs(30);
const HTTP_POOL_MAX_PER_HOST: usize = 8;
const HTTP_POOL_MAX_TOTAL: usize = 64;
const TUNNEL_BUFFER: usize = 64 * 1024;
pub(crate) const ACCEPT_RETRY_DELAY: Duration = Duration::from_millis(50);
const HTTP: u8 = 1;
const HTTPS: u8 = 2;
const SOCKS: u8 = 4;
const ADAPTER_ROUTE_HEADER: &str = "x-pagashell-adapter-route";

fn interleave_addresses(addresses: &[SocketAddr]) -> Vec<SocketAddr> {
    let mut v6 = addresses.iter().copied().filter(SocketAddr::is_ipv6);
    let mut v4 = addresses.iter().copied().filter(SocketAddr::is_ipv4);
    let mut ordered = Vec::with_capacity(addresses.len());
    let mut prefer_v6 = addresses.first().is_some_and(SocketAddr::is_ipv6);
    while ordered.len() < addresses.len() {
        let next = if prefer_v6 {
            v6.next().or_else(|| v4.next())
        } else {
            v4.next().or_else(|| v6.next())
        };
        if let Some(addr) = next {
            ordered.push(addr);
        }
        prefer_v6 = !prefer_v6;
    }
    ordered
}

pub(crate) async fn connect_happy_eyeballs(addresses: &[SocketAddr]) -> std::io::Result<TcpStream> {
    match addresses {
        [] => Err(std::io::Error::new(
            std::io::ErrorKind::InvalidInput,
            "no target addresses",
        )),
        [single] => TcpStream::connect(*single).await,
        many => {
            let ordered = interleave_addresses(many);
            let mut next = ordered.into_iter();
            let mut attempts = JoinSet::new();
            let mut last_error = None;
            if let Some(addr) = next.next() {
                attempts.spawn(TcpStream::connect(addr));
            }
            loop {
                if let Some(addr) = next.next() {
                    let delay = tokio::time::sleep(HAPPY_EYEBALLS_DELAY);
                    tokio::pin!(delay);
                    loop {
                        tokio::select! {
                            biased;
                            joined = attempts.join_next(), if !attempts.is_empty() => {
                                match joined {
                                    Some(Ok(Ok(stream))) => return Ok(stream),
                                    Some(Ok(Err(err))) => {
                                        last_error = Some(err);
                                        if attempts.is_empty() {
                                            break;
                                        }
                                    }
                                    Some(Err(_)) => {
                                        if attempts.is_empty() {
                                            break;
                                        }
                                    }
                                    None => break,
                                }
                            }
                            _ = &mut delay => break,
                        }
                    }
                    attempts.spawn(TcpStream::connect(addr));
                } else {
                    match attempts.join_next().await {
                        Some(Ok(Ok(stream))) => return Ok(stream),
                        Some(Ok(Err(err))) => last_error = Some(err),
                        Some(Err(_)) => {}
                        None => {
                            return Err(last_error.unwrap_or_else(|| {
                                std::io::Error::new(
                                    std::io::ErrorKind::NotConnected,
                                    "all target addresses failed",
                                )
                            }));
                        }
                    }
                }
            }
        }
    }
}

pub(crate) fn is_transient_accept_error(error: &std::io::Error) -> bool {
    use std::io::ErrorKind::*;
    if matches!(
        error.kind(),
        ConnectionRefused
            | ConnectionAborted
            | ConnectionReset
            | Interrupted
            | WouldBlock
            | TimedOut
    ) {
        return true;
    }
    match error.raw_os_error() {
        #[cfg(any(target_os = "macos", target_os = "ios", target_os = "freebsd"))]
        Some(12 | 23 | 24 | 53 | 54 | 55) => true,
        #[cfg(target_os = "linux")]
        Some(12 | 23 | 24 | 103 | 104 | 105) => true,
        #[cfg(target_os = "windows")]
        Some(10024 | 10053 | 10054 | 10055) => true,
        _ => false,
    }
}

#[derive(Clone, Copy, Default, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
enum Mode {
    #[serde(alias = "direct")]
    Rule,
    #[default]
    Global,
}

#[derive(Clone, Copy, Deserialize)]
#[serde(rename_all = "camelCase")]
enum RuleType {
    Ip,
    DomainExact,
    DomainPrefix,
    DomainSuffix,
}

#[derive(Clone, Deserialize)]
#[serde(deny_unknown_fields)]
struct RuleSpec {
    #[serde(rename = "type")]
    kind: RuleType,
    value: String,
}

#[derive(Clone, Copy, Deserialize, PartialEq, Eq, Debug)]
#[serde(rename_all = "camelCase")]
enum UpstreamProtocol {
    Http,
    Socks5,
}

#[derive(Clone, Deserialize, PartialEq, Eq, Debug)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct UpstreamEndpoint {
    protocol: UpstreamProtocol,
    host: String,
    port: u16,
}

#[derive(Clone, Default, Deserialize, PartialEq, Eq, Debug)]
#[serde(default, rename_all = "camelCase", deny_unknown_fields)]
struct UpstreamConfig {
    http: Option<UpstreamEndpoint>,
    https: Option<UpstreamEndpoint>,
    socks5: Option<UpstreamEndpoint>,
    bypass: Vec<String>,
    exclude_simple_hostnames: bool,
}

#[derive(Clone, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct GatewayRouteSpec {
    id: String,
    #[serde(default)]
    rules: Vec<RuleSpec>,
}

#[derive(Clone, Deserialize)]
#[serde(default, rename_all = "camelCase", deny_unknown_fields)]
struct Config {
    mode: Mode,
    http_enabled: bool,
    http_port: u16,
    https_enabled: bool,
    https_port: u16,
    socks5_enabled: bool,
    socks5_port: u16,
    rules: Vec<RuleSpec>,
    global_gateway_id: Option<String>,
    gateways: Vec<GatewayRouteSpec>,
    upstream: Option<UpstreamConfig>,
    tun_active: bool,
    tun_control_addresses: HashMap<String, Vec<IpAddr>>,
    tun_local_addresses: HashSet<IpAddr>,
}

impl Default for Config {
    fn default() -> Self {
        Self {
            mode: Mode::Global,
            http_enabled: true,
            http_port: 18080,
            https_enabled: true,
            https_port: 18080,
            socks5_enabled: false,
            socks5_port: 1080,
            rules: Vec::new(),
            global_gateway_id: None,
            gateways: Vec::new(),
            upstream: None,
            tun_active: false,
            tun_control_addresses: HashMap::new(),
            tun_local_addresses: HashSet::new(),
        }
    }
}

fn normalize_host(host: &str) -> String {
    let trimmed = host.trim();
    let unbracketed = trimmed
        .strip_prefix('[')
        .and_then(|s| s.strip_suffix(']'))
        .unwrap_or(trimmed);
    unbracketed.trim_end_matches('.').to_ascii_lowercase()
}

fn is_loopback_host(host: &str) -> bool {
    let normalized = normalize_host(host);
    if normalized == "localhost" || normalized.ends_with(".localhost") {
        return true;
    }
    normalized
        .parse::<IpAddr>()
        .is_ok_and(|ip| ip.is_loopback())
}

fn wildcard_match(pattern: &str, text: &str) -> bool {
    let p = pattern.as_bytes();
    let t = text.as_bytes();
    let (mut pi, mut ti) = (0usize, 0usize);
    let mut star = None;
    let mut match_ti = 0usize;
    while ti < t.len() {
        if pi < p.len() && p[pi] == t[ti] {
            pi += 1;
            ti += 1;
        } else if pi < p.len() && p[pi] == b'*' {
            star = Some(pi);
            pi += 1;
            match_ti = ti;
        } else if let Some(star_pos) = star {
            pi = star_pos + 1;
            match_ti += 1;
            ti = match_ti;
        } else {
            return false;
        }
    }
    while pi < p.len() && p[pi] == b'*' {
        pi += 1;
    }
    pi == p.len()
}

fn parse_ip_or_shorthand_cidr(text: &str) -> Option<IpNet> {
    if let Ok(net) = text.parse::<IpNet>() {
        return Some(net.trunc());
    }
    if let Ok(ip) = text.parse::<IpAddr>() {
        return Some(IpNet::from(ip));
    }
    let (addr_part, prefix_part) = text.split_once('/')?;
    let prefix = prefix_part.parse::<u8>().ok()?;
    if prefix > 32 {
        return None;
    }
    let parts: Vec<&str> = addr_part.split('.').collect();
    if parts.is_empty() || parts.len() > 4 {
        return None;
    }
    let mut octets = [0u8; 4];
    for (idx, part) in parts.iter().enumerate() {
        octets[idx] = part.parse::<u8>().ok()?;
    }
    let ip = IpAddr::V4(Ipv4Addr::from(octets));
    IpNet::new(ip, prefix).ok().map(|net| net.trunc())
}

struct BypassPattern {
    host: String,
    port: Option<u16>,
    is_ip: bool,
}

#[derive(Default)]
struct UpstreamBypass {
    networks: Vec<IpNet>,
    patterns: Vec<BypassPattern>,
    exclude_simple_hostnames: bool,
}

impl UpstreamBypass {
    fn parse(entries: &[String], exclude_simple_hostnames: bool) -> Self {
        let mut bypass = Self {
            exclude_simple_hostnames,
            ..Self::default()
        };
        for raw in entries {
            let trimmed = raw.trim().to_ascii_lowercase();
            if trimmed.is_empty() || trimmed == "<-loopback>" {
                continue;
            }
            if trimmed == "<local>" {
                bypass.exclude_simple_hostnames = true;
                continue;
            }
            if let Some(net) = parse_ip_or_shorthand_cidr(&trimmed) {
                bypass.networks.push(net);
                continue;
            }
            let (host_part, port) = if let Some(rest) = trimmed.strip_prefix('[') {
                if let Some((ip, after)) = rest.split_once(']') {
                    let port = after.strip_prefix(':').and_then(|p| p.parse::<u16>().ok());
                    (ip.to_owned(), port)
                } else {
                    (trimmed, None)
                }
            } else if trimmed.matches(':').count() == 1 {
                if let Some((host, p)) = trimmed.split_once(':') {
                    if let Ok(parsed_port) = p.parse::<u16>() {
                        (host.to_owned(), Some(parsed_port))
                    } else {
                        (trimmed, None)
                    }
                } else {
                    (trimmed, None)
                }
            } else {
                (trimmed, None)
            };
            let host = host_part.trim_end_matches('.').to_owned();
            if host.is_empty() {
                continue;
            }
            let is_ip = host.parse::<IpAddr>().is_ok();
            if is_ip && port.is_none() {
                if let Ok(ip) = host.parse::<IpAddr>() {
                    bypass.networks.push(IpNet::from(ip));
                    continue;
                }
            }
            bypass.patterns.push(BypassPattern { host, port, is_ip });
        }
        bypass
    }

    fn matches(&self, normalized_host: &str, port: u16) -> bool {
        let target_ip = normalized_host.parse::<IpAddr>().ok();
        if self.exclude_simple_hostnames && target_ip.is_none() && !normalized_host.contains('.') {
            return true;
        }
        if let Some(ip) = target_ip {
            if self.networks.iter().any(|net| net.contains(&ip)) {
                return true;
            }
        }
        for rule in &self.patterns {
            if rule.port.is_some_and(|p| p != port) {
                continue;
            }
            if rule.host == "*" {
                return true;
            }
            if rule.host.contains('*') {
                if wildcard_match(&rule.host, normalized_host) {
                    return true;
                }
                if let Some(suffix) = rule.host.strip_prefix("*.") {
                    if !suffix.contains('*') && normalized_host == suffix {
                        return true;
                    }
                }
                continue;
            }
            if let Some(suffix) = rule.host.strip_prefix('.') {
                if normalized_host == suffix
                    || normalized_host
                        .strip_suffix(suffix)
                        .is_some_and(|prefix| prefix.ends_with('.'))
                {
                    return true;
                }
                continue;
            }
            if normalized_host == rule.host {
                return true;
            }
            if target_ip.is_none()
                && !rule.is_ip
                && normalized_host
                    .strip_suffix(rule.host.as_str())
                    .is_some_and(|prefix| prefix.ends_with('.'))
            {
                return true;
            }
        }
        false
    }
}

struct UpstreamRouter {
    http: Option<UpstreamEndpoint>,
    https: Option<UpstreamEndpoint>,
    socks5: Option<UpstreamEndpoint>,
    bypass: UpstreamBypass,
}

impl UpstreamRouter {
    fn validate_endpoint(
        endpoint: UpstreamEndpoint,
        local_ports: &HashSet<u16>,
    ) -> Result<UpstreamEndpoint> {
        let host = normalize_host(&endpoint.host);
        ensure!(
            !host.is_empty()
                && host.len() <= 253
                && endpoint.port > 0
                && !host
                    .bytes()
                    .any(|b| b.is_ascii_whitespace() || b.is_ascii_control())
                && !host.contains('@')
                && !host.contains('/'),
            "上游系统代理配置无效"
        );
        if is_loopback_host(&host) && local_ports.contains(&endpoint.port) {
            bail!("已有系统代理端口与当前动态代理冲突，请修改监听端口后重试");
        }
        Ok(UpstreamEndpoint {
            protocol: endpoint.protocol,
            host,
            port: endpoint.port,
        })
    }

    fn parse(spec: Option<UpstreamConfig>, local_ports: &HashSet<u16>) -> Result<Option<Self>> {
        let Some(spec) = spec else {
            return Ok(None);
        };
        let http = spec
            .http
            .map(|ep| Self::validate_endpoint(ep, local_ports))
            .transpose()?;
        let https = spec
            .https
            .map(|ep| Self::validate_endpoint(ep, local_ports))
            .transpose()?;
        let socks5 = spec
            .socks5
            .map(|ep| Self::validate_endpoint(ep, local_ports))
            .transpose()?;
        if http.is_none() && https.is_none() && socks5.is_none() {
            return Ok(None);
        }
        let bypass = UpstreamBypass::parse(&spec.bypass, spec.exclude_simple_hostnames);
        Ok(Some(Self {
            http,
            https,
            socks5,
            bypass,
        }))
    }

    fn endpoint_for(&self, kind: TrafficKind) -> Option<&UpstreamEndpoint> {
        match kind {
            TrafficKind::Http => self.http.as_ref().or(self.socks5.as_ref()),
            TrafficKind::Https => self
                .https
                .as_ref()
                .or(self.http.as_ref())
                .or(self.socks5.as_ref()),
            TrafficKind::Socks5 => self
                .socks5
                .as_ref()
                .or(self.https.as_ref())
                .or(self.http.as_ref()),
        }
    }

    fn matches_own_endpoint(&self, normalized_host: &str, port: u16) -> bool {
        [&self.http, &self.https, &self.socks5]
            .into_iter()
            .flatten()
            .any(|ep| ep.port == port && ep.host == normalized_host)
    }

    fn is_bypassed(&self, normalized_host: &str, port: u16) -> bool {
        is_loopback_host(normalized_host)
            || self.matches_own_endpoint(normalized_host, port)
            || self.bypass.matches(normalized_host, port)
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum TrafficKind {
    Http,
    Https,
    Socks5,
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum ConnectPolicy {
    Normal,
    SelectExit,
    GatewayOnly(TargetProtocol),
}

enum Rule {
    Ip(IpNet),
    Domain(RuleType, String),
}

impl Rule {
    fn parse(spec: RuleSpec) -> Result<Self> {
        let value = spec.value.trim().to_ascii_lowercase();
        if matches!(spec.kind, RuleType::Ip) {
            let net = if value.contains('/') {
                value.parse::<IpNet>()?
            } else {
                value.parse::<IpAddr>()?.into()
            };
            return Ok(Self::Ip(net));
        }
        ensure!(
            !value.is_empty() && value.len() <= 253 && value.parse::<IpAddr>().is_err(),
            "请填写域名，不包含协议、端口或通配符"
        );
        ensure!(
            value.trim_end_matches('.').split('.').all(|label| {
                !label.is_empty()
                    && label
                        .bytes()
                        .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
            }),
            "请填写域名，不包含协议、端口或通配符"
        );
        let value = if matches!(spec.kind, RuleType::DomainPrefix) {
            value
        } else {
            value.trim_end_matches('.').to_owned()
        };
        Ok(Self::Domain(spec.kind, value))
    }
}

#[derive(Default)]
struct RuleIndex {
    exact: HashSet<String>,
    suffix: HashSet<String>,
    prefix: HashSet<String>,
    prefix_lengths: Vec<usize>,
    networks: HashSet<IpNet>,
    v4_prefixes: Vec<u8>,
    v6_prefixes: Vec<u8>,
}

impl FromIterator<Rule> for RuleIndex {
    fn from_iter<T: IntoIterator<Item = Rule>>(rules: T) -> Self {
        let mut index = Self::default();
        let mut v4 = [false; 33];
        let mut v6 = [false; 129];
        for rule in rules {
            match rule {
                Rule::Ip(net) => {
                    index.networks.insert(net.trunc());
                    match net {
                        IpNet::V4(_) => v4[usize::from(net.prefix_len())] = true,
                        IpNet::V6(_) => v6[usize::from(net.prefix_len())] = true,
                    }
                }
                Rule::Domain(RuleType::DomainExact, name) => {
                    index.exact.insert(name);
                }
                Rule::Domain(RuleType::DomainPrefix, name) => {
                    index.prefix.insert(name);
                }
                Rule::Domain(RuleType::DomainSuffix, name) => {
                    index.suffix.insert(name);
                }
                Rule::Domain(RuleType::Ip, _) => unreachable!("IP rules parse as networks"),
            }
        }
        index.prefix_lengths = index.prefix.iter().map(String::len).collect();
        index.prefix_lengths.sort_unstable();
        index.prefix_lengths.dedup();
        index.v4_prefixes = v4
            .iter()
            .enumerate()
            .filter_map(|(n, present)| present.then_some(n as u8))
            .collect();
        index.v6_prefixes = v6
            .iter()
            .enumerate()
            .filter_map(|(n, present)| present.then_some(n as u8))
            .collect();
        index
    }
}

impl RuleIndex {
    fn domain_matches(&self, host: &str) -> bool {
        self.exact.contains(host)
            || self.suffix.contains(host)
            || (!self.suffix.is_empty()
                && host
                    .match_indices('.')
                    .any(|(at, _)| self.suffix.contains(&host[at + 1..])))
            || self
                .prefix_lengths
                .iter()
                .take_while(|&&len| len <= host.len())
                .filter_map(|&len| host.get(..len))
                .any(|prefix| self.prefix.contains(prefix))
    }

    fn ip_matches(&self, ip: IpAddr) -> bool {
        let prefixes = if ip.is_ipv4() {
            &self.v4_prefixes
        } else {
            &self.v6_prefixes
        };
        prefixes.iter().any(|&len| {
            self.networks
                .contains(&IpNet::new(ip, len).expect("same address family").trunc())
        })
    }
}

trait ProxyIo: AsyncRead + AsyncWrite + Unpin + Send {}
impl<T: AsyncRead + AsyncWrite + Unpin + Send> ProxyIo for T {}
type Stream = Box<dyn ProxyIo>;

#[derive(Default)]
struct Traffic {
    sent: AtomicU64,
    received: AtomicU64,
}

// Meter the target stream after dialing or tunnelling through the gateway.
// This includes HTTP framing, but excludes proxy negotiation and gateway overhead.
struct MeteredStream {
    io: Stream,
    traffic: Arc<Traffic>,
    gateway_traffic: Option<Arc<Traffic>>,
}

impl AsyncRead for MeteredStream {
    fn poll_read(
        mut self: Pin<&mut Self>,
        cx: &mut TaskContext<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<std::io::Result<()>> {
        let before = buf.filled().len();
        let result = Pin::new(&mut self.io).poll_read(cx, buf);
        if matches!(result, Poll::Ready(Ok(()))) {
            let delta = (buf.filled().len() - before) as u64;
            self.traffic.received.fetch_add(delta, Ordering::Relaxed);
            if let Some(gateway) = &self.gateway_traffic {
                gateway.received.fetch_add(delta, Ordering::Relaxed);
            }
        }
        result
    }
}

impl AsyncWrite for MeteredStream {
    fn poll_write(
        mut self: Pin<&mut Self>,
        cx: &mut TaskContext<'_>,
        buf: &[u8],
    ) -> Poll<std::io::Result<usize>> {
        let result = Pin::new(&mut self.io).poll_write(cx, buf);
        if let Poll::Ready(Ok(written)) = result {
            let delta = written as u64;
            self.traffic.sent.fetch_add(delta, Ordering::Relaxed);
            if let Some(gateway) = &self.gateway_traffic {
                gateway.sent.fetch_add(delta, Ordering::Relaxed);
            }
        }
        result
    }

    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut TaskContext<'_>) -> Poll<std::io::Result<()>> {
        Pin::new(&mut self.io).poll_flush(cx)
    }

    fn poll_shutdown(
        mut self: Pin<&mut Self>,
        cx: &mut TaskContext<'_>,
    ) -> Poll<std::io::Result<()>> {
        Pin::new(&mut self.io).poll_shutdown(cx)
    }
}

struct PrefixedStream {
    prefix: Vec<u8>,
    pos: usize,
    io: TcpStream,
}

impl AsyncRead for PrefixedStream {
    fn poll_read(
        mut self: Pin<&mut Self>,
        cx: &mut TaskContext<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<std::io::Result<()>> {
        if self.pos < self.prefix.len() {
            let remaining = &self.prefix[self.pos..];
            let count = remaining.len().min(buf.remaining());
            buf.put_slice(&remaining[..count]);
            self.pos += count;
            if self.pos == self.prefix.len() {
                self.prefix = Vec::new();
                self.pos = 0;
            }
            return Poll::Ready(Ok(()));
        }
        Pin::new(&mut self.io).poll_read(cx, buf)
    }
}

impl AsyncWrite for PrefixedStream {
    fn poll_write(
        mut self: Pin<&mut Self>,
        cx: &mut TaskContext<'_>,
        buf: &[u8],
    ) -> Poll<std::io::Result<usize>> {
        Pin::new(&mut self.io).poll_write(cx, buf)
    }

    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut TaskContext<'_>) -> Poll<std::io::Result<()>> {
        Pin::new(&mut self.io).poll_flush(cx)
    }

    fn poll_shutdown(
        mut self: Pin<&mut Self>,
        cx: &mut TaskContext<'_>,
    ) -> Poll<std::io::Result<()>> {
        Pin::new(&mut self.io).poll_shutdown(cx)
    }
}

fn format_authority(host: &str, port: u16) -> String {
    if host.contains(':') {
        format!("[{host}]:{port}")
    } else {
        format!("{host}:{port}")
    }
}

async fn connect_upstream_tcp(endpoint: &UpstreamEndpoint, dns: &DnsCache) -> Result<TcpStream> {
    let stream = if let Ok(ip) = endpoint.host.parse::<IpAddr>() {
        TcpStream::connect(SocketAddr::new(ip, endpoint.port)).await?
    } else {
        let addresses = dns.resolve(&endpoint.host, endpoint.port).await?;
        connect_happy_eyeballs(&addresses).await?
    };
    stream.set_nodelay(true)?;
    Ok(stream)
}

async fn connect_http_tunnel(
    endpoint: &UpstreamEndpoint,
    target_host: &str,
    target_port: u16,
    dns: &DnsCache,
) -> Result<Stream> {
    let mut stream = connect_upstream_tcp(endpoint, dns)
        .await
        .context("无法连接上游系统代理")?;
    let authority = format_authority(target_host, target_port);
    let request = format!(
        "CONNECT {authority} HTTP/1.1\r\nHost: {authority}\r\nProxy-Connection: keep-alive\r\n\r\n"
    );
    stream.write_all(request.as_bytes()).await?;
    let mut buf = Vec::with_capacity(512);
    let mut chunk = [0u8; 1024];
    let header_end = loop {
        let n = stream.read(&mut chunk).await?;
        ensure!(n > 0, "上游代理连接意外关闭");
        buf.extend_from_slice(&chunk[..n]);
        if let Some(pos) = buf.windows(4).position(|w| w == b"\r\n\r\n") {
            break pos + 4;
        }
        ensure!(
            buf.len() <= UPSTREAM_CONNECT_MAX_HEADER,
            "上游代理响应头过大"
        );
    };
    let status_line_end = buf[..header_end]
        .windows(2)
        .position(|w| w == b"\r\n")
        .context("上游代理响应无效")?;
    let status_line = std::str::from_utf8(&buf[..status_line_end]).context("上游代理响应无效")?;
    let mut parts = status_line.split_whitespace();
    let version = parts.next().context("上游代理响应无效")?;
    let status: u16 = parts
        .next()
        .context("上游代理响应无效")?
        .parse()
        .context("上游代理响应无效")?;
    ensure!(
        version.starts_with("HTTP/1.") && (200..300).contains(&status),
        "上游代理拒绝建立隧道 ({status})"
    );
    if header_end < buf.len() {
        Ok(Box::new(PrefixedStream {
            prefix: buf.split_off(header_end),
            pos: 0,
            io: stream,
        }))
    } else {
        Ok(Box::new(stream))
    }
}

async fn connect_socks5_tunnel(
    endpoint: &UpstreamEndpoint,
    target_host: &str,
    target_port: u16,
    dns: &DnsCache,
) -> Result<Stream> {
    let mut stream = connect_upstream_tcp(endpoint, dns)
        .await
        .context("无法连接上游系统代理")?;
    stream.write_all(&[5, 1, 0]).await?;
    let mut method_reply = [0u8; 2];
    stream.read_exact(&mut method_reply).await?;
    ensure!(
        method_reply[0] == 5 && method_reply[1] == 0,
        "上游 SOCKS5 代理需要认证或握手失败"
    );
    let mut request = Vec::with_capacity(target_host.len() + 10);
    request.extend_from_slice(&[5, 1, 0]);
    if let Ok(ipv4) = target_host.parse::<Ipv4Addr>() {
        request.push(1);
        request.extend_from_slice(&ipv4.octets());
    } else if let Ok(ipv6) = target_host.parse::<Ipv6Addr>() {
        request.push(4);
        request.extend_from_slice(&ipv6.octets());
    } else {
        let host_bytes = target_host.as_bytes();
        ensure!(
            !host_bytes.is_empty() && host_bytes.len() <= 255,
            "无效的代理目标域名"
        );
        request.push(3);
        request.push(host_bytes.len() as u8);
        request.extend_from_slice(host_bytes);
    }
    request.extend_from_slice(&target_port.to_be_bytes());
    stream.write_all(&request).await?;
    let mut header = [0u8; 4];
    stream.read_exact(&mut header).await?;
    ensure!(
        header[0] == 5 && header[1] == 0,
        "上游 SOCKS5 代理连接目标失败"
    );
    match header[3] {
        1 => {
            let mut addr = [0u8; 4];
            stream.read_exact(&mut addr).await?;
        }
        4 => {
            let mut addr = [0u8; 16];
            stream.read_exact(&mut addr).await?;
        }
        3 => {
            let len = stream.read_u8().await? as usize;
            let mut domain = vec![0u8; len];
            stream.read_exact(&mut domain).await?;
        }
        _ => bail!("上游 SOCKS5 代理返回了不支持的地址类型"),
    }
    let mut bound_port = [0u8; 2];
    stream.read_exact(&mut bound_port).await?;
    Ok(Box::new(stream))
}

async fn connect_via_upstream(
    endpoint: &UpstreamEndpoint,
    target_host: &str,
    target_port: u16,
    dns: &DnsCache,
) -> Result<Stream> {
    match endpoint.protocol {
        UpstreamProtocol::Http => {
            connect_http_tunnel(endpoint, target_host, target_port, dns).await
        }
        UpstreamProtocol::Socks5 => {
            connect_socks5_tunnel(endpoint, target_host, target_port, dns).await
        }
    }
}

const DEFAULT_GATEWAY_ID: &str = "default";

#[derive(Clone, PartialEq, Eq)]
enum GatewayIdentity {
    Ssh(u32),
    Page {
        server_host: String,
        server_port: u16,
        client_id: String,
        token_sha256: [u8; 32],
        server_fingerprint: String,
        pinned: Option<Vec<IpAddr>>,
    },
    #[cfg(test)]
    TestStatic,
}

enum Gateway {
    Ssh(SshGatewayHandle),
    Page(PageConnector),
}

struct GatewayRuntime {
    gateway: Arc<Gateway>,
    cancel: CancellationToken,
    traffic: Arc<Traffic>,
    identity: GatewayIdentity,
}

enum GatewayBindingState {
    Connected(Arc<GatewayRuntime>),
    Unavailable,
}

struct GatewayEntry {
    id: String,
    rules: RuleIndex,
    state: GatewayBindingState,
}

enum Route {
    Gateway(String),
    Direct,
    Resolved(Arc<[SocketAddr]>),
    Upstream(UpstreamEndpoint),
}

enum HttpPlan {
    HttpUpstream(UpstreamEndpoint),
    Origin(Route),
}

struct RoutingTable {
    mode: Mode,
    global_gateway_id: Option<String>,
    gateways: Vec<GatewayEntry>,
    upstream: Option<UpstreamRouter>,
    tun_active: bool,
    tun_local_addresses: HashSet<IpAddr>,
    version: u64,
}

impl RoutingTable {
    fn matching_gateway(&self, normalized: &str, ip: Option<IpAddr>) -> Option<String> {
        if self.mode == Mode::Global {
            return Some(self.global_target_id().unwrap_or_default());
        }
        self.gateways
            .iter()
            .find(|g| match ip {
                Some(ip) => g.rules.ip_matches(ip),
                None => g.rules.domain_matches(normalized),
            })
            .map(|g| g.id.clone())
    }

    fn has_ip_rules(&self) -> bool {
        self.gateways.iter().any(|g| !g.rules.networks.is_empty())
    }

    #[cfg(test)]
    fn domain_matches_any(&self, host: &str) -> bool {
        self.gateways.iter().any(|g| g.rules.domain_matches(host))
    }

    fn find_gateway(&self, id: &str) -> Option<&GatewayEntry> {
        self.gateways.iter().find(|g| g.id == id)
    }

    fn global_target_id(&self) -> Option<String> {
        if let Some(id) = &self.global_gateway_id {
            return Some(id.clone());
        }
        if self.gateways.len() == 1 {
            return Some(self.gateways[0].id.clone());
        }
        None
    }
}

struct DnsEntry {
    result: std::result::Result<Arc<[IpAddr]>, String>,
    expires: Instant,
    last_used: u64,
}

type DnsWatch = watch::Receiver<Option<std::result::Result<Arc<[IpAddr]>, String>>>;

#[derive(Default)]
struct DnsCacheState {
    entries: HashMap<String, DnsEntry>,
    in_flight: HashMap<String, DnsWatch>,
    tick: u64,
}

#[derive(Default)]
struct DnsCache {
    state: StdMutex<DnsCacheState>,
    pinned: StdRwLock<HashMap<String, Vec<IpAddr>>>,
}

struct DnsInFlightGuard<'a> {
    cache: &'a DnsCache,
    key: String,
}

impl Drop for DnsInFlightGuard<'_> {
    fn drop(&mut self) {
        self.cache.state.lock().unwrap().in_flight.remove(&self.key);
    }
}

fn with_port(ips: &[IpAddr], port: u16) -> Arc<[SocketAddr]> {
    ips.iter()
        .copied()
        .map(|ip| SocketAddr::new(ip, port))
        .collect()
}

impl DnsCache {
    fn set_pinned(&self, pinned: HashMap<String, Vec<IpAddr>>) {
        *self.pinned.write().unwrap() = pinned;
        self.state
            .lock()
            .unwrap()
            .entries
            .retain(|_, entry| entry.result.is_ok());
    }

    fn has_pinned(&self) -> bool {
        !self.pinned.read().unwrap().is_empty()
    }

    fn get_pinned(&self, key: &str) -> Option<Vec<IpAddr>> {
        self.pinned.read().unwrap().get(key).cloned()
    }

    fn put(
        &self,
        key: String,
        result: std::result::Result<Arc<[IpAddr]>, String>,
        expires: Instant,
    ) {
        let mut state = self.state.lock().unwrap();
        let now = Instant::now();
        state.entries.retain(|_, entry| entry.expires > now);
        if state.entries.len() >= DNS_CACHE_LIMIT && !state.entries.contains_key(&key) {
            if let Some(oldest) = state
                .entries
                .iter()
                .min_by_key(|(_, entry)| entry.last_used)
                .map(|(k, _)| k.clone())
            {
                state.entries.remove(&oldest);
            }
        }
        state.tick += 1;
        let last_used = state.tick;
        state.entries.insert(
            key,
            DnsEntry {
                result,
                expires,
                last_used,
            },
        );
    }

    async fn resolve(&self, host: &str, port: u16) -> Result<Arc<[SocketAddr]>> {
        let key = host.trim_end_matches('.').to_ascii_lowercase();
        if let Some(addresses) = self.get_pinned(&key) {
            return Ok(with_port(&addresses, port));
        }
        loop {
            let action = {
                let mut guard = self.state.lock().unwrap();
                let state = &mut *guard;
                let now = Instant::now();
                if let Some(entry) = state.entries.get_mut(&key) {
                    if entry.expires > now {
                        state.tick += 1;
                        entry.last_used = state.tick;
                        return match &entry.result {
                            Ok(ips) => Ok(with_port(ips, port)),
                            Err(message) => Err(anyhow::Error::msg(message.clone())),
                        };
                    }
                    state.entries.remove(&key);
                }
                if let Some(existing) = state.in_flight.get(&key) {
                    Err(existing.clone())
                } else {
                    let (tx, rx) = watch::channel(None);
                    state.in_flight.insert(key.clone(), rx);
                    Ok(tx)
                }
            };
            match action {
                Err(mut rx) => loop {
                    if let Some(result) = rx.borrow_and_update().clone() {
                        return result
                            .map(|ips| with_port(&ips, port))
                            .map_err(anyhow::Error::msg);
                    }
                    if rx.changed().await.is_err() {
                        break;
                    }
                },
                Ok(tx) => {
                    let _guard = DnsInFlightGuard {
                        cache: self,
                        key: key.clone(),
                    };
                    let lookup = lookup_host((host, port))
                        .await
                        .context("无法解析代理目标地址")
                        .and_then(|iter| {
                            let mut unique = Vec::new();
                            for addr in iter {
                                if !unique.contains(&addr.ip()) {
                                    unique.push(addr.ip());
                                }
                            }
                            ensure!(!unique.is_empty(), "无法解析代理目标地址");
                            Ok(Arc::<[IpAddr]>::from(unique))
                        });
                    match lookup {
                        Ok(ips) => {
                            self.put(key, Ok(ips.clone()), Instant::now() + DNS_TTL);
                            let _ = tx.send(Some(Ok(ips.clone())));
                            return Ok(with_port(&ips, port));
                        }
                        Err(error) => {
                            let message = error.to_string();
                            self.put(key, Err(message.clone()), Instant::now() + DNS_NEGATIVE_TTL);
                            let _ = tx.send(Some(Err(message)));
                            return Err(error);
                        }
                    }
                }
            }
        }
    }
}

type HttpPoolKey = (String, u16, u64, bool, Option<String>);

struct DialedStream {
    io: Stream,
    cancel: Option<CancellationToken>,
}

struct PooledHttp {
    sender: hyper::client::conn::http1::SendRequest<Incoming>,
    last_used: Instant,
}

#[derive(Default)]
struct HttpPool {
    idle: StdMutex<HashMap<HttpPoolKey, Vec<PooledHttp>>>,
}

impl HttpPool {
    fn prune_locked(map: &mut HashMap<HttpPoolKey, Vec<PooledHttp>>, now: Instant) {
        map.retain(|_, entries| {
            entries.retain(|entry| {
                !entry.sender.is_closed()
                    && now.saturating_duration_since(entry.last_used) < HTTP_POOL_IDLE_TTL
            });
            !entries.is_empty()
        });
    }

    fn take(&self, key: &HttpPoolKey) -> Option<hyper::client::conn::http1::SendRequest<Incoming>> {
        let mut map = self.idle.lock().unwrap();
        let now = Instant::now();
        let entries = map.get_mut(key)?;
        while let Some(entry) = entries.pop() {
            if !entry.sender.is_closed()
                && now.saturating_duration_since(entry.last_used) < HTTP_POOL_IDLE_TTL
            {
                if entries.is_empty() {
                    map.remove(key);
                }
                return Some(entry.sender);
            }
        }
        map.remove(key);
        None
    }

    fn put(&self, key: HttpPoolKey, sender: hyper::client::conn::http1::SendRequest<Incoming>) {
        if sender.is_closed() {
            return;
        }
        let mut map = self.idle.lock().unwrap();
        let now = Instant::now();
        Self::prune_locked(&mut map, now);
        let total: usize = map.values().map(Vec::len).sum();
        if total >= HTTP_POOL_MAX_TOTAL {
            if let Some(oldest_key) = map
                .iter()
                .filter_map(|(k, entries)| {
                    entries.first().map(|entry| (k.clone(), entry.last_used))
                })
                .min_by_key(|(_, used)| *used)
                .map(|(k, _)| k)
            {
                if let Some(entries) = map.get_mut(&oldest_key) {
                    entries.remove(0);
                    if entries.is_empty() {
                        map.remove(&oldest_key);
                    }
                }
            }
        }
        let entries = map.entry(key).or_default();
        if entries.len() >= HTTP_POOL_MAX_PER_HOST {
            entries.remove(0);
        }
        entries.push(PooledHttp {
            sender,
            last_used: now,
        });
    }

    fn clear(&self) {
        self.idle.lock().unwrap().clear();
    }
}

pub(crate) struct Router {
    routing: StdRwLock<Arc<RoutingTable>>,
    local_ports: HashSet<u16>,
    traffic: Arc<Traffic>,
    gateway_traffics: StdMutex<HashMap<String, Arc<Traffic>>>,
    dns: DnsCache,
    http_pool: HttpPool,
}

impl Router {
    #[cfg(test)]
    fn new(mode: Mode, rules: impl IntoIterator<Item = Rule>, gateway: Option<Gateway>) -> Self {
        let traffic = Arc::new(Traffic::default());
        let state = match gateway {
            Some(gw) => GatewayBindingState::Connected(Arc::new(GatewayRuntime {
                gateway: Arc::new(gw),
                cancel: CancellationToken::new(),
                traffic: traffic.clone(),
                identity: GatewayIdentity::TestStatic,
            })),
            None => GatewayBindingState::Unavailable,
        };
        let entry = GatewayEntry {
            id: DEFAULT_GATEWAY_ID.to_owned(),
            rules: rules.into_iter().collect(),
            state,
        };
        let mut gateway_traffics = HashMap::new();
        gateway_traffics.insert(DEFAULT_GATEWAY_ID.to_owned(), traffic);
        Self::from_table(
            RoutingTable {
                mode,
                global_gateway_id: Some(DEFAULT_GATEWAY_ID.to_owned()),
                gateways: vec![entry],
                upstream: None,
                tun_active: false,
                tun_local_addresses: HashSet::new(),
                version: 1,
            },
            HashSet::new(),
            gateway_traffics,
        )
    }

    fn from_table(
        table: RoutingTable,
        local_ports: HashSet<u16>,
        gateway_traffics: HashMap<String, Arc<Traffic>>,
    ) -> Self {
        Self {
            routing: StdRwLock::new(Arc::new(table)),
            local_ports,
            traffic: Arc::default(),
            gateway_traffics: StdMutex::new(gateway_traffics),
            dns: DnsCache::default(),
            http_pool: HttpPool::default(),
        }
    }

    fn traffic_for_gateway(&self, id: &str) -> Arc<Traffic> {
        let mut map = self.gateway_traffics.lock().unwrap();
        map.entry(id.to_owned()).or_default().clone()
    }

    fn gateway_traffic_snapshot(&self) -> Vec<(String, u64, u64)> {
        let map = self.gateway_traffics.lock().unwrap();
        let mut entries: Vec<(String, u64, u64)> = map
            .iter()
            .map(|(id, traffic)| {
                (
                    id.clone(),
                    traffic.sent.load(Ordering::Relaxed),
                    traffic.received.load(Ordering::Relaxed),
                )
            })
            .collect();
        entries.sort_by(|a, b| a.0.cmp(&b.0));
        entries
    }

    fn current_routing(&self) -> Arc<RoutingTable> {
        self.routing.read().unwrap().clone()
    }

    fn routing_version(&self) -> u64 {
        self.routing.read().unwrap().version
    }

    fn is_tun_active(&self, routing: &RoutingTable) -> bool {
        routing.tun_active || self.dns.has_pinned()
    }

    fn update_single_routing(
        &self,
        mode: Mode,
        rules: impl IntoIterator<Item = Rule>,
        upstream: Option<UpstreamRouter>,
    ) {
        let index: RuleIndex = rules.into_iter().collect();
        {
            let mut guard = self.routing.write().unwrap();
            let next_version = guard.version.wrapping_add(1).max(1);
            let state = match guard.gateways.first() {
                Some(GatewayEntry {
                    state: GatewayBindingState::Connected(rt),
                    ..
                }) => GatewayBindingState::Connected(rt.clone()),
                _ => GatewayBindingState::Unavailable,
            };
            let gateway_id = guard
                .gateways
                .first()
                .map_or_else(|| DEFAULT_GATEWAY_ID.to_owned(), |g| g.id.clone());
            *guard = Arc::new(RoutingTable {
                mode,
                global_gateway_id: Some(gateway_id.clone()),
                gateways: vec![GatewayEntry {
                    id: gateway_id,
                    rules: index,
                    state,
                }],
                upstream,
                tun_active: guard.tun_active,
                tun_local_addresses: guard.tun_local_addresses.clone(),
                version: next_version,
            });
        }
        self.http_pool.clear();
    }

    fn replace_multi_routing(
        &self,
        mut next_table: RoutingTable,
        tun_control_addresses: HashMap<String, Vec<IpAddr>>,
    ) {
        let mut to_cancel = Vec::new();
        {
            let mut guard = self.routing.write().unwrap();
            let mut previous: HashMap<&str, &Arc<GatewayRuntime>> = HashMap::new();
            for old in &guard.gateways {
                if let GatewayBindingState::Connected(rt) = &old.state {
                    previous.insert(old.id.as_str(), rt);
                }
            }
            let mut reused_ids: HashSet<String> = HashSet::new();
            for entry in &mut next_table.gateways {
                if let GatewayBindingState::Connected(new_rt) = &entry.state {
                    if let Some(old_rt) = previous.get(entry.id.as_str()) {
                        if old_rt.identity == new_rt.identity {
                            entry.state = GatewayBindingState::Connected((*old_rt).clone());
                            reused_ids.insert(entry.id.clone());
                        }
                    }
                }
            }
            for old in &guard.gateways {
                if let GatewayBindingState::Connected(rt) = &old.state {
                    if !reused_ids.contains(&old.id) {
                        to_cancel.push(rt.cancel.clone());
                    }
                }
            }
            next_table.version = guard.version.wrapping_add(1).max(1);
            *guard = Arc::new(next_table);
        }
        self.dns.set_pinned(tun_control_addresses);
        self.http_pool.clear();
        for token in to_cancel {
            token.cancel();
        }
    }

    async fn resolve(&self, host: &str, port: u16) -> Result<Arc<[SocketAddr]>> {
        self.dns.resolve(host, port).await
    }

    #[cfg(test)]
    async fn route(&self, host: &str, port: u16) -> Result<Route> {
        let routing = self.current_routing();
        self.route_with(&routing, host, port, TrafficKind::Https)
            .await
    }

    fn fallback_route(
        routing: &RoutingTable,
        normalized: &str,
        port: u16,
        kind: TrafficKind,
        resolved: Option<Arc<[SocketAddr]>>,
    ) -> Route {
        if let Some(upstream) = &routing.upstream {
            if !upstream.is_bypassed(normalized, port) {
                if let Some(endpoint) = upstream.endpoint_for(kind) {
                    return Route::Upstream(endpoint.clone());
                }
            }
        }
        match resolved {
            Some(addresses) => Route::Resolved(addresses),
            None => Route::Direct,
        }
    }

    async fn route_with(
        &self,
        routing: &RoutingTable,
        host: &str,
        port: u16,
        kind: TrafficKind,
    ) -> Result<Route> {
        let normalized = normalize_host(host);
        let ip = normalized.parse::<IpAddr>().ok();
        if let Some(id) = routing.matching_gateway(&normalized, ip) {
            return Ok(Route::Gateway(id));
        }
        if ip.is_some() {
            return Ok(Self::fallback_route(routing, &normalized, port, kind, None));
        }
        // Only IP rules need DNS before routing. A domain match retains DNS on
        // the gateway; direct access reuses the very addresses we evaluated.
        if !routing.has_ip_rules() {
            return Ok(Self::fallback_route(routing, &normalized, port, kind, None));
        }
        if let Some(upstream) = &routing.upstream {
            if !upstream.is_bypassed(&normalized, port) {
                if let Some(endpoint) = upstream.endpoint_for(kind) {
                    // When chaining to an upstream proxy, local DNS may not be able
                    // to resolve external domains. Probe briefly for gateway IP
                    // matches, and pass the original hostname upstream otherwise.
                    if let Ok(Ok(addresses)) =
                        timeout(UPSTREAM_DNS_PROBE_TIMEOUT, self.resolve(host, port)).await
                    {
                        if let Some(gateway) = routing.gateways.iter().find(|g| {
                            addresses
                                .iter()
                                .any(|address| g.rules.ip_matches(address.ip()))
                        }) {
                            return Ok(Route::Gateway(gateway.id.clone()));
                        }
                    }
                    return Ok(Route::Upstream(endpoint.clone()));
                }
            }
        }
        let addresses = self.resolve(host, port).await?;
        if let Some(gateway) = routing.gateways.iter().find(|g| {
            addresses
                .iter()
                .any(|address| g.rules.ip_matches(address.ip()))
        }) {
            Ok(Route::Gateway(gateway.id.clone()))
        } else {
            Ok(Self::fallback_route(
                routing,
                &normalized,
                port,
                kind,
                Some(addresses),
            ))
        }
    }

    async fn connect(&self, host: &str, port: u16, kind: TrafficKind) -> Result<DialedStream> {
        self.connect_or_use_original_network(host, port, kind, ConnectPolicy::Normal)
            .await?
            .context("代理目标连接失败")
    }

    fn uses_local_upstream(&self, routing: &RoutingTable, endpoint: &UpstreamEndpoint) -> bool {
        // A proxy on this machine can make outbound connections which are
        // themselves captured by the adapter. Don't feed them back to it.
        let local = |ip: IpAddr| ip.is_loopback() || routing.tun_local_addresses.contains(&ip);
        is_loopback_host(&endpoint.host)
            || endpoint.host.parse::<IpAddr>().is_ok_and(local)
            || self
                .dns
                .get_pinned(&endpoint.host)
                .is_some_and(|ips| ips.into_iter().any(local))
    }

    async fn connect_or_use_original_network(
        &self,
        host: &str,
        port: u16,
        kind: TrafficKind,
        policy: ConnectPolicy,
    ) -> Result<Option<DialedStream>> {
        let routing = self.current_routing();
        let deadline = Instant::now() + OPEN_TIMEOUT;
        let dialed = timeout_at(deadline, async {
            if let ConnectPolicy::GatewayOnly(protocol) = policy {
                // Never resolve a stale synthetic name locally or let an old
                // adapter rule escape via a system proxy during a hot update.
                ensure!(self.is_tun_active(&routing), "虚拟网卡未运行");
                let name = normalize_host(host);
                let id = routing
                    .matching_gateway(&name, name.parse().ok())
                    .context("所选网关不可用")?;
                return self
                    .dial_route(&routing, Route::Gateway(id), host, port, deadline, protocol)
                    .await
                    .map(Some);
            }
            let route = self.route_with(&routing, host, port, kind).await?;
            if policy == ConnectPolicy::SelectExit && self.is_tun_active(&routing) {
                match &route {
                    Route::Direct | Route::Resolved(_) => return Ok(None),
                    Route::Upstream(endpoint) if self.uses_local_upstream(&routing, endpoint) => {
                        return Ok(None);
                    }
                    _ => {}
                }
            }
            self.dial_route(&routing, route, host, port, deadline, TargetProtocol::Tcp)
                .await
                .map(Some)
        })
        .await
        .context("代理目标连接超时")??;
        Ok(dialed)
    }

    async fn dial_route(
        &self,
        routing: &RoutingTable,
        route: Route,
        host: &str,
        port: u16,
        deadline: Instant,
        protocol: TargetProtocol,
    ) -> Result<DialedStream> {
        ensure!(
            protocol == TargetProtocol::Tcp || matches!(route, Route::Gateway(_)),
            "所选网关不可用"
        );
        let (io, gateway_traffic, cancel) = match route {
            Route::Gateway(gateway_id) => {
                // A selected gateway failure is never retried using direct access.
                let runtime = match routing.find_gateway(&gateway_id) {
                    Some(GatewayEntry {
                        state: GatewayBindingState::Connected(rt),
                        ..
                    }) => rt,
                    _ => bail!("所选网关不可用"),
                };
                let stream: Stream = match runtime.gateway.as_ref() {
                    Gateway::Ssh(gateway) => {
                        ensure!(protocol == TargetProtocol::Tcp, "SSH 网关不支持 UDP 转发");
                        Box::new(gateway.open_direct_tcpip(host.to_owned(), port).await?)
                    }
                    Gateway::Page(gateway) => Box::new(
                        gateway
                            .connect_target(host, port, deadline, protocol)
                            .await?,
                    ),
                };
                (
                    stream,
                    Some(runtime.traffic.clone()),
                    Some(runtime.cancel.clone()),
                )
            }
            Route::Upstream(endpoint) => (
                connect_via_upstream(&endpoint, host, port, &self.dns).await?,
                None,
                None,
            ),
            Route::Direct => {
                let direct = if let Ok(ip) = normalize_host(host).parse::<IpAddr>() {
                    TcpStream::connect(SocketAddr::new(ip, port)).await?
                } else {
                    let addresses = self.resolve(host, port).await?;
                    connect_happy_eyeballs(&addresses).await?
                };
                direct.set_nodelay(true)?;
                (Box::new(direct) as Stream, None, None)
            }
            Route::Resolved(addresses) => {
                let direct = connect_happy_eyeballs(&addresses).await?;
                direct.set_nodelay(true)?;
                (Box::new(direct) as Stream, None, None)
            }
        };
        Ok(DialedStream {
            io: Box::new(MeteredStream {
                io,
                traffic: self.traffic.clone(),
                gateway_traffic,
            }),
            cancel,
        })
    }

    async fn resolve_http_plan(
        &self,
        host: &str,
        port: u16,
    ) -> Result<(Arc<RoutingTable>, HttpPlan, u64)> {
        let routing = self.current_routing();
        let version = routing.version;
        let route = timeout(
            OPEN_TIMEOUT,
            self.route_with(&routing, host, port, TrafficKind::Http),
        )
        .await
        .context("代理目标连接超时")??;
        let plan = match route {
            Route::Upstream(endpoint) if endpoint.protocol == UpstreamProtocol::Http => {
                HttpPlan::HttpUpstream(endpoint)
            }
            other => HttpPlan::Origin(other),
        };
        Ok((routing, plan, version))
    }

    async fn dial_http_plan(
        &self,
        routing: &RoutingTable,
        plan: HttpPlan,
        host: &str,
        port: u16,
    ) -> Result<DialedStream> {
        let deadline = Instant::now() + OPEN_TIMEOUT;
        timeout_at(deadline, async {
            match plan {
                HttpPlan::HttpUpstream(endpoint) => {
                    let stream = connect_upstream_tcp(&endpoint, &self.dns)
                        .await
                        .context("无法连接上游系统代理")?;
                    Ok::<_, anyhow::Error>(DialedStream {
                        io: Box::new(MeteredStream {
                            io: Box::new(stream),
                            traffic: self.traffic.clone(),
                            gateway_traffic: None,
                        }),
                        cancel: None,
                    })
                }
                HttpPlan::Origin(route) => {
                    self.dial_route(routing, route, host, port, deadline, TargetProtocol::Tcp)
                        .await
                }
            }
        })
        .await
        .context("代理目标连接超时")?
    }
}

pub(crate) struct RunningProxy {
    cancel: CancellationToken,
    pub(crate) status: watch::Receiver<Option<String>>,
    task: JoinHandle<()>,
    traffic: Arc<Traffic>,
    pub(crate) router: Arc<Router>,
}

impl RunningProxy {
    #[cfg(test)]
    pub(crate) fn traffic(&self) -> (u64, u64) {
        (
            self.traffic.sent.load(Ordering::Relaxed),
            self.traffic.received.load(Ordering::Relaxed),
        )
    }

    pub(crate) fn traffic_detail(&self) -> (u64, u64, Vec<(String, u64, u64)>) {
        (
            self.traffic.sent.load(Ordering::Relaxed),
            self.traffic.received.load(Ordering::Relaxed),
            self.router.gateway_traffic_snapshot(),
        )
    }

    #[cfg(test)]
    pub(crate) fn update_routing(&self, json: &str) -> Result<()> {
        update_routing(&self.router, json)
    }

    #[cfg(test)]
    pub(crate) async fn update_routes(
        &self,
        json: &str,
        gateways: Vec<ProxyGatewayBinding>,
    ) -> Result<()> {
        update_routes(&self.router, json, gateways).await
    }

    pub(crate) async fn stop(self) {
        self.cancel.cancel();
        let _ = self.task.await;
    }
}

fn validate_tun_addresses(config: &Config) -> Result<()> {
    ensure!(
        config.tun_control_addresses.len() <= 256
            && config
                .tun_control_addresses
                .values()
                .all(|ips| !ips.is_empty())
            && config
                .tun_control_addresses
                .values()
                .map(Vec::len)
                .sum::<usize>()
                <= 2048
            && config.tun_local_addresses.len() <= 1024,
        "虚拟网卡控制地址无效"
    );
    Ok(())
}

fn page_identity(page: &PageGateway, pinned: Option<&Vec<IpAddr>>) -> GatewayIdentity {
    let mut hasher = Sha256::new();
    hasher.update(page.token.as_bytes());
    let digest: [u8; 32] = hasher.finalize().into();
    GatewayIdentity::Page {
        server_host: normalize_host(&page.server_host),
        server_port: page.server_port,
        client_id: page.client_id.clone(),
        token_sha256: digest,
        server_fingerprint: page.server_fingerprint.clone(),
        pinned: pinned.cloned(),
    }
}

async fn resolve_gateway_binding(
    binding: ProxyGatewayBinding,
    tun_control_addresses: &HashMap<String, Vec<IpAddr>>,
    traffic: Arc<Traffic>,
) -> Result<Option<Arc<GatewayRuntime>>> {
    ensure!(
        binding.ssh_gateway_id.is_none() || binding.page_gateway.is_none(),
        "网关配置无效"
    );
    if let Some(ssh_id) = binding.ssh_gateway_id {
        let handle = ssh_gateway_handle(ssh_id).await?;
        return Ok(Some(Arc::new(GatewayRuntime {
            gateway: Arc::new(Gateway::Ssh(handle)),
            cancel: CancellationToken::new(),
            traffic,
            identity: GatewayIdentity::Ssh(ssh_id),
        })));
    }
    if let Some(page) = binding.page_gateway {
        let normalized_host = normalize_host(&page.server_host);
        let pinned = tun_control_addresses.get(&normalized_host);
        let identity = page_identity(&page, pinned);
        let addresses = pinned.map(|ips| with_port(ips, page.server_port));
        let connector = PageConnector::with_addresses(page, addresses)?;
        return Ok(Some(Arc::new(GatewayRuntime {
            gateway: Arc::new(Gateway::Page(connector)),
            cancel: CancellationToken::new(),
            traffic,
            identity,
        })));
    }
    Ok(None)
}

async fn build_multi_entries(
    specs: Vec<GatewayRouteSpec>,
    bindings: Vec<ProxyGatewayBinding>,
    tun_control_addresses: &HashMap<String, Vec<IpAddr>>,
    mut traffic_for: impl FnMut(&str) -> Arc<Traffic>,
) -> Result<Vec<GatewayEntry>> {
    ensure!(specs.len() <= 256, "代理网关数量过多");
    let mut binding_map = HashMap::with_capacity(bindings.len());
    for binding in bindings {
        ensure!(!binding.gateway_id.trim().is_empty(), "网关标识无效");
        ensure!(
            binding_map
                .insert(binding.gateway_id.clone(), binding)
                .is_none(),
            "存在重复的网关绑定"
        );
    }
    let mut seen_ids = HashSet::with_capacity(specs.len());
    let mut total_rules = 0usize;
    let mut entries = Vec::with_capacity(specs.len());
    for spec in specs {
        ensure!(!spec.id.trim().is_empty(), "网关标识无效");
        ensure!(seen_ids.insert(spec.id.clone()), "存在重复的网关配置");
        total_rules += spec.rules.len();
        ensure!(total_rules <= 10000, "代理规则过多");
        let rules: RuleIndex = spec
            .rules
            .into_iter()
            .map(Rule::parse)
            .collect::<Result<Vec<_>>>()?
            .into_iter()
            .collect();
        let traffic = traffic_for(&spec.id);
        let state = match binding_map.remove(&spec.id) {
            Some(binding) => {
                match resolve_gateway_binding(binding, tun_control_addresses, traffic).await? {
                    Some(rt) => GatewayBindingState::Connected(rt),
                    None => GatewayBindingState::Unavailable,
                }
            }
            None => GatewayBindingState::Unavailable,
        };
        entries.push(GatewayEntry {
            id: spec.id,
            rules,
            state,
        });
    }
    ensure!(binding_map.is_empty(), "网关绑定与路由配置不匹配");
    Ok(entries)
}

pub(crate) fn update_routing(router: &Router, json: &str) -> Result<()> {
    ensure!(json.len() <= 1024 * 1024, "代理配置过大");
    let config: Config = serde_json::from_str(json).context("代理配置无效")?;
    ensure!(config.rules.len() <= 10000, "代理规则过多");
    let rules = config
        .rules
        .into_iter()
        .map(Rule::parse)
        .collect::<Result<Vec<_>>>()?;
    let upstream = UpstreamRouter::parse(config.upstream, &router.local_ports)?;
    router.update_single_routing(config.mode, rules, upstream);
    Ok(())
}

pub(crate) async fn update_routes(
    router: &Router,
    json: &str,
    gateways: Vec<ProxyGatewayBinding>,
) -> Result<()> {
    ensure!(json.len() <= 1024 * 1024, "代理配置过大");
    let config: Config = serde_json::from_str(json).context("代理配置无效")?;
    validate_tun_addresses(&config)?;
    let upstream = UpstreamRouter::parse(config.upstream, &router.local_ports)?;
    let entries = build_multi_entries(
        config.gateways,
        gateways,
        &config.tun_control_addresses,
        |id| router.traffic_for_gateway(id),
    )
    .await?;
    let tun_active = config.tun_active
        || !config.tun_control_addresses.is_empty()
        || !config.tun_local_addresses.is_empty();
    router.replace_multi_routing(
        RoutingTable {
            mode: config.mode,
            global_gateway_id: config.global_gateway_id,
            gateways: entries,
            upstream,
            tun_active,
            tun_local_addresses: config.tun_local_addresses,
            version: 0,
        },
        config.tun_control_addresses,
    );
    Ok(())
}

fn collect_ports(config: &Config) -> Result<BTreeMap<u16, u8>> {
    ensure!(
        config.http_port > 0 && config.https_port > 0 && config.socks5_port > 0,
        "请填写有效的端口（1-65535）"
    );
    let mut ports = BTreeMap::<u16, u8>::new();
    for (enabled, port, kind) in [
        (config.http_enabled, config.http_port, HTTP),
        (config.https_enabled, config.https_port, HTTPS),
        (config.socks5_enabled, config.socks5_port, SOCKS),
    ] {
        if enabled {
            *ports.entry(port).or_default() |= kind;
        }
    }
    ensure!(!ports.is_empty(), "请至少启用一种代理协议");
    Ok(ports)
}

async fn spawn_proxy_listeners(
    ports: BTreeMap<u16, u8>,
    router: Arc<Router>,
    ssh_monitor: Option<SshGatewayHandle>,
) -> Result<RunningProxy> {
    let traffic = router.traffic.clone();
    let mut listeners = Vec::new();
    for (port, protocols) in ports {
        // Dropping this vector rolls back every successful bind on any failure.
        let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, port))
            .await
            .with_context(|| format!("无法监听本地代理端口 {port}"))?;
        listeners.push((listener, protocols));
    }
    let cancel = CancellationToken::new();
    let shutdown = cancel.clone();
    let (status_tx, status) = watch::channel(None);
    let running_router = router.clone();
    let task = tokio::spawn(async move {
        let tracker = TaskTracker::new();
        let slots = Arc::new(Semaphore::new(1024));
        let mut acceptors = JoinSet::new();
        for (listener, protocols) in listeners {
            let router = router.clone();
            let cancel = shutdown.clone();
            let tracker = tracker.clone();
            let slots = slots.clone();
            acceptors.spawn(async move {
                loop {
                    let (socket, _) = match listener.accept().await {
                        Ok(accepted) => accepted,
                        Err(error) if is_transient_accept_error(&error) => {
                            tokio::select! {
                                biased;
                                _ = cancel.cancelled() => return Ok(()),
                                _ = tokio::time::sleep(ACCEPT_RETRY_DELAY) => continue,
                            }
                        }
                        Err(error) => return Err(error),
                    };
                    let Ok(permit) = slots.clone().try_acquire_owned() else {
                        continue;
                    };
                    let router = router.clone();
                    let token = cancel.clone();
                    let tasks = tracker.clone();
                    spawn(&tracker, &cancel, async move {
                        let _ =
                            serve(socket, protocols, router, token, tasks, Arc::new(permit)).await;
                    });
                }
                #[allow(unreachable_code)]
                Ok::<(), std::io::Error>(())
            });
        }
        let monitor_ssh = async {
            if let Some(ssh) = ssh_monitor {
                let mut tick = tokio::time::interval(Duration::from_millis(250));
                tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
                loop {
                    tick.tick().await;
                    if ssh.is_closed() {
                        break;
                    }
                }
            } else {
                std::future::pending::<()>().await;
            }
        };
        let reason = tokio::select! {
            biased;
            _ = shutdown.cancelled() => String::new(),
            _ = acceptors.join_next() => "动态代理监听已断开".to_owned(),
            _ = monitor_ssh => "SSH 网关连接已断开".to_owned(),
        };
        shutdown.cancel();
        let routing = router.current_routing();
        for entry in &routing.gateways {
            if let GatewayBindingState::Connected(rt) = &entry.state {
                rt.cancel.cancel();
            }
        }
        router.http_pool.clear();
        acceptors.abort_all();
        while acceptors.join_next().await.is_some() {}
        tracker.close();
        tracker.wait().await;
        let _ = status_tx.send(Some(reason));
    });
    Ok(RunningProxy {
        cancel,
        status,
        task,
        traffic,
        router: running_router,
    })
}

pub(crate) async fn start(
    json: &str,
    ssh_id: Option<u32>,
    page: Option<PageGateway>,
) -> Result<RunningProxy> {
    ensure!(json.len() <= 1024 * 1024, "代理配置过大");
    let config: Config = serde_json::from_str(json).context("代理配置无效")?;
    ensure!(config.rules.len() <= 10000, "代理规则过多");
    ensure!(ssh_id.is_none() || page.is_none(), "网关配置无效");
    validate_tun_addresses(&config)?;
    let ports = collect_ports(&config)?;
    let local_ports: HashSet<u16> = ports.keys().copied().collect();
    let upstream = UpstreamRouter::parse(config.upstream, &local_ports)?;
    let rules: RuleIndex = config
        .rules
        .into_iter()
        .map(Rule::parse)
        .collect::<Result<Vec<_>>>()?
        .into_iter()
        .collect();
    let ssh_monitor = if let Some(id) = ssh_id {
        Some(ssh_gateway_handle(id).await?)
    } else {
        None
    };
    let traffic = Arc::new(Traffic::default());
    let runtime = if let Some(handle) = ssh_monitor.clone() {
        Some(Arc::new(GatewayRuntime {
            gateway: Arc::new(Gateway::Ssh(handle)),
            cancel: CancellationToken::new(),
            traffic: traffic.clone(),
            identity: GatewayIdentity::Ssh(ssh_id.unwrap()),
        }))
    } else if let Some(gateway) = page {
        let normalized_host = normalize_host(&gateway.server_host);
        let pinned = config.tun_control_addresses.get(&normalized_host);
        let identity = page_identity(&gateway, pinned);
        let addresses = pinned.map(|ips| with_port(ips, gateway.server_port));
        let connector = PageConnector::with_addresses(gateway, addresses)?;
        Some(Arc::new(GatewayRuntime {
            gateway: Arc::new(Gateway::Page(connector)),
            cancel: CancellationToken::new(),
            traffic: traffic.clone(),
            identity,
        }))
    } else {
        None
    };
    let runtime = runtime.context("所选网关不可用")?;
    let mut gateway_traffics = HashMap::new();
    gateway_traffics.insert(DEFAULT_GATEWAY_ID.to_owned(), traffic);
    let tun_active = config.tun_active
        || !config.tun_control_addresses.is_empty()
        || !config.tun_local_addresses.is_empty();
    let router = Router::from_table(
        RoutingTable {
            mode: config.mode,
            global_gateway_id: Some(DEFAULT_GATEWAY_ID.to_owned()),
            gateways: vec![GatewayEntry {
                id: DEFAULT_GATEWAY_ID.to_owned(),
                rules,
                state: GatewayBindingState::Connected(runtime),
            }],
            upstream,
            tun_active,
            tun_local_addresses: config.tun_local_addresses,
            version: 1,
        },
        local_ports,
        gateway_traffics,
    );
    router.dns.set_pinned(config.tun_control_addresses);
    spawn_proxy_listeners(ports, Arc::new(router), ssh_monitor).await
}

pub(crate) async fn start_multi(
    json: &str,
    gateways: Vec<ProxyGatewayBinding>,
) -> Result<RunningProxy> {
    ensure!(json.len() <= 1024 * 1024, "代理配置过大");
    let config: Config = serde_json::from_str(json).context("代理配置无效")?;
    validate_tun_addresses(&config)?;
    let ports = collect_ports(&config)?;
    let local_ports: HashSet<u16> = ports.keys().copied().collect();
    let upstream = UpstreamRouter::parse(config.upstream, &local_ports)?;
    let mut gateway_traffics = HashMap::new();
    let entries = build_multi_entries(
        config.gateways,
        gateways,
        &config.tun_control_addresses,
        |id| {
            gateway_traffics
                .entry(id.to_owned())
                .or_insert_with(|| Arc::new(Traffic::default()))
                .clone()
        },
    )
    .await?;
    let tun_active = config.tun_active
        || !config.tun_control_addresses.is_empty()
        || !config.tun_local_addresses.is_empty();
    let router = Router::from_table(
        RoutingTable {
            mode: config.mode,
            global_gateway_id: config.global_gateway_id,
            gateways: entries,
            upstream,
            tun_active,
            tun_local_addresses: config.tun_local_addresses,
            version: 1,
        },
        local_ports,
        gateway_traffics,
    );
    router.dns.set_pinned(config.tun_control_addresses);
    spawn_proxy_listeners(ports, Arc::new(router), None).await
}

#[cfg(test)]
pub(crate) fn validate_multi_config_json_for_test(json: &str) -> Result<()> {
    let config: Config = serde_json::from_str(json).context("代理配置无效")?;
    validate_tun_addresses(&config)?;
    let _ = collect_ports(&config)?;
    let local_ports: HashSet<u16> = [config.http_port, config.https_port, config.socks5_port]
        .into_iter()
        .filter(|&p| p > 0)
        .collect();
    let _ = UpstreamRouter::parse(config.upstream, &local_ports)?;
    for entry in config.gateways {
        for rule in entry.rules {
            let _ = Rule::parse(rule)?;
        }
    }
    Ok(())
}

fn spawn(
    tracker: &TaskTracker,
    token: &CancellationToken,
    task: impl Future<Output = ()> + Send + 'static,
) {
    let token = token.clone();
    tracker.spawn(async move {
        tokio::select! { biased; _ = token.cancelled() => {}, _ = task => {} }
    });
}

async fn serve(
    socket: TcpStream,
    protocols: u8,
    router: Arc<Router>,
    token: CancellationToken,
    tracker: TaskTracker,
    lease: Arc<OwnedSemaphorePermit>,
) -> Result<()> {
    socket.set_nodelay(true)?;
    if protocols == SOCKS {
        return socks(socket, router).await;
    }
    if protocols & SOCKS != 0 {
        let mut first = [0];
        let count = timeout(HEADER_TIMEOUT, socket.peek(&mut first)).await??;
        if count == 0 {
            return Ok(());
        }
        if first[0] == 5 {
            return socks(socket, router).await;
        }
    }
    if protocols & (HTTP | HTTPS) == 0 {
        return Ok(());
    }
    hyper::server::conn::http1::Builder::new()
        .half_close(true)
        .max_buf_size(32768)
        .timer(TokioTimer::new())
        .header_read_timeout(HEADER_TIMEOUT)
        .serve_connection(
            TokioIo::new(socket),
            service_fn(move |req| {
                http(
                    req,
                    protocols,
                    router.clone(),
                    token.clone(),
                    tracker.clone(),
                    lease.clone(),
                )
            }),
        )
        .with_upgrades()
        .await?;
    Ok(())
}

type Body = BoxBody<Bytes, hyper::Error>;

fn response(status: StatusCode, text: &'static str) -> Response<Body> {
    let mut response = Response::new(
        Full::new(Bytes::from_static(text.as_bytes()))
            .map_err(|never: Infallible| match never {})
            .boxed(),
    );
    *response.status_mut() = status;
    response
}

fn authority(uri: &Uri, default_port: Option<u16>) -> Result<(String, u16)> {
    let authority = uri.authority().context("missing proxy authority")?;
    let raw = authority.as_str();
    ensure!(!raw.contains('@'), "userinfo is not supported");
    let (host, port_text) = if let Some(ipv6) = raw.strip_prefix('[') {
        let (host, rest) = ipv6.split_once(']').context("invalid IPv6 destination")?;
        host.parse::<Ipv6Addr>()?;
        let port = if rest.is_empty() {
            None
        } else {
            Some(rest.strip_prefix(':').context("invalid port")?)
        };
        (host, port)
    } else {
        let (host, port) = raw
            .split_once(':')
            .map_or((raw, None), |(h, p)| (h, Some(p)));
        (host, port)
    };
    let port = if let Some(text) = port_text {
        ensure!(
            !text.is_empty() && text.bytes().all(|b| b.is_ascii_digit()),
            "invalid port"
        );
        text.parse::<u16>()?
    } else {
        default_port.context("missing port")?
    };
    ensure!(
        !host.is_empty() && port > 0 && !host.contains('%'),
        "invalid destination"
    );
    Ok((host.to_owned(), port))
}

fn strip_hop_headers(headers: &mut hyper::HeaderMap) {
    let nominated: Vec<_> = headers
        .get_all(CONNECTION)
        .iter()
        .filter_map(|v| v.to_str().ok())
        .flat_map(|s| s.split(','))
        .filter_map(|s| hyper::header::HeaderName::from_bytes(s.trim().as_bytes()).ok())
        .collect();
    for name in nominated {
        headers.remove(name);
    }
    for name in [
        "connection",
        "proxy-connection",
        "keep-alive",
        "proxy-authenticate",
        "proxy-authorization",
        "te",
        "trailer",
        "transfer-encoding",
        "upgrade",
    ] {
        headers.remove(name);
    }
}

struct PoolReturn {
    router: Arc<Router>,
    key: HttpPoolKey,
    sender: hyper::client::conn::http1::SendRequest<Incoming>,
}

impl PoolReturn {
    fn recycle(self) {
        if self.router.routing_version() == self.key.2 {
            self.router.http_pool.put(self.key, self.sender);
        }
    }
}

struct PoolReturnBody {
    inner: Incoming,
    slot: Option<PoolReturn>,
}

impl HttpBody for PoolReturnBody {
    type Data = Bytes;
    type Error = hyper::Error;

    fn poll_frame(
        mut self: Pin<&mut Self>,
        cx: &mut TaskContext<'_>,
    ) -> Poll<Option<std::result::Result<Frame<Self::Data>, Self::Error>>> {
        let result = Pin::new(&mut self.inner).poll_frame(cx);
        match &result {
            Poll::Ready(None) => {
                if let Some(entry) = self.slot.take() {
                    entry.recycle();
                }
            }
            Poll::Ready(Some(Ok(_))) if self.inner.is_end_stream() => {
                if let Some(entry) = self.slot.take() {
                    entry.recycle();
                }
            }
            Poll::Ready(Some(Err(_))) => {
                self.slot = None;
            }
            _ => {}
        }
        result
    }

    fn is_end_stream(&self) -> bool {
        self.inner.is_end_stream()
    }

    fn size_hint(&self) -> SizeHint {
        self.inner.size_hint()
    }
}

impl Drop for PoolReturnBody {
    fn drop(&mut self) {
        if self.inner.is_end_stream() {
            if let Some(entry) = self.slot.take() {
                entry.recycle();
            }
        }
    }
}

fn response_allows_keep_alive<B>(res: &Response<B>) -> bool {
    if res.version() != Version::HTTP_11 || res.status().is_informational() {
        return false;
    }
    !res.headers()
        .get_all(CONNECTION)
        .iter()
        .filter_map(|v| v.to_str().ok())
        .flat_map(|s| s.split(','))
        .any(|token| token.trim().eq_ignore_ascii_case("close"))
}

async fn http(
    mut req: Request<Incoming>,
    protocols: u8,
    router: Arc<Router>,
    token: CancellationToken,
    tracker: TaskTracker,
    lease: Arc<OwnedSemaphorePermit>,
) -> Result<Response<Body>, Infallible> {
    if req.method() == Method::CONNECT {
        if protocols & HTTPS == 0 {
            return Ok(response(
                StatusCode::FORBIDDEN,
                "HTTPS CONNECT is disabled\n",
            ));
        }
        let Ok((host, port)) = authority(req.uri(), None) else {
            return Ok(response(
                StatusCode::BAD_REQUEST,
                "Invalid CONNECT destination\n",
            ));
        };
        // Only the local adapter requests an original-network decision, and
        // only for the literal destination address seen in an IP packet.
        let policy = match req
            .headers()
            .get(ADAPTER_ROUTE_HEADER)
            .map(HeaderValue::as_bytes)
        {
            Some(b"select") if host.parse::<IpAddr>().is_ok() => ConnectPolicy::SelectExit,
            Some(b"gateway") => ConnectPolicy::GatewayOnly(TargetProtocol::Tcp),
            Some(b"udp") => ConnectPolicy::GatewayOnly(TargetProtocol::Udp),
            _ => ConnectPolicy::Normal,
        };
        let DialedStream {
            io: mut target,
            cancel: gw_cancel,
        } = match router
            .connect_or_use_original_network(&host, port, TrafficKind::Https, policy)
            .await
        {
            Ok(Some(dialed)) => dialed,
            Ok(None) => {
                let mut result = response(StatusCode::CONFLICT, "");
                result
                    .headers_mut()
                    .insert(ADAPTER_ROUTE_HEADER, HeaderValue::from_static("direct"));
                return Ok(result);
            }
            Err(_) => {
                return Ok(response(
                    StatusCode::BAD_GATEWAY,
                    "Proxy target connection failed\n",
                ));
            }
        };
        let upgrade = hyper::upgrade::on(&mut req);
        spawn(&tracker, &token, async move {
            let _lease = lease;
            if let Ok(upgraded) = upgrade.await {
                let mut client = TokioIo::new(upgraded);
                let pump = copy_bidirectional_with_sizes(
                    &mut client,
                    &mut target,
                    TUNNEL_BUFFER,
                    TUNNEL_BUFFER,
                );
                if let Some(gw_cancel) = gw_cancel {
                    tokio::select! {
                        biased;
                        _ = gw_cancel.cancelled() => {},
                        _ = pump => {},
                    }
                } else {
                    let _ = pump.await;
                }
            }
        });
        let mut connected = Response::new(
            Empty::<Bytes>::new()
                .map_err(|never: Infallible| match never {})
                .boxed(),
        );
        if policy == ConnectPolicy::GatewayOnly(TargetProtocol::Udp) {
            connected
                .headers_mut()
                .insert(ADAPTER_ROUTE_HEADER, HeaderValue::from_static("udp"));
        }
        return Ok(connected);
    }
    if protocols & HTTP == 0 {
        return Ok(response(
            StatusCode::FORBIDDEN,
            "HTTP proxying is disabled\n",
        ));
    }
    if req.uri().scheme_str() != Some("http") {
        return Ok(response(
            StatusCode::BAD_REQUEST,
            "Use an absolute HTTP URI or HTTPS CONNECT\n",
        ));
    }
    let Ok((host, port)) = authority(req.uri(), Some(80)) else {
        return Ok(response(
            StatusCode::BAD_REQUEST,
            "Invalid HTTP destination\n",
        ));
    };
    let raw_authority = req.uri().authority().unwrap().as_str().to_owned();
    let path = req
        .uri()
        .path_and_query()
        .map_or("/", |p| p.as_str())
        .to_owned();
    strip_hop_headers(req.headers_mut());
    let Ok(host_header) = HeaderValue::from_str(&raw_authority) else {
        return Ok(response(StatusCode::BAD_REQUEST, "Invalid Host\n"));
    };
    req.headers_mut().insert(HOST, host_header);
    let req_is_http11 = req.version() == Version::HTTP_11;
    let normalized_host = normalize_host(&host);
    let result = async {
        let (routing, plan, used_version) = router.resolve_http_plan(&host, port).await?;
        let pool_key = match &plan {
            HttpPlan::HttpUpstream(ep) => {
                let absolute = format!("http://{raw_authority}{path}");
                *req.uri_mut() = absolute.parse().context("Invalid proxy URI")?;
                (ep.host.clone(), ep.port, used_version, true, None)
            }
            HttpPlan::Origin(route) => {
                *req.uri_mut() = path.parse().unwrap_or_else(|_| Uri::from_static("/"));
                let gateway_id = match route {
                    Route::Gateway(id) => Some(id.clone()),
                    _ => None,
                };
                (normalized_host, port, used_version, false, gateway_id)
            }
        };
        let mut reused = None;
        if req_is_http11 {
            while let Some(mut candidate) = router.http_pool.take(&pool_key) {
                if candidate.ready().await.is_ok() {
                    reused = Some(candidate);
                    break;
                }
            }
        }
        let mut sender = if let Some(sender) = reused {
            sender
        } else {
            let DialedStream {
                io: target,
                cancel: gw_cancel,
            } = router.dial_http_plan(&routing, plan, &host, port).await?;
            let (mut sender, connection) =
                hyper::client::conn::http1::handshake(TokioIo::new(target)).await?;
            spawn(&tracker, &token, async move {
                if let Some(gw_cancel) = gw_cancel {
                    tokio::select! {
                        biased;
                        _ = gw_cancel.cancelled() => {},
                        _ = connection => {},
                    }
                } else {
                    let _ = connection.await;
                }
            });
            sender.ready().await?;
            sender
        };
        let response = timeout(RESPONSE_TIMEOUT, sender.send_request(req)).await??;
        Ok::<_, anyhow::Error>((response, sender, pool_key))
    }
    .await;
    Ok(match result {
        Ok((mut res, sender, pool_key)) => {
            let keep_alive = req_is_http11 && response_allows_keep_alive(&res);
            strip_hop_headers(res.headers_mut());
            if keep_alive {
                let slot = PoolReturn {
                    router: router.clone(),
                    key: pool_key,
                    sender,
                };
                if res.body().is_end_stream() {
                    slot.recycle();
                    res.map(|body| body.boxed())
                } else {
                    res.map(|inner| {
                        PoolReturnBody {
                            inner,
                            slot: Some(slot),
                        }
                        .boxed()
                    })
                }
            } else {
                res.map(|body| body.boxed())
            }
        }
        Err(_) => response(StatusCode::BAD_GATEWAY, "Proxy target request failed\n"),
    })
}

async fn socks(mut socket: TcpStream, router: Arc<Router>) -> Result<()> {
    let target = timeout(HEADER_TIMEOUT, async {
        ensure!(socket.read_u8().await? == 5, "invalid SOCKS version");
        let length = socket.read_u8().await?;
        let mut methods = vec![0; length as usize];
        socket.read_exact(&mut methods).await?;
        if !methods.contains(&0) {
            socket.write_all(&[5, 0xff]).await?;
            bail!("no supported SOCKS authentication");
        }
        socket.write_all(&[5, 0]).await?;
        let mut header = [0; 4];
        socket.read_exact(&mut header).await?;
        ensure!(header[0] == 5 && header[2] == 0, "invalid SOCKS request");
        if header[1] != 1 {
            socket.write_all(&[5, 7, 0, 1, 0, 0, 0, 0, 0, 0]).await?;
            bail!("only SOCKS CONNECT is supported");
        }
        let host = match header[3] {
            1 => {
                let mut bytes = [0; 4];
                socket.read_exact(&mut bytes).await?;
                Ipv4Addr::from(bytes).to_string()
            }
            4 => {
                let mut bytes = [0; 16];
                socket.read_exact(&mut bytes).await?;
                Ipv6Addr::from(bytes).to_string()
            }
            3 => {
                let length = socket.read_u8().await?;
                ensure!(length > 0, "empty SOCKS domain");
                let mut bytes = vec![0; length as usize];
                socket.read_exact(&mut bytes).await?;
                let host = String::from_utf8(bytes)?;
                ensure!(
                    host.bytes()
                        .all(|b| b.is_ascii_alphanumeric() || b".-_".contains(&b)),
                    "invalid SOCKS domain"
                );
                host
            }
            _ => {
                socket.write_all(&[5, 8, 0, 1, 0, 0, 0, 0, 0, 0]).await?;
                bail!("unsupported SOCKS address type");
            }
        };
        let port = socket.read_u16().await?;
        ensure!(port > 0, "invalid SOCKS port");
        Ok::<_, anyhow::Error>((host, port))
    })
    .await??;
    match router
        .connect(&target.0, target.1, TrafficKind::Socks5)
        .await
    {
        Ok(DialedStream {
            io: mut target,
            cancel: gw_cancel,
        }) => {
            socket.write_all(&[5, 0, 0, 1, 0, 0, 0, 0, 0, 0]).await?;
            let pump = copy_bidirectional_with_sizes(
                &mut socket,
                &mut target,
                TUNNEL_BUFFER,
                TUNNEL_BUFFER,
            );
            if let Some(gw_cancel) = gw_cancel {
                tokio::select! {
                    biased;
                    _ = gw_cancel.cancelled() => {},
                    res = pump => {
                        res?;
                    }
                }
            } else {
                pump.await?;
            }
        }
        Err(_) => {
            socket.write_all(&[5, 5, 0, 1, 0, 0, 0, 0, 0, 0]).await?;
        }
    }
    Ok(())
}

#[cfg(test)]
#[path = "proxy_tests.rs"]
mod tests;
