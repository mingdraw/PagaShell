//! Virtual Adapter (TUN) plan validation, helper installation, and IPC lease manager.
use std::{
    collections::{HashMap, HashSet},
    net::{IpAddr, Ipv4Addr},
    path::{Path, PathBuf},
    sync::{Arc, Weak},
    time::Duration,
};

use futures_util::future::BoxFuture;
use ipnet::IpNet;
use serde::{Deserialize, Serialize};
use tokio::{
    io::{AsyncBufReadExt, AsyncWrite, AsyncWriteExt, BufReader},
    net::TcpListener,
    sync::{oneshot, watch, Mutex},
};
use tokio_util::sync::CancellationToken;

use super::proxy_os::SystemProxyError;

#[cfg(any(target_os = "macos", all(unix, test)))]
pub(crate) const MAC_NETWORK_SOCKET_PATH: &str =
    "/Library/Application Support/PagaShell Virtual Adapter/network.sock";
const TUN_RESTORE_ERROR: &str = "恢复虚拟网卡路由或 DNS 失败，请重试停止代理";
const MAX_TUN_RULES: usize = 256;
const MAX_CONTROL_IPS: usize = 256;
const MAX_CONTROL_HOSTS: usize = 256;

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) enum TunInstallation {
    #[default]
    Unavailable,
    NotInstalled,
    UpdateRequired,
    Installed,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) enum TunInstallationAction {
    Install,
    Update,
    Uninstall,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) enum TunRuleType {
    Ip,
    DomainExact,
    DomainPrefix,
    DomainSuffix,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct SyncedProxyRule {
    #[serde(rename = "type")]
    pub kind: TunRuleType,
    pub value: String,
}

impl SyncedProxyRule {
    pub(super) fn trimmed(&self) -> Self {
        Self {
            kind: self.kind,
            value: self.value.trim().to_owned(),
        }
    }

    pub(super) fn validate(&self) -> Result<(), &'static str> {
        let text = self.value.trim();
        if self.kind == TunRuleType::Ip {
            let valid = match text.split_once('/') {
                None => text.parse::<IpAddr>().is_ok(),
                Some((address, prefix)) => {
                    prefix.len() <= 3
                        && prefix.bytes().all(|b| b.is_ascii_digit())
                        && address
                            .parse::<IpAddr>()
                            .ok()
                            .zip(prefix.parse::<u8>().ok())
                            .is_some_and(|(ip, bits)| IpNet::new(ip, bits).is_ok())
                }
            };
            return if valid {
                Ok(())
            } else {
                Err("请填写有效的 IP 或 CIDR")
            };
        }

        let domain = text.trim_end_matches('.');
        if domain.is_empty()
            || domain.parse::<IpAddr>().is_ok()
            || domain
                .chars()
                .any(|c| c.is_whitespace() || matches!(c, '/' | '\\' | ':' | '*' | '?'))
            || (self.kind != TunRuleType::DomainPrefix
                && (domain.len() > 253
                    || domain
                        .split('.')
                        .any(|label| label.is_empty() || label.len() > 63)))
        {
            return Err("请填写有效的域名");
        }
        Ok(())
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct TunGatewayRules {
    pub gateway_id: String,
    pub gateway_name: String,
    pub rules: Vec<SyncedProxyRule>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct TunRoutingSpec {
    pub port: u16,
    pub global: bool,
    pub gateways: Vec<TunGatewayRules>,
    pub keep_control_addresses: bool,
    pub system_proxy_enabled: bool,
}

#[derive(Clone, Debug)]
pub(crate) struct TunPlan {
    pub port: u16,
    pub global: bool,
    pub exact: Vec<String>,
    pub suffix: Vec<String>,
    pub networks: Vec<IpNet>,
    pub standalone_rules: bool,
}

impl TunPlan {
    pub(crate) fn from_spec(
        spec: &TunRoutingSpec,
        exact_dns: bool,
    ) -> Result<Self, SystemProxyError> {
        if spec.port == 0 {
            return Err(SystemProxyError::new(
                "tun_invalid_config",
                "请填写有效的端口（1-65535）",
            ));
        }

        let reserved = reserved_networks();
        let mut exact = Vec::<String>::new();
        let mut exact_set = HashSet::<String>::new();
        let mut suffix = Vec::<String>::new();
        let mut suffix_set = HashSet::<String>::new();
        let mut networks = Vec::<IpNet>::new();
        let mut cidr_set = HashSet::new();

        for gateway in &spec.gateways {
            let invalid = |msg: &str| {
                let name = &gateway.gateway_name;
                let full = if name.is_empty() {
                    msg.to_owned()
                } else {
                    format!("网关「{name}」：{msg}")
                };
                SystemProxyError::new("tun_invalid_config", full)
            };
            for rule in &gateway.rules {
                rule.validate().map_err(invalid)?;
                let value = normalize_control_hostname(&rule.value);
                if matches!(
                    rule.kind,
                    TunRuleType::DomainExact | TunRuleType::DomainSuffix
                ) {
                    // Only TUN requires DNS-safe ASCII labels in addition to the shared limits.
                    if !rule
                        .value
                        .trim()
                        .bytes()
                        .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-' | b'.'))
                    {
                        return Err(invalid("请填写有效的域名"));
                    }
                    if !valid_dns_namespace(&value) {
                        return Err(invalid("虚拟网卡需要完整域名，不支持本地或反向解析域"));
                    }
                }
                match rule.kind {
                    TunRuleType::DomainExact => {
                        if !exact_dns {
                            return Err(invalid("当前平台的虚拟网卡暂仅支持域名后缀规则"));
                        }
                        if exact_set.insert(value.clone()) {
                            exact.push(value);
                        }
                    }
                    TunRuleType::DomainSuffix => {
                        if suffix_set.insert(value.clone()) {
                            suffix.push(value);
                        }
                    }
                    TunRuleType::DomainPrefix => {
                        return Err(invalid("虚拟网卡暂不支持域名前缀规则"));
                    }
                    TunRuleType::Ip => {
                        if spec.global {
                            continue;
                        }
                        let net = parse_normalized_ip_net(&value)
                            .ok_or_else(|| invalid("请填写有效的 IP 或 CIDR"))?;
                        if net.prefix_len() == 0
                            || reserved.iter().any(|r| networks_overlap(&net, r))
                        {
                            return Err(invalid(
                                "虚拟网卡的 IP 规则不能使用全地址段、回环、链路本地或组播地址",
                            ));
                        }
                        if cidr_set.insert(net) {
                            networks.push(net);
                        }
                    }
                }
            }
        }

        if exact.len() + suffix.len() + networks.len() > MAX_TUN_RULES {
            return Err(SystemProxyError::new(
                "tun_invalid_config",
                "虚拟网卡模式最多支持 256 条代理规则",
            ));
        }

        Ok(Self {
            port: spec.port,
            global: spec.global,
            exact,
            suffix,
            networks,
            standalone_rules: !spec.global && !spec.system_proxy_enabled,
        })
    }

    pub(crate) fn routes(&self) -> Vec<String> {
        self.networks.iter().map(ToString::to_string).collect()
    }

    pub(crate) fn captures(&self, host: &str) -> bool {
        let name = normalize_control_hostname(host);
        if let Ok(ip) = name.parse::<IpAddr>() {
            return self.networks.iter().any(|net| net.contains(&ip));
        }
        self.exact.iter().any(|e| e == &name)
            || self
                .suffix
                .iter()
                .any(|d| name == *d || name.ends_with(&format!(".{d}")))
    }
}

pub(crate) fn normalize_control_hostname(raw: &str) -> String {
    let trimmed = raw.trim().to_ascii_lowercase();
    let no_dot = trimmed.trim_end_matches('.');
    if no_dot.starts_with('[') && no_dot.ends_with(']') && no_dot.len() >= 2 {
        no_dot[1..no_dot.len() - 1].to_owned()
    } else {
        no_dot.to_owned()
    }
}

// Called after label validation and removal of trailing dots.
fn valid_dns_namespace(name: &str) -> bool {
    if !name.contains('.') {
        return false;
    }
    !["invalid", "localhost", "local", "in-addr.arpa", "ip6.arpa"]
        .iter()
        .any(|reserved| name == *reserved || name.ends_with(&format!(".{reserved}")))
}

fn parse_normalized_ip_net(value: &str) -> Option<IpNet> {
    if let Ok(ip) = value.parse::<IpAddr>() {
        return Some(IpNet::from(ip));
    }
    value.parse::<IpNet>().ok().map(|n| n.trunc())
}

fn networks_overlap(a: &IpNet, b: &IpNet) -> bool {
    match (a, b) {
        (IpNet::V4(x), IpNet::V4(y)) => x.contains(&y.network()) || y.contains(&x.network()),
        (IpNet::V6(x), IpNet::V6(y)) => x.contains(&y.network()) || y.contains(&x.network()),
        _ => false,
    }
}

fn reserved_networks() -> Vec<IpNet> {
    [
        "0.0.0.0/8",
        "127.0.0.0/8",
        "169.254.0.0/16",
        "224.0.0.0/3",
        "::/127",
        "::ffff:0:0/96",
        "fe80::/10",
        "ff00::/8",
    ]
    .into_iter()
    .filter_map(|cidr| cidr.parse::<IpNet>().ok())
    .collect()
}

pub(crate) fn helper_name() -> &'static str {
    if cfg!(target_os = "windows") {
        "pagashell-tun-helper.exe"
    } else {
        "pagashell-tun-helper"
    }
}

pub(crate) fn bundled_helper_path() -> Option<PathBuf> {
    let exe = std::env::current_exe().ok()?;
    let exe_dir = exe.parent()?;
    let candidate = if cfg!(target_os = "macos") {
        exe_dir.parent()?.join("Helpers").join(helper_name())
    } else {
        exe_dir.join("virtual_adapter").join(helper_name())
    };
    if !candidate.is_file() {
        return None;
    }
    if cfg!(target_os = "windows") {
        let dir = candidate.parent()?;
        if !dir.join("wintun.dll").is_file() || !dir.join("wintun.LICENSE.txt").is_file() {
            return None;
        }
    }
    Some(candidate)
}

#[derive(Deserialize)]
struct HelperInstallStatusJson {
    state: String,
    #[serde(default)]
    path: Option<String>,
}

async fn inspect_installation_detail() -> (TunInstallation, Option<PathBuf>) {
    let Some(bundled) = bundled_helper_path() else {
        return (TunInstallation::Unavailable, None);
    };
    let mut cmd = tokio::process::Command::new(&bundled);
    cmd.arg("installation-status");
    #[cfg(windows)]
    {
        const CREATE_NO_WINDOW: u32 = 0x0800_0000;
        cmd.creation_flags(CREATE_NO_WINDOW);
    }
    let res = tokio::time::timeout(Duration::from_secs(5), cmd.output()).await;
    let Ok(Ok(out)) = res else {
        return (TunInstallation::Unavailable, None);
    };
    if !out.status.success() {
        return (TunInstallation::Unavailable, None);
    }
    let Ok(parsed) = serde_json::from_slice::<HelperInstallStatusJson>(&out.stdout) else {
        return (TunInstallation::Unavailable, None);
    };
    let state = match parsed.state.as_str() {
        "notInstalled" => TunInstallation::NotInstalled,
        "updateRequired" => TunInstallation::UpdateRequired,
        "installed" => TunInstallation::Installed,
        _ => return (TunInstallation::Unavailable, None),
    };
    if state == TunInstallation::Installed {
        if let Some(raw_path) = parsed.path {
            let exe = PathBuf::from(raw_path);
            let name_ok = exe
                .file_name()
                .and_then(|n| n.to_str())
                .is_some_and(|n| n == helper_name());
            if exe.is_absolute() && name_ok {
                return (state, Some(exe));
            }
        }
        return (TunInstallation::Unavailable, None);
    }
    (state, None)
}

#[cfg(target_os = "macos")]
pub(crate) async fn inspect_installation_sync() -> TunInstallation {
    inspect_installation_detail().await.0
}

fn installation_failure_message(action: &str, exit_code: Option<i32>, stderr: &str) -> String {
    let is_install = action != "uninstall";
    let auth_incomplete = match exit_code {
        None => true,
        Some(1223 | 1224) if cfg!(target_os = "windows") => true,
        Some(126 | 127) if cfg!(target_os = "linux") => true,
        Some(code) if cfg!(target_os = "macos") && code != 0 => {
            stderr.contains("(-128)") || stderr.to_ascii_lowercase().contains("user canceled")
        }
        _ => false,
    };
    if cfg!(target_os = "macos") {
        if auth_incomplete {
            return "网络助手授权未完成，请重试".into();
        }
        return if is_install {
            "网络助手安装失败，请检查系统权限后重试"
        } else {
            "网络助手卸载失败，请先停止系统代理和虚拟网卡"
        }
        .into();
    }
    if auth_incomplete {
        return if is_install {
            "虚拟网卡安装未完成，请确认管理员授权后重试"
        } else {
            "虚拟网卡卸载未完成，请确认管理员授权后重试"
        }
        .into();
    }
    if is_install {
        "虚拟网卡安装失败，请检查系统权限或安全软件后重试"
    } else {
        "虚拟网卡卸载失败，请检查是否有程序占用后重试"
    }
    .into()
}

#[cfg(target_os = "macos")]
fn mac_helper_prompt(uninstall: bool, language_code: &str) -> &'static str {
    let lower = language_code.trim().to_ascii_lowercase();
    if lower.starts_with("en") {
        if uninstall {
            "PagaShell needs to uninstall the Network Helper."
        } else {
            "PagaShell needs to install or update the Network Helper so system proxy and virtual adapter work without repeated prompts."
        }
    } else if lower.contains("tw") || lower.contains("hant") || lower.contains("hk") {
        if uninstall {
            "PagaShell 需要解除安裝網路助手。"
        } else {
            "PagaShell 需要安裝或更新網路助手，之後開啟系統代理和虛擬網路卡無需重複授權。"
        }
    } else if uninstall {
        "PagaShell 需要卸载网络助手。"
    } else {
        "PagaShell 需要安装或更新网络助手，之后开启系统代理和虚拟网卡无需重复授权。"
    }
}

#[cfg(target_os = "macos")]
pub(crate) async fn run_mac_helper_install_action(action: &str) -> Result<(), SystemProxyError> {
    run_mac_helper_install_action_with_lang(action, "zh_CN").await
}

#[cfg(target_os = "macos")]
pub(crate) async fn run_mac_helper_install_action_with_lang(
    action: &str,
    language_code: &str,
) -> Result<(), SystemProxyError> {
    if !matches!(action, "install" | "install-proxy" | "uninstall") {
        return Err(SystemProxyError::new(
            "proxy_permission",
            "网络助手授权未完成，请重试",
        ));
    }
    let Some(bundled) = bundled_helper_path() else {
        return Err(SystemProxyError::new(
            "tun_unavailable",
            "当前构建缺少网络助手",
        ));
    };
    const APPLESCRIPT: &str = "on run argv\n\
        set commandText to quoted form of item 1 of argv & \" \" & quoted form of item 2 of argv\n\
        do shell script commandText with prompt (item 3 of argv) with administrator privileges\n\
        end run";
    let expected = if action == "uninstall" {
        TunInstallation::NotInstalled
    } else {
        TunInstallation::Installed
    };
    let out = tokio::process::Command::new("/usr/bin/osascript")
        .arg("-e")
        .arg(APPLESCRIPT)
        .arg(&bundled)
        .arg(action)
        .arg(mac_helper_prompt(action == "uninstall", language_code))
        .output()
        .await;
    match out {
        Ok(output) => {
            let exit_code = output.status.code();
            let stderr = String::from_utf8_lossy(&output.stderr);
            if output.status.success() && inspect_installation_detail().await.0 == expected {
                return Ok(());
            }
            Err(SystemProxyError::new(
                "tun_install_failed",
                installation_failure_message(action, exit_code, &stderr),
            ))
        }
        Err(_) => Err(SystemProxyError::new(
            "tun_install_failed",
            installation_failure_message(action, None, ""),
        )),
    }
}

#[cfg(not(target_os = "macos"))]
async fn launch_elevated_helper(
    helper: &Path,
    args: &[String],
    pipe_output: bool,
) -> Result<tokio::process::Child, SystemProxyError> {
    #[cfg(target_os = "windows")]
    {
        use std::process::Stdio;
        const CREATE_NO_WINDOW: u32 = 0x0800_0000;
        let out_io = || {
            if pipe_output {
                Stdio::piped()
            } else {
                Stdio::null()
            }
        };
        let mut cmd = tokio::process::Command::new(helper);
        cmd.arg("request-elevation")
            .creation_flags(CREATE_NO_WINDOW)
            .stdin(Stdio::piped())
            .stdout(out_io())
            .stderr(out_io());
        let mut child = cmd
            .spawn()
            .map_err(|_| super::proxy_os::map_proxy_error_code("proxy_failed"))?;
        if let Some(mut stdin) = child.stdin.take() {
            let payload = serde_json::to_vec(args).unwrap_or_default();
            let _ = stdin.write_all(&payload).await;
            let _ = stdin.shutdown().await;
        }
        Ok(child)
    }
    #[cfg(target_os = "linux")]
    {
        use std::process::Stdio;
        let out_io = || {
            if pipe_output {
                Stdio::piped()
            } else {
                Stdio::null()
            }
        };
        let child = tokio::process::Command::new("/usr/bin/pkexec")
            .arg(helper)
            .args(args)
            .stdin(Stdio::null())
            .stdout(out_io())
            .stderr(out_io())
            .spawn()
            .map_err(|_| super::proxy_os::map_proxy_error_code("proxy_failed"))?;
        Ok(child)
    }
    #[cfg(not(any(target_os = "windows", target_os = "linux")))]
    {
        let _ = (helper, args, pipe_output);
        Err(super::proxy_os::map_proxy_error_code("proxy_unsupported"))
    }
}

#[cfg(target_os = "macos")]
async fn launch_elevated_helper(
    _helper: &Path,
    _args: &[String],
    _pipe_output: bool,
) -> Result<tokio::process::Child, SystemProxyError> {
    Err(super::proxy_os::map_proxy_error_code("proxy_permission"))
}

pub(crate) fn local_interface_addresses() -> Vec<IpAddr> {
    let mut result = Vec::new();
    let mut seen = HashSet::new();

    #[cfg(unix)]
    unsafe {
        let mut ifap: *mut libc::ifaddrs = std::ptr::null_mut();
        if libc::getifaddrs(&mut ifap) == 0 {
            let mut cur = ifap;
            while !cur.is_null() {
                let addr_ptr = (*cur).ifa_addr;
                if !addr_ptr.is_null() {
                    let family = i32::from((*addr_ptr).sa_family);
                    let ip = if family == libc::AF_INET {
                        let sin = &*(addr_ptr as *const libc::sockaddr_in);
                        let bytes = sin.sin_addr.s_addr.to_ne_bytes();
                        Some(IpAddr::V4(Ipv4Addr::from(bytes)))
                    } else if family == libc::AF_INET6 {
                        let sin6 = &*(addr_ptr as *const libc::sockaddr_in6);
                        Some(IpAddr::V6(std::net::Ipv6Addr::from(sin6.sin6_addr.s6_addr)))
                    } else {
                        None
                    };
                    if let Some(ip) = ip {
                        if !ip.is_loopback() && seen.insert(ip) {
                            result.push(ip);
                        }
                    }
                }
                cur = (*cur).ifa_next;
            }
            libc::freeifaddrs(ifap);
        }
    }

    #[cfg(windows)]
    {
        for (bind_addr, probe_target) in [
            ("0.0.0.0:0", "192.0.2.1:80"),
            ("[::]:0", "[2001:db8::1]:80"),
        ] {
            if let Ok(sock) = std::net::UdpSocket::bind(bind_addr) {
                if sock.connect(probe_target).is_ok() {
                    if let Ok(local) = sock.local_addr() {
                        let ip = local.ip();
                        if !ip.is_loopback() && !ip.is_unspecified() && seen.insert(ip) {
                            result.push(ip);
                        }
                    }
                }
            }
        }
    }

    let _ = &mut seen;
    result
}

pub(crate) async fn resolve_control_hosts(
    plan: &TunPlan,
    raw_hosts: &[String],
    existing_pinned: &HashMap<String, Vec<IpAddr>>,
    keep_control_addresses: bool,
) -> Result<HashMap<String, Vec<IpAddr>>, SystemProxyError> {
    let mut hosts = Vec::new();
    let mut seen = HashSet::new();
    for raw in raw_hosts {
        let host = normalize_control_hostname(raw);
        if !host.is_empty() && seen.insert(host.clone()) {
            hosts.push(host);
        }
    }

    if hosts.len() > MAX_CONTROL_HOSTS {
        return Err(SystemProxyError::new("tun_control", tun_message("control")));
    }

    if hosts.iter().any(|h| plan.captures(h)) {
        return Err(SystemProxyError::new("tun_loop", tun_message("loop")));
    }

    if keep_control_addresses {
        if hosts.len() != existing_pinned.len()
            || !hosts.iter().all(|h| existing_pinned.contains_key(h))
        {
            return Err(SystemProxyError::new("tun_control", tun_message("control")));
        }
        if existing_pinned
            .values()
            .flatten()
            .any(|ip| plan.captures(&ip.to_string()))
        {
            return Err(SystemProxyError::new("tun_loop", tun_message("loop")));
        }
        return Ok(existing_pinned.clone());
    }

    let mut pinned = HashMap::new();
    let mut unique_ips = HashSet::new();
    for host in hosts {
        let ips = resolve_single_control_host(&host).await;
        if ips.is_empty() {
            return Err(SystemProxyError::new("tun_control", tun_message("control")));
        }
        for ip in &ips {
            unique_ips.insert(*ip);
            if plan.captures(&ip.to_string()) {
                return Err(SystemProxyError::new("tun_loop", tun_message("loop")));
            }
        }
        pinned.insert(host, ips);
    }
    if unique_ips.len() > MAX_CONTROL_IPS {
        return Err(SystemProxyError::new("tun_control", tun_message("control")));
    }
    Ok(pinned)
}

async fn resolve_single_control_host(host: &str) -> Vec<IpAddr> {
    if let Ok(ip) = host.parse::<IpAddr>() {
        return vec![ip];
    }
    let Ok(Ok(iter)) =
        tokio::time::timeout(Duration::from_secs(2), tokio::net::lookup_host((host, 0))).await
    else {
        return Vec::new();
    };
    let mut out = Vec::new();
    let mut seen = HashSet::new();
    for addr in iter {
        if seen.insert(addr.ip()) {
            out.push(addr.ip());
        }
    }
    out
}

pub(crate) trait ProxyTunLeaseHandle: Send + Sync {
    fn prepare_control_hosts<'a>(
        &'a self,
        hosts: &'a [String],
    ) -> BoxFuture<'a, Result<HashMap<String, Vec<IpAddr>>, SystemProxyError>>;

    fn enable(&self, cancel: CancellationToken) -> BoxFuture<'_, Result<(), SystemProxyError>>;

    fn reconfigure<'a>(
        &'a self,
        spec: &'a TunRoutingSpec,
        control_hosts: &'a [String],
    ) -> BoxFuture<'a, Result<HashMap<String, Vec<IpAddr>>, SystemProxyError>>;

    fn restore(&self) -> BoxFuture<'_, Result<(), SystemProxyError>>;

    fn subscribe_done(&self) -> watch::Receiver<bool>;
}

pub(crate) trait ProxyTunBackend: Send + Sync {
    fn is_supported(&self) -> bool;
    fn exact_dns(&self) -> bool;
    fn inspect_installation(&self) -> BoxFuture<'_, TunInstallation>;
    fn install(&self, language_code: String) -> BoxFuture<'_, Result<(), SystemProxyError>>;
    fn uninstall(&self, language_code: String) -> BoxFuture<'_, Result<(), SystemProxyError>>;
    fn prepare_global<'a>(
        &'a self,
        spec: &'a TunRoutingSpec,
        language_code: String,
    ) -> BoxFuture<'a, Result<Arc<dyn ProxyTunLeaseHandle>, SystemProxyError>>;
}

pub(crate) struct DesktopProxyTunBackend;

impl DesktopProxyTunBackend {
    pub(crate) fn shared() -> Arc<dyn ProxyTunBackend> {
        Arc::new(Self)
    }
}

impl ProxyTunBackend for DesktopProxyTunBackend {
    fn is_supported(&self) -> bool {
        cfg!(any(
            target_os = "macos",
            target_os = "windows",
            target_os = "linux"
        ))
    }

    fn exact_dns(&self) -> bool {
        cfg!(target_os = "windows")
    }

    fn inspect_installation(&self) -> BoxFuture<'_, TunInstallation> {
        Box::pin(async { inspect_installation_detail().await.0 })
    }

    fn install(&self, language_code: String) -> BoxFuture<'_, Result<(), SystemProxyError>> {
        Box::pin(async move {
            change_installation("install", TunInstallation::Installed, &language_code).await
        })
    }

    fn uninstall(&self, language_code: String) -> BoxFuture<'_, Result<(), SystemProxyError>> {
        Box::pin(async move {
            change_installation("uninstall", TunInstallation::NotInstalled, &language_code).await
        })
    }

    fn prepare_global<'a>(
        &'a self,
        spec: &'a TunRoutingSpec,
        language_code: String,
    ) -> BoxFuture<'a, Result<Arc<dyn ProxyTunLeaseHandle>, SystemProxyError>> {
        Box::pin(async move {
            let plan = TunPlan::from_spec(spec, self.exact_dns())?;
            let (state, executable) = inspect_installation_detail().await;
            #[cfg(target_os = "macos")]
            {
                match state {
                    TunInstallation::Installed => {}
                    TunInstallation::UpdateRequired => {
                        run_mac_helper_install_action_with_lang("install", &language_code).await?;
                    }
                    TunInstallation::NotInstalled => {
                        return Err(SystemProxyError::new(
                            "tun_not_installed",
                            "请先安装网络助手",
                        ));
                    }
                    TunInstallation::Unavailable => {
                        return Err(SystemProxyError::new(
                            "tun_unavailable",
                            "当前构建缺少网络助手",
                        ));
                    }
                }
                let _ = (executable, &language_code);
                let lease = DesktopTunLeaseImpl::mac_os(plan, None);
                Ok(lease as Arc<dyn ProxyTunLeaseHandle>)
            }
            #[cfg(not(target_os = "macos"))]
            {
                let _ = &language_code;
                let helper = match (state, executable) {
                    (TunInstallation::Installed, Some(helper)) => helper,
                    (TunInstallation::Unavailable, _) => {
                        return Err(SystemProxyError::new(
                            "tun_unavailable",
                            "当前构建缺少虚拟网卡组件",
                        ));
                    }
                    (TunInstallation::UpdateRequired, _) => {
                        return Err(SystemProxyError::new(
                            "tun_not_installed",
                            "请先更新虚拟网卡组件",
                        ));
                    }
                    _ => {
                        return Err(SystemProxyError::new(
                            "tun_not_installed",
                            "请先安装虚拟网卡组件",
                        ));
                    }
                };
                let lease = DesktopTunLeaseImpl::elevated(plan, helper, self.exact_dns());
                Ok(lease as Arc<dyn ProxyTunLeaseHandle>)
            }
        })
    }
}

async fn change_installation(
    action: &str,
    expected: TunInstallation,
    language_code: &str,
) -> Result<(), SystemProxyError> {
    if inspect_installation_detail().await.0 == TunInstallation::Unavailable {
        return Err(SystemProxyError::new(
            "tun_unavailable",
            "当前构建缺少虚拟网卡组件",
        ));
    }
    #[cfg(target_os = "macos")]
    {
        let _ = expected;
        run_mac_helper_install_action_with_lang(action, language_code).await
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = language_code;
        let Some(bundled) = bundled_helper_path() else {
            return Err(SystemProxyError::new(
                "tun_unavailable",
                "当前构建缺少虚拟网卡组件",
            ));
        };
        let Ok(child) = launch_elevated_helper(&bundled, &[action.to_owned()], true).await else {
            return Err(SystemProxyError::new(
                "tun_install_failed",
                installation_failure_message(action, None, ""),
            ));
        };
        let Ok(output) = child.wait_with_output().await else {
            return Err(SystemProxyError::new(
                "tun_install_failed",
                installation_failure_message(action, None, ""),
            ));
        };
        let exit_code = output.status.code();
        let stderr = String::from_utf8_lossy(&output.stderr);
        if output.status.success() && inspect_installation_detail().await.0 == expected {
            return Ok(());
        }
        Err(SystemProxyError::new(
            "tun_install_failed",
            installation_failure_message(action, exit_code, &stderr),
        ))
    }
}

#[derive(Clone)]
enum TunTransport {
    #[cfg(any(target_os = "macos", all(unix, test)))]
    MacSocket(PathBuf),
    ElevatedHelper(PathBuf),
}

type WriterHandle = Arc<Mutex<Option<Box<dyn AsyncWrite + Unpin + Send>>>>;

struct AttemptState {
    id: u64,
    recovery: bool,
    app_token: String,
    authenticated: bool,
    writer: WriterHandle,
    result_tx: Option<oneshot::Sender<String>>,
    reader_task: Option<tokio::task::JoinHandle<()>>,
    bootstrap_task: Option<tokio::task::JoinHandle<()>>,
}

struct TunLeaseInner {
    plan: TunPlan,
    pinned: HashMap<String, Vec<IpAddr>>,
    requested: bool,
    stopping: bool,
    activation_sent: bool,
    ready: bool,
    cleaned: bool,
    attempt_seq: u64,
    attempt: Option<AttemptState>,
    stop_tx: Option<oneshot::Sender<bool>>,
    reconfigure_tx: Option<oneshot::Sender<String>>,
}

pub(crate) struct DesktopTunLeaseImpl {
    self_ref: Weak<Self>,
    lease_id: String,
    exact_dns: bool,
    transport: TunTransport,
    inner: Arc<Mutex<TunLeaseInner>>,
    op_lock: Mutex<()>,
    reconfigure_lock: Mutex<()>,
    restore_lock: Mutex<()>,
    done_tx: watch::Sender<bool>,
}

impl DesktopTunLeaseImpl {
    #[cfg(any(target_os = "macos", all(unix, test)))]
    pub(crate) fn mac_os(plan: TunPlan, socket_override: Option<PathBuf>) -> Arc<Self> {
        let path = socket_override.unwrap_or_else(|| PathBuf::from(MAC_NETWORK_SOCKET_PATH));
        Self::new_with_transport(plan, false, TunTransport::MacSocket(path))
    }

    #[cfg_attr(target_os = "macos", allow(dead_code))]
    pub(crate) fn elevated(plan: TunPlan, helper: PathBuf, exact_dns: bool) -> Arc<Self> {
        Self::new_with_transport(plan, exact_dns, TunTransport::ElevatedHelper(helper))
    }

    fn new_with_transport(plan: TunPlan, exact_dns: bool, transport: TunTransport) -> Arc<Self> {
        let (done_tx, _) = watch::channel(false);
        Arc::new_cyclic(|weak| Self {
            self_ref: weak.clone(),
            lease_id: random_hex_48(),
            exact_dns,
            transport,
            inner: Arc::new(Mutex::new(TunLeaseInner {
                plan,
                pinned: HashMap::new(),
                requested: false,
                stopping: false,
                activation_sent: false,
                ready: false,
                cleaned: false,
                attempt_seq: 0,
                attempt: None,
                stop_tx: None,
                reconfigure_tx: None,
            })),
            op_lock: Mutex::new(()),
            reconfigure_lock: Mutex::new(()),
            restore_lock: Mutex::new(()),
            done_tx,
        })
    }

    fn self_arc(&self) -> Option<Arc<Self>> {
        self.self_ref.upgrade()
    }

    fn build_payload(
        lease_id: &str,
        app_token: &str,
        plan: &TunPlan,
        pinned: &HashMap<String, Vec<IpAddr>>,
        restore: bool,
    ) -> serde_json::Value {
        let mut control_ips = Vec::new();
        let mut seen_ips = HashSet::new();
        for ips in pinned.values() {
            for ip in ips {
                let s = ip.to_string();
                if seen_ips.insert(s.clone()) {
                    control_ips.push(s);
                }
            }
        }
        let control_hosts: Vec<String> = pinned.keys().cloned().collect();
        serde_json::json!({
            "token": app_token,
            "id": lease_id,
            "restore": restore,
            "standaloneRules": plan.standalone_rules,
            "global": plan.global,
            "routes": plan.routes(),
            "exact": plan.exact,
            "suffix": plan.suffix,
            "port": plan.port,
            "controlIps": control_ips,
            "controlHosts": control_hosts,
        })
    }

    async fn open_attempt(self: &Arc<Self>, recovery: bool) -> oneshot::Receiver<String> {
        let (result_tx, result_rx) = oneshot::channel::<String>();
        let worker_token = random_hex_48();
        let app_token = random_hex_48();
        let writer: WriterHandle = Arc::new(Mutex::new(None));

        let attempt_id = {
            let mut guard = self.inner.lock().await;
            guard.attempt_seq += 1;
            let id = guard.attempt_seq;
            guard.attempt = Some(AttemptState {
                id,
                recovery,
                app_token: app_token.clone(),
                authenticated: false,
                writer: writer.clone(),
                result_tx: Some(result_tx),
                reader_task: None,
                bootstrap_task: None,
            });
            id
        };

        let this = self.clone();
        let transport = self.transport.clone();
        tokio::spawn(async move {
            this.drive_open_attempt(
                attempt_id,
                recovery,
                transport,
                worker_token,
                app_token,
                writer,
            )
            .await;
        });

        result_rx
    }

    async fn drive_open_attempt(
        self: Arc<Self>,
        attempt_id: u64,
        recovery: bool,
        transport: TunTransport,
        worker_token: String,
        app_token: String,
        writer_slot: WriterHandle,
    ) {
        if !self.accepts_attempt(attempt_id).await {
            return;
        }
        match transport {
            #[cfg(any(target_os = "macos", all(unix, test)))]
            TunTransport::MacSocket(sock_path) => {
                let Ok(Ok(stream)) = tokio::time::timeout(
                    Duration::from_secs(5),
                    tokio::net::UnixStream::connect(&sock_path),
                )
                .await
                else {
                    self.complete_attempt_result(attempt_id, "network-helper")
                        .await;
                    return;
                };
                if !self.accepts_attempt(attempt_id).await {
                    return;
                }
                let (read_half, write_half) = stream.into_split();
                let mut boxed_write: Box<dyn AsyncWrite + Unpin + Send> = Box::new(write_half);
                let init_line = format!(
                    "{}\n",
                    serde_json::json!({ "tun": [worker_token, app_token] })
                );
                if boxed_write.write_all(init_line.as_bytes()).await.is_err() {
                    self.complete_attempt_result(attempt_id, "network-helper")
                        .await;
                    return;
                }
                self.attach_worker_io(
                    attempt_id,
                    recovery,
                    true,
                    false,
                    worker_token,
                    writer_slot,
                    Box::new(BufReader::new(read_half)),
                    boxed_write,
                )
                .await;
            }
            TunTransport::ElevatedHelper(helper_path) => {
                let Ok(listener) = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await else {
                    self.complete_attempt_result(attempt_id, "failed").await;
                    return;
                };
                let Ok(addr) = listener.local_addr() else {
                    self.complete_attempt_result(attempt_id, "failed").await;
                    return;
                };
                if !self.accepts_attempt(attempt_id).await {
                    return;
                }
                let args = vec![
                    addr.port().to_string(),
                    worker_token.clone(),
                    app_token.clone(),
                ];
                let Ok(mut child) = launch_elevated_helper(&helper_path, &args, false).await else {
                    self.complete_attempt_result(attempt_id, "failed").await;
                    return;
                };
                let this_wait = self.clone();
                let bootstrap_task = tokio::spawn(async move {
                    let child_wait = async move { child.wait().await.ok().and_then(|s| s.code()) };
                    match bootstrap_elevated_connection(
                        listener,
                        child_wait,
                        worker_token.clone(),
                        cfg!(target_os = "windows"),
                    )
                    .await
                    {
                        BootstrapOutcome::Authenticated { reader, writer } => {
                            this_wait
                                .attach_worker_io(
                                    attempt_id,
                                    recovery,
                                    false,
                                    true,
                                    worker_token,
                                    writer_slot,
                                    reader,
                                    writer,
                                )
                                .await;
                        }
                        BootstrapOutcome::Failed(code) => {
                            this_wait.complete_attempt_result(attempt_id, code).await;
                        }
                    }
                });
                let mut guard = self.inner.lock().await;
                if let Some(att) = guard.attempt.as_mut().filter(|a| a.id == attempt_id) {
                    att.bootstrap_task = Some(bootstrap_task);
                }
            }
        }
    }

    async fn accepts_attempt(&self, attempt_id: u64) -> bool {
        let guard = self.inner.lock().await;
        guard
            .attempt
            .as_ref()
            .is_some_and(|a| a.id == attempt_id && (!guard.stopping || a.recovery))
    }

    async fn complete_attempt_result(&self, attempt_id: u64, status: &str) {
        let mut guard = self.inner.lock().await;
        if let Some(att) = guard.attempt.as_mut().filter(|a| a.id == attempt_id) {
            if let Some(tx) = att.result_tx.take() {
                let _ = tx.send(status.to_owned());
            }
        }
    }

    async fn send_authenticated_payload(
        &self,
        attempt_id: u64,
        recovery: bool,
        writer_slot: &WriterHandle,
    ) -> bool {
        let payload_line = {
            let mut guard = self.inner.lock().await;
            let (app_token, is_recovery) = {
                let Some(att) = guard.attempt.as_mut().filter(|a| a.id == attempt_id) else {
                    return false;
                };
                att.authenticated = true;
                (att.app_token.clone(), att.recovery)
            };
            if !is_recovery {
                guard.activation_sent = true;
            }
            let payload = Self::build_payload(
                &self.lease_id,
                &app_token,
                &guard.plan,
                &guard.pinned,
                recovery,
            );
            format!("{payload}\n")
        };
        let mut wg = writer_slot.lock().await;
        if let Some(w) = wg.as_mut() {
            w.write_all(payload_line.as_bytes()).await.is_ok()
        } else {
            false
        }
    }

    #[allow(clippy::too_many_arguments)]
    async fn attach_worker_io(
        self: &Arc<Self>,
        attempt_id: u64,
        recovery: bool,
        is_mac_socket: bool,
        pre_authenticated: bool,
        worker_token: String,
        writer_slot: WriterHandle,
        mut reader: Box<dyn tokio::io::AsyncBufRead + Unpin + Send>,
        write_half: Box<dyn AsyncWrite + Unpin + Send>,
    ) {
        {
            if !self.accepts_attempt(attempt_id).await {
                return;
            }
            *writer_slot.lock().await = Some(write_half);
        }

        let this = self.clone();
        let reader_task = tokio::spawn(async move {
            let mut line = String::new();
            let mut authenticated = false;

            if pre_authenticated {
                authenticated = true;
                if this
                    .send_authenticated_payload(attempt_id, recovery, &writer_slot)
                    .await
                {
                    loop {
                        line.clear();
                        let n = match reader.read_line(&mut line).await {
                            Ok(n) => n,
                            Err(_) => break,
                        };
                        if n == 0 {
                            break;
                        }
                        let text = line.trim_end_matches(['\r', '\n']);
                        this.handle_line(attempt_id, recovery, text).await;
                    }
                }
            } else {
                loop {
                    line.clear();
                    let n = match reader.read_line(&mut line).await {
                        Ok(n) => n,
                        Err(_) => break,
                    };
                    if n == 0 {
                        break;
                    }
                    let text = line.trim_end_matches(['\r', '\n']);
                    if !authenticated {
                        if !this.accepts_attempt(attempt_id).await || text != worker_token {
                            break;
                        }
                        authenticated = true;
                        if !this
                            .send_authenticated_payload(attempt_id, recovery, &writer_slot)
                            .await
                        {
                            break;
                        }
                        continue;
                    }

                    this.handle_line(attempt_id, recovery, text).await;
                }
            }

            // Disconnected
            *writer_slot.lock().await = None;
            this.handle_disconnect(attempt_id, authenticated, is_mac_socket)
                .await;
        });

        let mut guard = self.inner.lock().await;
        if let Some(att) = guard.attempt.as_mut().filter(|a| a.id == attempt_id) {
            att.reader_task = Some(reader_task);
        }
    }

    async fn handle_line(&self, attempt_id: u64, recovery: bool, line: &str) {
        let mut notify_done = false;
        {
            let mut guard = self.inner.lock().await;
            if guard.attempt.as_ref().is_none_or(|a| a.id != attempt_id) {
                return;
            }
            if recovery {
                if let Some(tx) = guard.attempt.as_mut().and_then(|a| a.result_tx.take()) {
                    let _ = tx.send(line.to_owned());
                }
                return;
            }
            if line == "reconfigured" || line.starts_with("reconfigure-failed:") {
                if let Some(tx) = guard.reconfigure_tx.take() {
                    let _ = tx.send(line.to_owned());
                }
                return;
            }
            match line {
                "ready" => {
                    guard.ready = true;
                    if let Some(tx) = guard.attempt.as_mut().and_then(|a| a.result_tx.take()) {
                        let _ = tx.send("ready".into());
                    }
                }
                "rejected" => {
                    guard.cleaned = true;
                    if let Some(tx) = guard.attempt.as_mut().and_then(|a| a.result_tx.take()) {
                        let _ = tx.send("failed".into());
                    }
                    if let Some(tx) = guard.reconfigure_tx.take() {
                        let _ = tx.send("reconfigure-failed:failed".into());
                    }
                    if let Some(tx) = guard.stop_tx.take() {
                        let _ = tx.send(true);
                    }
                }
                "stopped" => {
                    guard.cleaned = true;
                    if let Some(tx) = guard.attempt.as_mut().and_then(|a| a.result_tx.take()) {
                        let _ = tx.send("failed".into());
                    }
                    if let Some(tx) = guard.reconfigure_tx.take() {
                        let _ = tx.send("reconfigure-failed:failed".into());
                    }
                    if let Some(tx) = guard.stop_tx.take() {
                        let _ = tx.send(true);
                    }
                    notify_done = guard.ready && !guard.stopping;
                }
                "restore-failed" => {
                    if let Some(tx) = guard.attempt.as_mut().and_then(|a| a.result_tx.take()) {
                        let _ = tx.send("failed".into());
                    }
                    if let Some(tx) = guard.reconfigure_tx.take() {
                        let _ = tx.send("reconfigure-failed:failed".into());
                    }
                    if let Some(tx) = guard.stop_tx.take() {
                        let _ = tx.send(false);
                    }
                    notify_done = guard.ready && !guard.stopping;
                }
                "driver" | "conflict" | "dns" | "proxy-bypass" | "failed" => {
                    if let Some(tx) = guard.attempt.as_mut().and_then(|a| a.result_tx.take()) {
                        let _ = tx.send(line.to_owned());
                    }
                }
                _ => {}
            }
        }
        if notify_done {
            let _ = self.done_tx.send(true);
        }
    }

    async fn handle_disconnect(&self, attempt_id: u64, authenticated: bool, is_mac_socket: bool) {
        let notify_done = {
            let mut guard = self.inner.lock().await;
            if guard.attempt.as_ref().is_none_or(|a| a.id != attempt_id) {
                return;
            }
            if !authenticated {
                if is_mac_socket {
                    if let Some(tx) = guard.attempt.as_mut().and_then(|a| a.result_tx.take()) {
                        let _ = tx.send("network-helper".into());
                    }
                }
                return;
            }
            if let Some(tx) = guard.attempt.as_mut().and_then(|a| a.result_tx.take()) {
                let _ = tx.send("failed".into());
            }
            if let Some(tx) = guard.reconfigure_tx.take() {
                let _ = tx.send("reconfigure-failed:failed".into());
            }
            let cleaned = guard.cleaned;
            if let Some(tx) = guard.stop_tx.take() {
                let _ = tx.send(cleaned);
            }
            guard.ready && !guard.stopping
        };
        if notify_done {
            let _ = self.done_tx.send(true);
        }
    }

    async fn write_to_current_attempt(&self, line: &str) -> bool {
        let writer = {
            let guard = self.inner.lock().await;
            guard.attempt.as_ref().map(|a| a.writer.clone())
        };
        let Some(writer) = writer else {
            return false;
        };
        let mut wg = writer.lock().await;
        if let Some(w) = wg.as_mut() {
            w.write_all(line.as_bytes()).await.is_ok()
        } else {
            false
        }
    }

    async fn close_current_attempt(&self) {
        let att = {
            let mut guard = self.inner.lock().await;
            guard.attempt.take()
        };
        if let Some(mut att) = att {
            *att.writer.lock().await = None;
            if let Some(h) = att.reader_task.take() {
                h.abort();
            }
            if let Some(h) = att.bootstrap_task.take() {
                h.abort();
            }
        }
    }
}

impl ProxyTunLeaseHandle for DesktopTunLeaseImpl {
    fn prepare_control_hosts<'a>(
        &'a self,
        hosts: &'a [String],
    ) -> BoxFuture<'a, Result<HashMap<String, Vec<IpAddr>>, SystemProxyError>> {
        Box::pin(async move {
            let (plan, existing) = {
                let guard = self.inner.lock().await;
                (guard.plan.clone(), guard.pinned.clone())
            };
            let resolved = resolve_control_hosts(&plan, hosts, &existing, false).await?;
            self.inner.lock().await.pinned = resolved.clone();
            Ok(resolved)
        })
    }

    fn enable(&self, cancel: CancellationToken) -> BoxFuture<'_, Result<(), SystemProxyError>> {
        Box::pin(async move {
            let _op = self.op_lock.lock().await;
            {
                let mut guard = self.inner.lock().await;
                if guard.requested || guard.stopping {
                    return Err(SystemProxyError::new(
                        "tun_start_failed",
                        "无法启动虚拟网卡",
                    ));
                }
                guard.requested = true;
            }
            let Some(self_arc) = self.self_arc() else {
                return Err(SystemProxyError::new(
                    "tun_start_failed",
                    "无法启动虚拟网卡",
                ));
            };
            let rx = self_arc.open_attempt(false).await;
            let status = tokio::select! {
                _ = cancel.cancelled() => "cancelled".to_owned(),
                res = tokio::time::timeout(Duration::from_secs(75), rx) => match res {
                    Ok(Ok(s)) => s,
                    Ok(Err(_)) => "failed".to_owned(),
                    Err(_) => "timeout".to_owned(),
                }
            };
            if status != "ready" {
                return Err(SystemProxyError::new(
                    "tun_start_failed",
                    tun_message(&status),
                ));
            }
            Ok(())
        })
    }

    fn reconfigure<'a>(
        &'a self,
        spec: &'a TunRoutingSpec,
        control_hosts: &'a [String],
    ) -> BoxFuture<'a, Result<HashMap<String, Vec<IpAddr>>, SystemProxyError>> {
        Box::pin(async move {
            let _reconf = self.reconfigure_lock.lock().await;
            let (prev_plan, prev_pinned) = {
                let guard = self.inner.lock().await;
                if !guard.ready || guard.stopping || guard.cleaned {
                    return Err(SystemProxyError::new("tun_not_running", "虚拟网卡未运行"));
                }
                (guard.plan.clone(), guard.pinned.clone())
            };
            let next_plan = TunPlan::from_spec(spec, self.exact_dns)?;
            if next_plan.port != prev_plan.port {
                return Err(SystemProxyError::new(
                    "tun_port_immutable",
                    "虚拟网卡运行中无法变更代理端口",
                ));
            }
            let next_pinned = resolve_control_hosts(
                &next_plan,
                control_hosts,
                &prev_pinned,
                spec.keep_control_addresses,
            )
            .await?;
            let (line, rx) = {
                let mut guard = self.inner.lock().await;
                let Some(att) = guard.attempt.as_ref() else {
                    return Err(SystemProxyError::new("tun_not_running", "虚拟网卡未运行"));
                };
                if !att.authenticated || guard.stopping {
                    return Err(SystemProxyError::new("tun_not_running", "虚拟网卡未运行"));
                }
                let payload = Self::build_payload(
                    &self.lease_id,
                    &att.app_token,
                    &next_plan,
                    &next_pinned,
                    false,
                );
                let (tx, rx) = oneshot::channel();
                guard.reconfigure_tx = Some(tx);
                (format!("reconfigure {payload}\n"), rx)
            };
            if !self.write_to_current_attempt(&line).await {
                let _ = self.inner.lock().await.reconfigure_tx.take();
                return Err(SystemProxyError::new(
                    "tun_reconfigure_failed",
                    tun_message("reconfigure-failed:failed"),
                ));
            }
            let status = tokio::time::timeout(Duration::from_secs(50), rx)
                .await
                .map_or_else(
                    |_| "reconfigure-failed:timeout".to_owned(),
                    |r| r.unwrap_or_else(|_| "reconfigure-failed:failed".to_owned()),
                );
            if status != "reconfigured" {
                let code = match status.strip_prefix("reconfigure-failed:") {
                    Some("invalid" | "failed") => status.as_str(),
                    Some(rest) => rest,
                    None => status.as_str(),
                };
                return Err(SystemProxyError::new(
                    "tun_reconfigure_failed",
                    tun_message(code),
                ));
            }
            let mut guard = self.inner.lock().await;
            guard.plan = next_plan;
            guard.pinned = next_pinned.clone();
            Ok(next_pinned)
        })
    }

    fn restore(&self) -> BoxFuture<'_, Result<(), SystemProxyError>> {
        Box::pin(async move {
            let _restore = self.restore_lock.lock().await;
            let mut stop_rx = None;
            {
                let mut guard = self.inner.lock().await;
                guard.stopping = true;
                if let Some(tx) = guard.reconfigure_tx.take() {
                    let _ = tx.send("reconfigure-failed:cancelled".into());
                }
                if let Some(tx) = guard.attempt.as_mut().and_then(|a| a.result_tx.take()) {
                    let _ = tx.send("cancelled".into());
                }
                if !guard.cleaned
                    && guard.activation_sent
                    && guard.attempt.as_ref().is_some_and(|a| a.authenticated)
                {
                    let (tx, rx) = oneshot::channel();
                    guard.stop_tx = Some(tx);
                    stop_rx = Some(rx);
                }
            }
            if let Some(rx) = stop_rx {
                if !self.write_to_current_attempt("stop\n").await {
                    let _ = self.inner.lock().await.stop_tx.take();
                } else {
                    match tokio::time::timeout(Duration::from_secs(15), rx).await {
                        Ok(Ok(true)) => {}
                        Ok(Ok(false)) => {
                            let socket_still_open = {
                                let guard = self.inner.lock().await;
                                if let Some(att) = guard.attempt.as_ref() {
                                    att.writer.lock().await.is_some()
                                } else {
                                    false
                                }
                            };
                            if socket_still_open {
                                return Err(SystemProxyError::new(
                                    "proxy_restore_failed",
                                    TUN_RESTORE_ERROR,
                                ));
                            }
                        }
                        Ok(Err(_)) | Err(_) => {
                            let _ = self.inner.lock().await.stop_tx.take();
                        }
                    }
                }
            }
            self.close_current_attempt().await;
            let needs_recovery = {
                let guard = self.inner.lock().await;
                guard.activation_sent && !guard.cleaned
            };
            if needs_recovery {
                if let Some(self_arc) = self.self_arc() {
                    let rx = self_arc.open_attempt(true).await;
                    let result = tokio::time::timeout(Duration::from_secs(42), rx)
                        .await
                        .ok()
                        .and_then(|r| r.ok())
                        .unwrap_or_else(|| "timeout".into());
                    self.close_current_attempt().await;
                    if result != "stopped" {
                        return Err(SystemProxyError::new(
                            "proxy_restore_failed",
                            TUN_RESTORE_ERROR,
                        ));
                    }
                    self.inner.lock().await.cleaned = true;
                } else {
                    return Err(SystemProxyError::new(
                        "proxy_restore_failed",
                        TUN_RESTORE_ERROR,
                    ));
                }
            }
            let _ = self.done_tx.send(true);
            Ok(())
        })
    }

    fn subscribe_done(&self) -> watch::Receiver<bool> {
        self.done_tx.subscribe()
    }
}

fn random_hex_48() -> String {
    let mut bytes = [0u8; 24];
    let _ = getrandom::fill(&mut bytes);
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

enum BootstrapOutcome {
    Authenticated {
        reader: Box<dyn tokio::io::AsyncBufRead + Unpin + Send>,
        writer: Box<dyn AsyncWrite + Unpin + Send>,
    },
    Failed(&'static str),
}

async fn read_bounded_line<R: tokio::io::AsyncBufRead + Unpin>(
    reader: &mut R,
    out: &mut String,
    limit: usize,
) -> std::io::Result<bool> {
    let mut bytes = Vec::new();
    loop {
        let buf = reader.fill_buf().await?;
        if buf.is_empty() {
            if bytes.is_empty() {
                return Ok(false);
            }
            break;
        }
        if let Some(pos) = buf.iter().position(|&b| b == b'\n') {
            if bytes.len() + pos + 1 > limit {
                return Err(std::io::Error::new(
                    std::io::ErrorKind::InvalidData,
                    "control line too large",
                ));
            }
            bytes.extend_from_slice(&buf[..=pos]);
            reader.consume(pos + 1);
            break;
        }
        if bytes.len() + buf.len() > limit {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidData,
                "control line too large",
            ));
        }
        let len = buf.len();
        bytes.extend_from_slice(buf);
        reader.consume(len);
    }
    *out = String::from_utf8(bytes)
        .map_err(|err| std::io::Error::new(std::io::ErrorKind::InvalidData, err))?;
    Ok(true)
}

async fn authenticate_worker_stream(
    stream: tokio::net::TcpStream,
    worker_token: &str,
) -> Option<(
    Box<dyn tokio::io::AsyncBufRead + Unpin + Send>,
    Box<dyn AsyncWrite + Unpin + Send>,
)> {
    let (read_half, write_half) = stream.into_split();
    let mut reader = BufReader::new(read_half);
    let mut line = String::new();
    let ok = tokio::time::timeout(
        Duration::from_secs(3),
        read_bounded_line(&mut reader, &mut line, 256),
    )
    .await;
    if !matches!(ok, Ok(Ok(true))) {
        return None;
    }
    let token = line.trim_end_matches(['\r', '\n']);
    if token.len() != worker_token.len()
        || !bool::from(subtle::ConstantTimeEq::ct_eq(
            token.as_bytes(),
            worker_token.as_bytes(),
        ))
    {
        return None;
    }
    Some((Box::new(reader), Box::new(write_half)))
}

fn map_elevated_exit_code(code: Option<i32>, handoff_exits_zero: bool) -> &'static str {
    if handoff_exits_zero {
        match code {
            Some(1223 | 1224) => "permission",
            _ => "failed",
        }
    } else {
        match code {
            Some(126 | 127) => "permission",
            _ => "failed",
        }
    }
}

async fn bootstrap_elevated_connection<F>(
    listener: TcpListener,
    child_wait: F,
    worker_token: String,
    handoff_exits_zero: bool,
) -> BootstrapOutcome
where
    F: std::future::Future<Output = Option<i32>> + Send,
{
    let mut pending_auth = tokio::task::JoinSet::new();
    let mut child_running = true;
    tokio::pin!(child_wait);

    loop {
        tokio::select! {
            accepted = listener.accept(), if pending_auth.len() < 32 => {
                match accepted {
                    Ok((stream, _)) => {
                        let expected = worker_token.clone();
                        pending_auth.spawn(async move {
                            authenticate_worker_stream(stream, &expected).await
                        });
                    }
                    Err(_) => {
                        tokio::time::sleep(Duration::from_millis(50)).await;
                    }
                }
            }
            res = pending_auth.join_next(), if !pending_auth.is_empty() => {
                if let Some(Ok(Some((reader, writer)))) = res {
                    pending_auth.abort_all();
                    return BootstrapOutcome::Authenticated { reader, writer };
                }
            }
            code = &mut child_wait, if child_running => {
                child_running = false;
                if code == Some(0) && handoff_exits_zero {
                    continue;
                }
                return BootstrapOutcome::Failed(
                    map_elevated_exit_code(code, handoff_exits_zero),
                );
            }
        }
    }
}

pub(crate) fn tun_message(code: &str) -> &'static str {
    match code {
        "driver" => "无法加载虚拟网卡驱动，请检查安装包",
        "control" => "无法确定网关或上游代理的原网络出口，虚拟网卡未启用",
        "conflict" => "虚拟网卡与现有路由或 DNS 策略冲突，请检查 VPN 或其他虚拟网卡",
        "dns" => "虚拟网卡的分域 DNS 验证失败，已尝试恢复原网络设置",
        "proxy-bypass" => "无法为网关规则设置系统代理例外，请检查其他代理是否锁定了系统设置",
        "loop" => "虚拟网卡规则覆盖了网关或上游代理地址，请缩小范围",
        "permission" => "虚拟网卡需要管理员授权，授权后请重试",
        "network-helper" => "无法连接网络助手，请检查系统后台项目权限或重新安装网络助手",
        "invalid" | "reconfigure-failed:invalid" => "虚拟网卡配置无效，未能更新规则",
        "reconfigure-failed:failed" => "更新虚拟网卡规则失败",
        "cancelled" => "连接已取消",
        "timeout" => "等待虚拟网卡就绪超时",
        _ => "无法启动虚拟网卡",
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn rule(kind: TunRuleType, value: &str) -> SyncedProxyRule {
        SyncedProxyRule {
            kind,
            value: value.into(),
        }
    }

    #[test]
    fn shared_rules_preserve_network_bounds_and_tun_dns_restrictions() {
        for raw in ["10.0.0.1", "10.0.0.1/032", "::1/0", "2001:db8::/128"] {
            assert!(rule(TunRuleType::Ip, raw).validate().is_ok(), "{raw}");
        }
        for raw in [
            "10.0.0.1/",
            "10.0.0.1/+2",
            "::1/0000",
            "10.0.0.1/33",
            "::1/129",
        ] {
            assert_eq!(
                rule(TunRuleType::Ip, raw).validate(),
                Err("请填写有效的 IP 或 CIDR")
            );
        }
        let mut spec = TunRoutingSpec {
            port: 8080,
            global: false,
            keep_control_addresses: false,
            system_proxy_enabled: false,
            gateways: vec![TunGatewayRules {
                gateway_id: "gw".into(),
                gateway_name: "HK".into(),
                rules: vec![],
            }],
        };
        for (raw, error) in [
            ("域名.example", "请填写有效的域名"),
            ("internal", "虚拟网卡需要完整域名，不支持本地或反向解析域"),
            ("api.LOCAL.", "虚拟网卡需要完整域名，不支持本地或反向解析域"),
        ] {
            let entry = rule(TunRuleType::DomainSuffix, raw);
            assert!(entry.validate().is_ok());
            spec.gateways[0].rules = vec![entry];
            let err = TunPlan::from_spec(&spec, true).unwrap_err();
            assert_eq!(err.message, format!("网关「HK」：{error}"));
        }
        spec.gateways[0].rules = vec![
            rule(TunRuleType::DomainExact, "  _Db.Corp... "),
            rule(TunRuleType::DomainExact, "_db.corp"),
        ];
        assert_eq!(TunPlan::from_spec(&spec, true).unwrap().exact, ["_db.corp"]);
    }

    #[test]
    fn tun_plan_validates_rules_reserved_cidrs_and_captures() {
        let base_spec = TunRoutingSpec {
            port: 18080,
            global: false,
            gateways: vec![TunGatewayRules {
                gateway_id: "gw1".into(),
                gateway_name: "HK".into(),
                rules: vec![
                    rule(TunRuleType::Ip, "10.20.0.0/16"),
                    rule(TunRuleType::DomainSuffix, "internal.corp"),
                ],
            }],
            keep_control_addresses: false,
            system_proxy_enabled: false,
        };
        let plan = TunPlan::from_spec(&base_spec, false).unwrap();
        assert!(plan.standalone_rules);
        assert!(plan.captures("10.20.1.5"));
        assert!(plan.captures("api.internal.corp"));
        assert!(plan.captures("internal.corp"));
        assert!(!plan.captures("example.com"));

        // Exact DNS rejected when exact_dns = false, accepted when true.
        let exact_spec = TunRoutingSpec {
            port: 18080,
            global: false,
            gateways: vec![TunGatewayRules {
                gateway_id: "gw1".into(),
                gateway_name: "HK".into(),
                rules: vec![rule(TunRuleType::DomainExact, "db.internal.corp")],
            }],
            keep_control_addresses: false,
            system_proxy_enabled: true,
        };
        let err = TunPlan::from_spec(&exact_spec, false).unwrap_err();
        assert!(err.message.contains("网关「HK」"));
        let win_plan = TunPlan::from_spec(&exact_spec, true).unwrap();
        assert!(!win_plan.standalone_rules);
        assert!(win_plan.captures("db.internal.corp"));
        assert!(!win_plan.captures("sub.db.internal.corp"));

        // Reserved loopback IP rejected.
        let bad_ip = TunRoutingSpec {
            port: 18080,
            global: false,
            gateways: vec![TunGatewayRules {
                gateway_id: "gw1".into(),
                gateway_name: "HK".into(),
                rules: vec![rule(TunRuleType::Ip, "127.0.0.0/8")],
            }],
            keep_control_addresses: false,
            system_proxy_enabled: false,
        };
        assert!(TunPlan::from_spec(&bad_ip, false).is_err());
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn tun_lease_handshake_reconfigure_stop_and_drop_recovery() {
        use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
        use tokio::net::UnixListener;

        let dir = tempfile::tempdir().unwrap();
        let sock_path = dir.path().join("network.sock");
        let listener = UnixListener::bind(&sock_path).unwrap();

        let server_task = tokio::spawn(async move {
            // Connection 1: normal lifecycle + reconfigure + unexpected EOF on stop
            let (stream1, _) = listener.accept().await.unwrap();
            let (r1, mut w1) = stream1.into_split();
            let mut reader1 = BufReader::new(r1);
            let mut init = String::new();
            reader1.read_line(&mut init).await.unwrap();
            let parsed_init: serde_json::Value = serde_json::from_str(&init).unwrap();
            let worker_tok = parsed_init["tun"][0].as_str().unwrap().to_owned();
            let app_tok = parsed_init["tun"][1].as_str().unwrap().to_owned();
            w1.write_all(format!("{worker_tok}\n").as_bytes())
                .await
                .unwrap();

            let mut plan_line = String::new();
            reader1.read_line(&mut plan_line).await.unwrap();
            let plan_json: serde_json::Value = serde_json::from_str(&plan_line).unwrap();
            assert_eq!(plan_json["token"], app_tok);
            assert_eq!(plan_json["restore"], false);
            assert_eq!(plan_json["port"], 18080);
            w1.write_all(b"ready\n").await.unwrap();

            let mut reconf_line = String::new();
            reader1.read_line(&mut reconf_line).await.unwrap();
            assert!(reconf_line.starts_with("reconfigure "));
            w1.write_all(b"reconfigured\n").await.unwrap();

            let mut stop_line = String::new();
            reader1.read_line(&mut stop_line).await.unwrap();
            assert_eq!(stop_line.trim(), "stop");
            // Simulate socket drop before "stopped" ack to exercise recovery attempt!
            drop(w1);
            drop(reader1);

            // Connection 2: recovery attempt
            let (stream2, _) = listener.accept().await.unwrap();
            let (r2, mut w2) = stream2.into_split();
            let mut reader2 = BufReader::new(r2);
            let mut init2 = String::new();
            reader2.read_line(&mut init2).await.unwrap();
            let parsed2: serde_json::Value = serde_json::from_str(&init2).unwrap();
            let wtok2 = parsed2["tun"][0].as_str().unwrap().to_owned();
            w2.write_all(format!("{wtok2}\n").as_bytes()).await.unwrap();

            let mut plan2 = String::new();
            reader2.read_line(&mut plan2).await.unwrap();
            let plan2_json: serde_json::Value = serde_json::from_str(&plan2).unwrap();
            assert_eq!(plan2_json["restore"], true);
            assert_eq!(plan2_json["id"], plan_json["id"]);
            w2.write_all(b"stopped\n").await.unwrap();
        });

        let spec = TunRoutingSpec {
            port: 18080,
            global: false,
            gateways: vec![TunGatewayRules {
                gateway_id: "gw1".into(),
                gateway_name: "HK".into(),
                rules: vec![rule(TunRuleType::DomainSuffix, "example.com")],
            }],
            keep_control_addresses: false,
            system_proxy_enabled: false,
        };
        let plan = TunPlan::from_spec(&spec, false).unwrap();
        let lease = DesktopTunLeaseImpl::mac_os(plan, Some(sock_path));
        let pinned = lease
            .prepare_control_hosts(&["192.0.2.10".into()])
            .await
            .unwrap();
        assert_eq!(
            pinned["192.0.2.10"],
            vec!["192.0.2.10".parse::<IpAddr>().unwrap()]
        );

        let cancel = CancellationToken::new();
        lease.enable(cancel).await.unwrap();

        let next_spec = TunRoutingSpec {
            port: 18080,
            global: false,
            gateways: vec![TunGatewayRules {
                gateway_id: "gw1".into(),
                gateway_name: "HK".into(),
                rules: vec![
                    rule(TunRuleType::DomainSuffix, "example.com"),
                    rule(TunRuleType::Ip, "10.30.0.0/16"),
                ],
            }],
            keep_control_addresses: true,
            system_proxy_enabled: false,
        };
        lease
            .reconfigure(&next_spec, &["192.0.2.10".into()])
            .await
            .unwrap();

        lease.restore().await.unwrap();
        server_task.await.unwrap();
    }

    #[tokio::test]
    async fn elevated_bootstrap_keeps_accepting_after_windows_handoff_exit_zero_and_validates_token(
    ) {
        let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await.unwrap();
        let addr = listener.local_addr().unwrap();
        let worker_token = "ab".repeat(24);
        let (exit_tx, exit_rx) = oneshot::channel::<Option<i32>>();

        let expected = worker_token.clone();
        let boot = tokio::spawn(async move {
            bootstrap_elevated_connection(
                listener,
                async move { exit_rx.await.unwrap_or(None) },
                expected,
                true,
            )
            .await
        });

        // Simulate Windows ShellExecuteExW trampoline exiting 0 immediately after spawn.
        exit_tx.send(Some(0)).unwrap();
        tokio::task::yield_now().await;

        // Random local traffic sending an invalid token or disconnecting must not consume accept().
        let mut rogue = tokio::net::TcpStream::connect(addr).await.unwrap();
        rogue.write_all(b"wrong-token\n").await.unwrap();
        drop(rogue);

        let silent_close = tokio::net::TcpStream::connect(addr).await.unwrap();
        drop(silent_close);

        // Now the real elevated helper connects with the valid worker_token.
        let mut worker = tokio::net::TcpStream::connect(addr).await.unwrap();
        worker
            .write_all(format!("{worker_token}\n").as_bytes())
            .await
            .unwrap();

        match boot.await.unwrap() {
            BootstrapOutcome::Authenticated { mut writer, .. } => {
                writer.write_all(b"ok\n").await.unwrap();
                let mut reader = BufReader::new(worker);
                let mut ack = String::new();
                reader.read_line(&mut ack).await.unwrap();
                assert_eq!(ack, "ok\n");
            }
            BootstrapOutcome::Failed(code) => panic!("unexpected failure: {code}"),
        }
    }

    #[tokio::test]
    async fn elevated_bootstrap_maps_pkexec_and_connect_errors_cleanly() {
        for (exit_code, handoff_exits_zero, expected) in [
            (Some(126), false, "permission"),
            (Some(127), false, "permission"),
            (Some(1), false, "failed"),
            (None, false, "failed"),
            (Some(0), false, "failed"),
            (Some(1223), true, "permission"),
            (Some(1224), true, "permission"),
            (Some(1), true, "failed"),
        ] {
            let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await.unwrap();
            let outcome = bootstrap_elevated_connection(
                listener,
                async move { exit_code },
                "cd".repeat(24),
                handoff_exits_zero,
            )
            .await;
            match outcome {
                BootstrapOutcome::Failed(code) => assert_eq!(code, expected),
                BootstrapOutcome::Authenticated { .. } => panic!("expected failure"),
            }
        }
    }

    #[tokio::test]
    async fn tun_plan_validates_ascii_domains_control_host_limit_and_tun_messages() {
        let bad_unicode = TunRoutingSpec {
            port: 18080,
            global: false,
            gateways: vec![TunGatewayRules {
                gateway_id: "gw1".into(),
                gateway_name: "HK".into(),
                rules: vec![rule(TunRuleType::DomainSuffix, "例子.example")],
            }],
            keep_control_addresses: false,
            system_proxy_enabled: false,
        };
        assert_eq!(
            TunPlan::from_spec(&bad_unicode, false).unwrap_err().code,
            "tun_invalid_config"
        );

        let bad_symbol = TunRoutingSpec {
            port: 18080,
            global: false,
            gateways: vec![TunGatewayRules {
                gateway_id: "gw1".into(),
                gateway_name: "HK".into(),
                rules: vec![rule(TunRuleType::DomainSuffix, "a+b.example")],
            }],
            keep_control_addresses: false,
            system_proxy_enabled: false,
        };
        assert_eq!(
            TunPlan::from_spec(&bad_symbol, false).unwrap_err().code,
            "tun_invalid_config"
        );

        let plan = TunPlan::from_spec(
            &TunRoutingSpec {
                port: 18080,
                global: false,
                gateways: vec![],
                keep_control_addresses: false,
                system_proxy_enabled: false,
            },
            false,
        )
        .unwrap();
        let too_many_hosts: Vec<String> = (0..=MAX_CONTROL_HOSTS)
            .map(|i| format!("h{i}.example"))
            .collect();
        let err = resolve_control_hosts(&plan, &too_many_hosts, &HashMap::new(), false)
            .await
            .unwrap_err();
        assert_eq!(err.code, "tun_control");

        assert_ne!(
            tun_message("reconfigure-failed:invalid"),
            tun_message("failed")
        );
        assert_ne!(
            tun_message("reconfigure-failed:failed"),
            tun_message("failed")
        );
        assert_eq!(
            tun_message("invalid"),
            tun_message("reconfigure-failed:invalid")
        );
    }
}
