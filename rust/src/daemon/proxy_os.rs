//! Cross-platform OS system proxy takeover, upstream inspection, and crash-safe restore.
use std::{collections::HashSet, net::IpAddr, sync::Arc};

use futures_util::future::BoxFuture;
use serde::{Deserialize, Serialize};

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct ProxyPortSpec {
    pub http_port: u16,
    pub https_port: u16,
    pub socks_port: u16,
    pub chain_existing: bool,
}

impl ProxyPortSpec {
    pub(crate) fn local_ports(&self) -> HashSet<u16> {
        let mut out = HashSet::new();
        if self.http_port > 0 {
            out.insert(self.http_port);
        }
        if self.https_port > 0 {
            out.insert(self.https_port);
        }
        if self.socks_port > 0 {
            out.insert(self.socks_port);
        }
        out
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) enum UpstreamProxyProtocol {
    Http,
    Socks5,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct UpstreamProxyEndpoint {
    pub protocol: UpstreamProxyProtocol,
    pub host: String,
    pub port: u16,
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct UpstreamProxyConfig {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub http: Option<UpstreamProxyEndpoint>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub https: Option<UpstreamProxyEndpoint>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub socks5: Option<UpstreamProxyEndpoint>,
    #[serde(default)]
    pub bypass: Vec<String>,
    #[serde(default)]
    pub exclude_simple_hostnames: bool,
}

impl UpstreamProxyConfig {
    pub(crate) fn has_endpoint(&self) -> bool {
        self.http.is_some() || self.https.is_some() || self.socks5.is_some()
    }

    pub(crate) fn hostnames(&self) -> Vec<String> {
        let mut seen = HashSet::new();
        let mut out = Vec::new();
        for ep in [&self.http, &self.https, &self.socks5]
            .into_iter()
            .flatten()
        {
            if seen.insert(ep.host.clone()) {
                out.push(ep.host.clone());
            }
        }
        out
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct SystemProxyError {
    pub code: &'static str,
    pub message: String,
}

impl SystemProxyError {
    pub(crate) fn new(code: &'static str, message: impl Into<String>) -> Self {
        Self {
            code,
            message: message.into(),
        }
    }
}

pub(crate) fn map_proxy_error_code(code: &str) -> SystemProxyError {
    match code {
        "proxy_conflict" => SystemProxyError::new(
            "proxy_conflict",
            "系统代理已被占用，请先停止其他代理或取消自动设置",
        ),
        "proxy_permission" => {
            SystemProxyError::new("proxy_permission", "没有修改系统代理的权限，请授权后重试")
        }
        "proxy_windows_http_required" => SystemProxyError::new(
            "proxy_windows_http_required",
            "Windows 自动设置系统代理需启用 HTTP(S)，或取消自动设置后手动配置 SOCKS5",
        ),
        "proxy_chain_pac_unsupported" => SystemProxyError::new(
            "proxy_chain_pac_unsupported",
            "当前系统正在使用 PAC 自动代理脚本，暂不支持串联，请先关闭 PAC 或取消自动设置",
        ),
        "proxy_chain_loop" => SystemProxyError::new(
            "proxy_chain_loop",
            "已有系统代理端口与当前动态代理冲突，请修改监听端口后重试",
        ),
        "proxy_changed" => SystemProxyError::new(
            "proxy_changed",
            "原系统代理在启动期间发生变化，请重试启动代理",
        ),
        "proxy_inactive" => SystemProxyError::new(
            "proxy_inactive",
            "系统代理未生效，请检查其他代理软件是否开启了系统代理守卫",
        ),
        "proxy_restore_conflict" => SystemProxyError::new(
            "proxy_restore_conflict",
            "系统代理配置已被部分修改，请在系统设置中移除本应用代理后重试停止",
        ),
        "proxy_network_helper" => SystemProxyError::new(
            "proxy_network_helper",
            "无法连接网络助手，请检查系统后台项目权限或重新安装网络助手",
        ),
        "proxy_restore_failed" => {
            SystemProxyError::new("proxy_restore_failed", "恢复系统代理失败，请重试停止代理")
        }
        "proxy_unsupported" => SystemProxyError::new(
            "proxy_unsupported",
            "当前系统不支持自动设置网络代理，请手动设置",
        ),
        _ => SystemProxyError::new(
            "proxy_failed",
            "自动设置系统代理失败，请检查系统设置或取消自动设置",
        ),
    }
}

pub(crate) trait SystemProxyLeaseHandle: Send + Sync {
    fn chained_upstream(&self) -> Option<UpstreamProxyConfig>;
    fn apply(&self) -> BoxFuture<'_, Result<Option<UpstreamProxyConfig>, SystemProxyError>>;
    fn restore(&self) -> BoxFuture<'_, Result<(), SystemProxyError>>;
}

pub(crate) trait SystemProxyBackend: Send + Sync {
    fn is_supported(&self) -> bool;
    fn shares_network_helper(&self) -> bool;
    fn prepare(
        &self,
        spec: ProxyPortSpec,
        with_tun: bool,
    ) -> BoxFuture<'_, Result<Arc<dyn SystemProxyLeaseHandle>, SystemProxyError>>;
}

pub(crate) struct DesktopSystemProxyBackend;

impl DesktopSystemProxyBackend {
    pub(crate) fn shared() -> Arc<dyn SystemProxyBackend> {
        Arc::new(Self)
    }
}

impl SystemProxyBackend for DesktopSystemProxyBackend {
    fn is_supported(&self) -> bool {
        if cfg!(target_os = "macos") {
            return super::proxy_tun::bundled_helper_path().is_some();
        }
        cfg!(any(target_os = "windows", target_os = "linux"))
    }

    fn shares_network_helper(&self) -> bool {
        cfg!(target_os = "macos") && super::proxy_tun::bundled_helper_path().is_some()
    }

    fn prepare(
        &self,
        spec: ProxyPortSpec,
        with_tun: bool,
    ) -> BoxFuture<'_, Result<Arc<dyn SystemProxyLeaseHandle>, SystemProxyError>> {
        Box::pin(async move {
            #[cfg(target_os = "macos")]
            {
                let lease = macos_impl::prepare_macos_lease(spec, with_tun).await?;
                Ok(lease as Arc<dyn SystemProxyLeaseHandle>)
            }
            #[cfg(target_os = "windows")]
            {
                let _ = with_tun;
                let lease = windows_impl::prepare_windows_lease(spec)?;
                Ok(lease as Arc<dyn SystemProxyLeaseHandle>)
            }
            #[cfg(target_os = "linux")]
            {
                let _ = with_tun;
                let lease = linux_impl::prepare_linux_lease(spec).await?;
                Ok(lease as Arc<dyn SystemProxyLeaseHandle>)
            }
            #[cfg(not(any(target_os = "macos", target_os = "windows", target_os = "linux")))]
            {
                let _ = (spec, with_tun);
                Err(map_proxy_error_code("proxy_unsupported"))
            }
        })
    }
}

pub(crate) fn is_loopback_host(raw_host: &str) -> bool {
    let mut host = raw_host.trim().to_ascii_lowercase();
    if host.starts_with('[') && host.ends_with(']') && host.len() >= 2 {
        host = host[1..host.len() - 1].to_owned();
    }
    while host.ends_with('.') {
        host.pop();
    }
    if host == "localhost" || host.ends_with(".localhost") || host == "::1" {
        return true;
    }
    host.parse::<IpAddr>().is_ok_and(|ip| ip.is_loopback())
}

#[cfg(any(target_os = "windows", target_os = "linux", test))]
pub(crate) fn conflicts_with_local_ports(
    upstream: &UpstreamProxyConfig,
    spec: &ProxyPortSpec,
) -> bool {
    let local_ports = spec.local_ports();
    [&upstream.http, &upstream.https, &upstream.socks5]
        .into_iter()
        .flatten()
        .any(|ep| is_loopback_host(&ep.host) && local_ports.contains(&ep.port))
}

#[cfg(any(target_os = "macos", test))]
pub(crate) mod mac_parse {
    use super::*;

    #[derive(Debug, Default)]
    pub(crate) struct ScutilProxyValues {
        entries: std::collections::HashMap<String, String>,
    }

    impl ScutilProxyValues {
        pub(crate) fn parse(output: &str) -> Self {
            let mut entries = std::collections::HashMap::new();
            let mut depth = 0usize;
            for line in output.lines() {
                let trimmed = line.trim();
                if trimmed.is_empty() {
                    continue;
                }
                if trimmed == "}" {
                    depth = depth.saturating_sub(1);
                    continue;
                }
                if let Some((lhs, rhs)) = trimmed.split_once(" : ") {
                    if depth == 1 && !rhs.trim_start().starts_with('<') {
                        entries.insert(lhs.trim().to_owned(), rhs.trim().to_owned());
                    }
                }
                if trimmed.ends_with('{') {
                    depth += 1;
                }
            }
            Self { entries }
        }

        pub(crate) fn references_listener(&self, local_ports: &HashSet<u16>) -> bool {
            for scheme in ["HTTP", "HTTPS", "SOCKS"] {
                let enabled = self
                    .entries
                    .get(&format!("{scheme}Enable"))
                    .is_some_and(|v| v == "1" || v.eq_ignore_ascii_case("yes"));
                if !enabled {
                    continue;
                }
                let Some(host) = self.entries.get(&format!("{scheme}Proxy")) else {
                    continue;
                };
                let Some(port) = self
                    .entries
                    .get(&format!("{scheme}Port"))
                    .and_then(|v| v.parse::<u16>().ok())
                else {
                    continue;
                };
                if is_loopback_host(host) && local_ports.contains(&port) {
                    return true;
                }
            }
            false
        }
    }

    pub(crate) fn networksetup_entry_references_listener(
        output: &str,
        local_ports: &HashSet<u16>,
    ) -> bool {
        let mut enabled = false;
        let mut server = String::new();
        let mut port: Option<u16> = None;
        for line in output.lines() {
            let trimmed = line.trim();
            if let Some(rest) = trimmed.strip_prefix("Enabled:") {
                enabled = rest.trim().eq_ignore_ascii_case("yes");
            } else if let Some(rest) = trimmed.strip_prefix("Server:") {
                server = rest.trim().to_owned();
            } else if let Some(rest) = trimmed.strip_prefix("Port:") {
                port = rest.trim().parse::<u16>().ok();
            }
        }
        enabled && is_loopback_host(&server) && port.is_some_and(|p| local_ports.contains(&p))
    }

    pub(crate) fn parse_networksetup_services(output: &str) -> Vec<String> {
        output
            .lines()
            .skip(1)
            .map(|l| l.trim().trim_start_matches('*').trim().to_owned())
            .filter(|s| !s.is_empty())
            .collect()
    }
}

#[cfg(target_os = "macos")]
mod macos_impl {
    use std::time::Duration;

    use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
    use tokio::net::UnixStream;
    use tokio::sync::Mutex;

    use super::*;
    use crate::daemon::proxy_tun::{
        inspect_installation_sync, run_mac_helper_install_action, TunInstallation,
        MAC_NETWORK_SOCKET_PATH,
    };

    const IO_LIMIT: Duration = Duration::from_secs(10);

    pub(super) async fn prepare_macos_lease(
        spec: ProxyPortSpec,
        with_tun: bool,
    ) -> Result<Arc<MacSystemProxyLease>, SystemProxyError> {
        let state = inspect_installation_sync().await;
        match state {
            TunInstallation::NotInstalled | TunInstallation::UpdateRequired => {
                run_mac_helper_install_action("install-proxy").await?;
            }
            TunInstallation::Unavailable => {
                return Err(map_proxy_error_code("proxy_network_helper"));
            }
            TunInstallation::Installed => {}
        }

        let stream = tokio::time::timeout(
            Duration::from_secs(5),
            UnixStream::connect(MAC_NETWORK_SOCKET_PATH),
        )
        .await
        .map_err(|_| map_proxy_error_code("proxy_network_helper"))?
        .map_err(|_| map_proxy_error_code("proxy_network_helper"))?;

        MacSystemProxyLease::prepare_over(stream, spec, with_tun, true).await
    }

    pub(super) struct MacProxyConn {
        pub(super) reader: BufReader<UnixStream>,
        pub(super) sent: bool,
        pub(super) applied: bool,
    }

    pub(super) struct MacSystemProxyLease {
        spec: ProxyPortSpec,
        upstream: Option<UpstreamProxyConfig>,
        verify_via_scutil_on_drop: bool,
        conn: Mutex<Option<MacProxyConn>>,
    }

    impl MacSystemProxyLease {
        pub(super) async fn prepare_over(
            mut stream: UnixStream,
            spec: ProxyPortSpec,
            with_tun: bool,
            verify_via_scutil_on_drop: bool,
        ) -> Result<Arc<Self>, SystemProxyError> {
            let payload = serde_json::json!({
                "proxy": {
                    "httpPort": spec.http_port,
                    "httpsPort": spec.https_port,
                    "socksPort": spec.socks_port,
                    "chainExisting": spec.chain_existing,
                    "withTun": with_tun,
                }
            });
            let line = format!("{payload}\n");
            tokio::time::timeout(IO_LIMIT, stream.write_all(line.as_bytes()))
                .await
                .map_err(|_| map_proxy_error_code("proxy_network_helper"))?
                .map_err(|_| map_proxy_error_code("proxy_network_helper"))?;

            let mut reader = BufReader::new(stream);
            let mut reply = String::new();
            let n = tokio::time::timeout(IO_LIMIT, reader.read_line(&mut reply))
                .await
                .map_err(|_| map_proxy_error_code("proxy_network_helper"))?
                .map_err(|_| map_proxy_error_code("proxy_network_helper"))?;
            if n == 0 {
                return Err(map_proxy_error_code("proxy_network_helper"));
            }
            let trimmed = reply.trim_end_matches(['\r', '\n']);
            if trimmed.starts_with("proxy_") {
                return Err(map_proxy_error_code(trimmed));
            }
            if !trimmed.starts_with('{') {
                return Err(map_proxy_error_code("proxy_network_helper"));
            }
            let parsed: UpstreamProxyConfig =
                serde_json::from_str(trimmed).map_err(|_| map_proxy_error_code("proxy_failed"))?;
            let upstream = parsed.has_endpoint().then_some(parsed);
            Ok(Arc::new(Self {
                spec,
                upstream,
                verify_via_scutil_on_drop,
                conn: Mutex::new(Some(MacProxyConn {
                    reader,
                    sent: true,
                    applied: false,
                })),
            }))
        }

        async fn read_line_with_timeout(reader: &mut BufReader<UnixStream>) -> Option<String> {
            let mut line = String::new();
            let n = tokio::time::timeout(IO_LIMIT, reader.read_line(&mut line))
                .await
                .ok()?
                .ok()?;
            if n == 0 {
                return None;
            }
            Some(line.trim_end_matches(['\r', '\n']).to_owned())
        }
    }

    impl SystemProxyLeaseHandle for MacSystemProxyLease {
        fn chained_upstream(&self) -> Option<UpstreamProxyConfig> {
            self.upstream.clone()
        }

        fn apply(&self) -> BoxFuture<'_, Result<Option<UpstreamProxyConfig>, SystemProxyError>> {
            Box::pin(async move {
                let mut guard = self.conn.lock().await;
                let Some(conn) = guard.as_mut() else {
                    return Err(map_proxy_error_code("proxy_failed"));
                };
                if conn.applied {
                    return Ok(self.upstream.clone());
                }
                if tokio::time::timeout(IO_LIMIT, conn.reader.get_mut().write_all(b"apply\n"))
                    .await
                    .is_err_and(|_| true)
                {
                    *guard = None;
                    return Err(map_proxy_error_code("proxy_failed"));
                }
                let status = Self::read_line_with_timeout(&mut conn.reader).await;
                match status.as_deref() {
                    Some("applied") => {
                        conn.applied = true;
                        Ok(self.upstream.clone())
                    }
                    Some(code) => {
                        *guard = None;
                        Err(map_proxy_error_code(code))
                    }
                    None => {
                        *guard = None;
                        Err(map_proxy_error_code("proxy_failed"))
                    }
                }
            })
        }

        fn restore(&self) -> BoxFuture<'_, Result<(), SystemProxyError>> {
            Box::pin(async move {
                let mut guard = self.conn.lock().await;
                let Some(mut conn) = guard.take() else {
                    return Ok(());
                };
                if !conn.sent {
                    return Ok(());
                }
                let send_ok =
                    tokio::time::timeout(IO_LIMIT, conn.reader.get_mut().write_all(b"restore\n"))
                        .await
                        .is_ok_and(|res| res.is_ok());
                if !send_ok {
                    drop(conn);
                    if self.verify_via_scutil_on_drop && !verify_released_macos(&self.spec).await {
                        return Err(map_proxy_error_code("proxy_restore_conflict"));
                    }
                    return Ok(());
                }
                match Self::read_line_with_timeout(&mut conn.reader)
                    .await
                    .as_deref()
                {
                    Some("restored") => Ok(()),
                    Some(_) => Err(map_proxy_error_code("proxy_restore_failed")),
                    None => {
                        if self.verify_via_scutil_on_drop
                            && !verify_released_macos(&self.spec).await
                        {
                            return Err(map_proxy_error_code("proxy_restore_conflict"));
                        }
                        Ok(())
                    }
                }
            })
        }
    }

    async fn verify_released_macos(spec: &ProxyPortSpec) -> bool {
        let ports = spec.local_ports();
        if ports.is_empty() {
            return true;
        }
        let Ok(scutil) = tokio::time::timeout(
            Duration::from_secs(3),
            tokio::process::Command::new("/usr/sbin/scutil")
                .arg("--proxy")
                .output(),
        )
        .await
        else {
            return false;
        };
        let Ok(scutil_out) = scutil else {
            return false;
        };
        if !scutil_out.status.success() {
            return false;
        }
        let parsed =
            mac_parse::ScutilProxyValues::parse(&String::from_utf8_lossy(&scutil_out.stdout));
        if parsed.references_listener(&ports) {
            return false;
        }
        let Ok(Ok(list_out)) = tokio::time::timeout(
            Duration::from_secs(3),
            tokio::process::Command::new("/usr/sbin/networksetup")
                .arg("-listallnetworkservices")
                .output(),
        )
        .await
        else {
            return false;
        };
        if !list_out.status.success() {
            return false;
        }
        let services =
            mac_parse::parse_networksetup_services(&String::from_utf8_lossy(&list_out.stdout));
        for service in services {
            for flag in [
                "-getwebproxy",
                "-getsecurewebproxy",
                "-getsocksfirewallproxy",
            ] {
                let Ok(Ok(out)) = tokio::time::timeout(
                    Duration::from_secs(3),
                    tokio::process::Command::new("/usr/sbin/networksetup")
                        .args([flag, &service])
                        .output(),
                )
                .await
                else {
                    return false;
                };
                if out.status.success()
                    && mac_parse::networksetup_entry_references_listener(
                        &String::from_utf8_lossy(&out.stdout),
                        &ports,
                    )
                {
                    return false;
                }
            }
        }
        true
    }

    #[cfg(test)]
    pub(super) async fn test_mac_lease(
        stream: UnixStream,
        spec: ProxyPortSpec,
        with_tun: bool,
    ) -> Result<Arc<MacSystemProxyLease>, SystemProxyError> {
        MacSystemProxyLease::prepare_over(stream, spec, with_tun, false).await
    }
}

#[cfg(any(target_os = "windows", test))]
pub(crate) mod win_settings {
    use super::*;

    pub(crate) const K_DIRECT: u32 = 0x1;
    pub(crate) const K_MANUAL: u32 = 0x2;
    pub(crate) const K_PAC: u32 = 0x4;
    pub(crate) const K_AUTO_DETECT: u32 = 0x8;
    pub(crate) const K_ACTIVE: u32 = K_MANUAL | K_PAC | K_AUTO_DETECT;

    #[derive(Clone, Debug, Default, PartialEq, Eq)]
    pub(crate) struct WinSettings {
        pub flags: u32,
        pub server: String,
        pub bypass: String,
    }

    #[derive(Clone, Copy, Debug, PartialEq, Eq)]
    pub(crate) enum ManualProxyOwner {
        Other,
        Local,
        Mixed,
    }

    pub(crate) fn local_settings(before: &WinSettings, http: u16, https: u16) -> WinSettings {
        let mut server = String::new();
        for (scheme, port) in [("http", http), ("https", https)] {
            if port == 0 {
                continue;
            }
            if !server.is_empty() {
                server.push(';');
            }
            server.push_str(&format!("{scheme}=127.0.0.1:{port}"));
        }
        WinSettings {
            flags: (before.flags & !(K_PAC | K_AUTO_DETECT)) | K_DIRECT | K_MANUAL,
            server,
            bypass: "localhost;127.*;[::1]".into(),
        }
    }

    fn parse_server(server: &str) -> Vec<(String, String)> {
        let mut out = Vec::new();
        for raw_entry in server.split(';') {
            let entry = raw_entry.to_ascii_lowercase();
            let (scheme, mut endpoint) = match entry.find('=') {
                Some(eq) => (entry[..eq].trim().to_owned(), entry[eq + 1..].trim()),
                None => (String::new(), entry.trim()),
            };
            if endpoint.is_empty() {
                continue;
            }
            if (scheme.is_empty() || scheme == "http" || scheme == "https")
                && endpoint.starts_with("http://")
            {
                endpoint = &endpoint["http://".len()..];
            }
            out.push((scheme, endpoint.to_owned()));
        }
        out
    }

    fn strip_endpoint_address(endpoint: &str) -> &str {
        let without_scheme = match endpoint.find("://") {
            Some(pos) => &endpoint[pos + 3..],
            None => endpoint,
        };
        without_scheme.strip_suffix('/').unwrap_or(without_scheme)
    }

    fn parse_upstream_endpoint(
        raw: &str,
        default_protocol: UpstreamProxyProtocol,
    ) -> Option<UpstreamProxyEndpoint> {
        let mut trimmed = raw.trim();
        if trimmed.is_empty() {
            return None;
        }
        let mut protocol = default_protocol;
        if let Some(scheme_end) = trimmed.find("://") {
            let scheme = trimmed[..scheme_end].to_ascii_lowercase();
            protocol = match scheme.as_str() {
                "http" | "https" => UpstreamProxyProtocol::Http,
                "socks" | "socks5" | "socks5h" => UpstreamProxyProtocol::Socks5,
                _ => return None,
            };
            trimmed = &trimmed[scheme_end + 3..];
        }
        if let Some(slash) = trimmed.find('/') {
            trimmed = &trimmed[..slash];
        }
        if trimmed.contains('@') {
            return None;
        }
        let (host_raw, port_raw) = if let Some(after_open) = trimmed.strip_prefix('[') {
            let close = after_open.find(']')?;
            let rest = &after_open[close + 1..];
            let port_part = rest.strip_prefix(':')?;
            (&after_open[..close], port_part)
        } else {
            let colon = trimmed.rfind(':')?;
            if colon == 0 {
                return None;
            }
            (&trimmed[..colon], &trimmed[colon + 1..])
        };
        let host = host_raw.trim().to_ascii_lowercase();
        let port_text = port_raw.trim();
        if host.is_empty()
            || port_text.is_empty()
            || port_text.len() > 5
            || host.chars().any(|c| c <= ' ' || c == '/' || c == '\\')
        {
            return None;
        }
        let port = port_text.parse::<u16>().ok()?;
        if port == 0 {
            return None;
        }
        Some(UpstreamProxyEndpoint {
            protocol,
            host,
            port,
        })
    }

    pub(crate) fn parse_upstream(current: &WinSettings) -> Option<UpstreamProxyConfig> {
        let mut out = UpstreamProxyConfig::default();
        if (current.flags & K_MANUAL) == 0 {
            return Some(out);
        }
        for token in current.bypass.split(';') {
            let trimmed = token.trim();
            if !trimmed.is_empty() {
                out.bypass.push(trimmed.to_owned());
            }
        }
        let server = current.server.trim();
        if server.is_empty() {
            return Some(out);
        }
        if !server.contains('=') {
            let ep = parse_upstream_endpoint(server, UpstreamProxyProtocol::Http)?;
            if ep.protocol == UpstreamProxyProtocol::Socks5 {
                out.socks5 = Some(ep);
            } else {
                out.http = Some(ep.clone());
                out.https = Some(ep);
            }
            return Some(out);
        }
        for entry in server.split(';') {
            let Some((raw_key, raw_val)) = entry.split_once('=') else {
                continue;
            };
            let key = raw_key.trim().to_ascii_lowercase();
            let val = raw_val.trim();
            if val.is_empty() {
                continue;
            }
            match key.as_str() {
                "http" => {
                    out.http = Some(parse_upstream_endpoint(val, UpstreamProxyProtocol::Http)?);
                }
                "https" => {
                    out.https = Some(parse_upstream_endpoint(val, UpstreamProxyProtocol::Http)?);
                }
                "socks" => {
                    out.socks5 = Some(parse_upstream_endpoint(val, UpstreamProxyProtocol::Socks5)?);
                }
                _ => {}
            }
        }
        out.has_endpoint().then_some(out)
    }

    pub(crate) fn matches_installed(current: &WinSettings, installed: &WinSettings) -> bool {
        if (current.flags & K_ACTIVE) != (installed.flags & K_ACTIVE)
            || current.bypass.trim() != installed.bypass.trim()
        {
            return false;
        }
        let actual = parse_server(&current.server);
        let expected = parse_server(&installed.server);
        if expected.is_empty() {
            return false;
        }
        if actual.len() == 1
            && actual[0].0.is_empty()
            && expected.len() == 2
            && expected[0].0 == "http"
            && expected[1].0 == "https"
        {
            return actual[0].1 == expected[0].1 && actual[0].1 == expected[1].1;
        }
        if actual.len() != expected.len() {
            return false;
        }
        expected.iter().all(|exp| {
            actual.iter().filter(|a| *a == exp).count()
                == expected.iter().filter(|e| *e == exp).count()
        })
    }

    pub(crate) fn manual_owner(current: &WinSettings, installed: &WinSettings) -> ManualProxyOwner {
        if (current.flags & K_MANUAL) == 0 {
            return ManualProxyOwner::Other;
        }
        let expected = parse_server(&installed.server);
        let mut local = false;
        let mut other = false;
        for (_, endpoint_group) in parse_server(&current.server) {
            for raw_ep in endpoint_group.split(',') {
                let text = raw_ep.trim();
                if text.is_empty() {
                    continue;
                }
                let addr = strip_endpoint_address(text);
                let matches = expected.iter().any(|(_, exp_ep)| {
                    let listener = strip_endpoint_address(exp_ep);
                    listener == addr
                        || addr
                            .strip_prefix("localhost:")
                            .zip(listener.strip_prefix("127.0.0.1:"))
                            .is_some_and(|(a_port, l_port)| a_port == l_port)
                });
                local |= matches;
                other |= !matches;
            }
        }
        if !local {
            ManualProxyOwner::Other
        } else if other {
            ManualProxyOwner::Mixed
        } else {
            ManualProxyOwner::Local
        }
    }

    pub(crate) fn is_empty_manual_leftover(current: &WinSettings, before: &WinSettings) -> bool {
        (before.flags & K_MANUAL) == 0
            && (current.flags & K_MANUAL) != 0
            && parse_server(&current.server).is_empty()
    }

    pub(crate) fn should_restore(
        current: &WinSettings,
        before: &WinSettings,
        installed: &WinSettings,
    ) -> bool {
        manual_owner(current, installed) == ManualProxyOwner::Local
            || current == before
            || is_empty_manual_leftover(current, before)
    }

    pub(crate) fn restore_manual(
        current: &WinSettings,
        before: &WinSettings,
        installed: &WinSettings,
    ) -> WinSettings {
        let managed = K_DIRECT | K_MANUAL;
        let mut restored = current.clone();
        restored.flags = (current.flags & !managed) | (before.flags & managed);
        if (before.flags & K_AUTO_DETECT) != 0
            && (installed.flags & K_AUTO_DETECT) == 0
            && (current.flags & K_AUTO_DETECT) == 0
        {
            restored.flags |= K_AUTO_DETECT;
        }
        restored.server = before.server.clone();
        if current.bypass.trim() == installed.bypass.trim()
            || is_empty_manual_leftover(current, before)
        {
            restored.bypass = before.bypass.clone();
        }
        restored
    }
}

#[cfg(target_os = "windows")]
mod windows_impl {
    use tokio::sync::Mutex;
    use windows_sys::Win32::Foundation::{
        GetLastError, SetLastError, ERROR_ACCESS_DENIED, ERROR_PRIVILEGE_NOT_HELD,
    };
    use windows_sys::Win32::Networking::WinInet::{
        InternetQueryOptionW, InternetSetOptionW, INTERNET_OPTION_PER_CONNECTION_OPTION,
        INTERNET_OPTION_REFRESH, INTERNET_OPTION_SETTINGS_CHANGED, INTERNET_PER_CONN_FLAGS,
        INTERNET_PER_CONN_FLAGS_UI, INTERNET_PER_CONN_OPTIONW, INTERNET_PER_CONN_OPTION_LISTW,
        INTERNET_PER_CONN_PROXY_BYPASS, INTERNET_PER_CONN_PROXY_SERVER,
    };
    use windows_sys::Win32::System::Memory::GlobalFree;

    use super::win_settings::{
        self, is_empty_manual_leftover, local_settings, manual_owner, matches_installed,
        parse_upstream, restore_manual, should_restore, ManualProxyOwner, WinSettings, K_ACTIVE,
        K_MANUAL, K_PAC,
    };
    use super::*;

    fn to_wide_nul(s: &str) -> Vec<u16> {
        s.encode_utf16().chain(Some(0)).collect()
    }

    unsafe fn from_wide_ptr(ptr: *const u16) -> String {
        if ptr.is_null() {
            return String::new();
        }
        let mut len = 0usize;
        while *ptr.add(len) != 0 {
            len += 1;
        }
        String::from_utf16_lossy(std::slice::from_raw_parts(ptr, len))
    }

    unsafe fn free_per_conn_values(options: &mut [INTERNET_PER_CONN_OPTIONW; 3]) {
        for opt in &mut options[1..3] {
            if !opt.Value.pszValue.is_null() {
                GlobalFree(opt.Value.pszValue.cast());
                opt.Value.pszValue = std::ptr::null_mut();
            }
        }
    }

    fn map_wininet_err(code: u32) -> SystemProxyError {
        if code == ERROR_ACCESS_DENIED || code == ERROR_PRIVILEGE_NOT_HELD {
            map_proxy_error_code("proxy_permission")
        } else {
            map_proxy_error_code("proxy_failed")
        }
    }

    fn read_wininet() -> Result<WinSettings, SystemProxyError> {
        unsafe {
            let mut options: [INTERNET_PER_CONN_OPTIONW; 3] = std::mem::zeroed();
            options[0].dwOption = INTERNET_PER_CONN_FLAGS_UI;
            options[1].dwOption = INTERNET_PER_CONN_PROXY_SERVER;
            options[2].dwOption = INTERNET_PER_CONN_PROXY_BYPASS;
            let mut list: INTERNET_PER_CONN_OPTION_LISTW = std::mem::zeroed();
            list.dwSize = std::mem::size_of::<INTERNET_PER_CONN_OPTION_LISTW>() as u32;
            list.dwOptionCount = 3;
            list.pOptions = options.as_mut_ptr();
            let mut size = list.dwSize;
            SetLastError(0);
            if InternetQueryOptionW(
                std::ptr::null_mut(),
                INTERNET_OPTION_PER_CONNECTION_OPTION,
                (&raw mut list).cast(),
                &mut size,
            ) == 0
            {
                free_per_conn_values(&mut options);
                options[0].dwOption = INTERNET_PER_CONN_FLAGS;
                list.dwOptionError = 0;
                size = list.dwSize;
                SetLastError(0);
                if InternetQueryOptionW(
                    std::ptr::null_mut(),
                    INTERNET_OPTION_PER_CONNECTION_OPTION,
                    (&raw mut list).cast(),
                    &mut size,
                ) == 0
                {
                    let err = GetLastError();
                    free_per_conn_values(&mut options);
                    return Err(map_wininet_err(err));
                }
            }
            let out = WinSettings {
                flags: options[0].Value.dwValue,
                server: from_wide_ptr(options[1].Value.pszValue),
                bypass: from_wide_ptr(options[2].Value.pszValue),
            };
            free_per_conn_values(&mut options);
            Ok(out)
        }
    }

    fn write_wininet(settings: &WinSettings) -> Result<(), SystemProxyError> {
        let mut server_w = to_wide_nul(&settings.server);
        let mut bypass_w = to_wide_nul(&settings.bypass);
        unsafe {
            let mut options: [INTERNET_PER_CONN_OPTIONW; 3] = std::mem::zeroed();
            options[0].dwOption = INTERNET_PER_CONN_FLAGS;
            options[0].Value.dwValue = settings.flags;
            options[1].dwOption = INTERNET_PER_CONN_PROXY_SERVER;
            options[1].Value.pszValue = server_w.as_mut_ptr();
            options[2].dwOption = INTERNET_PER_CONN_PROXY_BYPASS;
            options[2].Value.pszValue = bypass_w.as_mut_ptr();
            let mut list: INTERNET_PER_CONN_OPTION_LISTW = std::mem::zeroed();
            list.dwSize = std::mem::size_of::<INTERNET_PER_CONN_OPTION_LISTW>() as u32;
            list.dwOptionCount = 3;
            list.pOptions = options.as_mut_ptr();
            SetLastError(0);
            if InternetSetOptionW(
                std::ptr::null_mut(),
                INTERNET_OPTION_PER_CONNECTION_OPTION,
                (&raw mut list).cast(),
                list.dwSize,
            ) == 0
            {
                return Err(map_wininet_err(GetLastError()));
            }
            SetLastError(0);
            if InternetSetOptionW(
                std::ptr::null_mut(),
                INTERNET_OPTION_SETTINGS_CHANGED,
                std::ptr::null_mut(),
                0,
            ) == 0
            {
                return Err(map_wininet_err(GetLastError()));
            }
            SetLastError(0);
            if InternetSetOptionW(
                std::ptr::null_mut(),
                INTERNET_OPTION_REFRESH,
                std::ptr::null_mut(),
                0,
            ) == 0
            {
                return Err(map_wininet_err(GetLastError()));
            }
            Ok(())
        }
    }

    fn inspect_settings(
        current: &WinSettings,
        spec: &ProxyPortSpec,
    ) -> Result<Option<UpstreamProxyConfig>, SystemProxyError> {
        if spec.http_port == 0 && spec.https_port == 0 {
            return Err(map_proxy_error_code("proxy_windows_http_required"));
        }
        if !spec.chain_existing {
            if (current.flags & K_ACTIVE) != 0 {
                return Err(map_proxy_error_code("proxy_conflict"));
            }
            return Ok(None);
        }
        if (current.flags & K_PAC) != 0 {
            return Err(map_proxy_error_code("proxy_chain_pac_unsupported"));
        }
        if (current.flags & K_MANUAL) != 0 {
            let upstream =
                parse_upstream(current).ok_or_else(|| map_proxy_error_code("proxy_conflict"))?;
            if conflicts_with_local_ports(&upstream, spec) {
                return Err(map_proxy_error_code("proxy_chain_loop"));
            }
            return Ok(upstream.has_endpoint().then_some(upstream));
        }
        Ok(None)
    }

    pub(super) fn prepare_windows_lease(
        spec: ProxyPortSpec,
    ) -> Result<Arc<WindowsSystemProxyLease>, SystemProxyError> {
        let current = read_wininet()?;
        let preview = inspect_settings(&current, &spec)?;
        Ok(Arc::new(WindowsSystemProxyLease {
            spec,
            preview,
            state: Mutex::new(WinLeaseState {
                before: Some(current),
                installed: None,
                applied: false,
            }),
        }))
    }

    struct WinLeaseState {
        before: Option<WinSettings>,
        installed: Option<WinSettings>,
        applied: bool,
    }

    pub(super) struct WindowsSystemProxyLease {
        spec: ProxyPortSpec,
        preview: Option<UpstreamProxyConfig>,
        state: Mutex<WinLeaseState>,
    }

    impl Drop for WindowsSystemProxyLease {
        fn drop(&mut self) {
            if let Ok(mut guard) = self.state.try_lock() {
                if guard.applied {
                    if let (Some(before), Some(installed)) =
                        (guard.before.as_ref(), guard.installed.as_ref())
                    {
                        if let Ok(current) = read_wininet() {
                            if should_restore(&current, before, installed) {
                                let restored = restore_manual(&current, before, installed);
                                if write_wininet(&restored).is_ok() {
                                    guard.applied = false;
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    impl SystemProxyLeaseHandle for WindowsSystemProxyLease {
        fn chained_upstream(&self) -> Option<UpstreamProxyConfig> {
            self.preview.clone()
        }

        fn apply(&self) -> BoxFuture<'_, Result<Option<UpstreamProxyConfig>, SystemProxyError>> {
            Box::pin(async move {
                let mut guard = self.state.lock().await;
                if guard.applied {
                    return Ok(self.preview.clone());
                }
                let current = read_wininet()?;
                let upstream = inspect_settings(&current, &self.spec)?;
                let desired = local_settings(&current, self.spec.http_port, self.spec.https_port);
                guard.before = Some(current);
                guard.installed = Some(desired.clone());
                guard.applied = true;
                write_wininet(&desired)?;
                let verified = read_wininet()?;
                if !matches_installed(&verified, &desired) {
                    return Err(map_proxy_error_code("proxy_conflict"));
                }
                Ok(upstream)
            })
        }

        fn restore(&self) -> BoxFuture<'_, Result<(), SystemProxyError>> {
            Box::pin(async move {
                let mut guard = self.state.lock().await;
                if !guard.applied {
                    return Ok(());
                }
                let (Some(before), Some(installed)) =
                    (guard.before.as_ref(), guard.installed.as_ref())
                else {
                    guard.applied = false;
                    return Ok(());
                };
                let mut current = read_wininet()?;
                let mut owner = manual_owner(&current, installed);
                if should_restore(&current, before, installed) {
                    let restored = restore_manual(&current, before, installed);
                    write_wininet(&restored)?;
                    current = read_wininet()?;
                    owner = manual_owner(&current, installed);
                }
                if owner == ManualProxyOwner::Mixed {
                    return Err(map_proxy_error_code("proxy_restore_conflict"));
                }
                if owner == ManualProxyOwner::Local || is_empty_manual_leftover(&current, before) {
                    return Err(map_proxy_error_code("proxy_restore_failed"));
                }
                guard.applied = false;
                guard.before = None;
                guard.installed = None;
                Ok(())
            })
        }
    }
}

#[cfg(any(target_os = "linux", test))]
pub(crate) mod linux_parse {
    use std::collections::BTreeMap;

    use super::*;

    pub(crate) const GNOME_BASE: &str = "org.gnome.system.proxy";

    pub(crate) fn unquote_gsettings(raw: Option<&str>) -> String {
        let Some(raw) = raw else {
            return String::new();
        };
        let trimmed = raw.trim();
        if trimmed.len() >= 2
            && ((trimmed.starts_with('\'') && trimmed.ends_with('\''))
                || (trimmed.starts_with('"') && trimmed.ends_with('"')))
        {
            return trimmed[1..trimmed.len() - 1].trim().to_owned();
        }
        trimmed.to_owned()
    }

    pub(crate) fn parse_gsettings_list(raw: Option<&str>) -> Vec<String> {
        let Some(raw) = raw else {
            return Vec::new();
        };
        let mut text = raw.trim();
        if let Some(rest) = text.strip_prefix("@as ") {
            text = rest.trim();
        }
        if !text.starts_with('[') || !text.ends_with(']') || text.len() < 2 {
            return Vec::new();
        }
        let inner = text[1..text.len() - 1].trim();
        if inner.is_empty() {
            return Vec::new();
        }
        inner
            .split(',')
            .map(|part| unquote_gsettings(Some(part)))
            .filter(|item| !item.is_empty())
            .collect()
    }

    pub(crate) fn parse_kde_proxy_url(
        raw: Option<&str>,
        default_protocol: UpstreamProxyProtocol,
    ) -> Result<Option<UpstreamProxyEndpoint>, SystemProxyError> {
        let text = raw.unwrap_or("").trim();
        if text.is_empty() {
            return Ok(None);
        }
        if text.contains('@') {
            return Err(SystemProxyError::new(
                "proxy_conflict",
                "当前系统代理启用了认证或反向排除规则，暂不支持串联，请取消串联或手动配置",
            ));
        }
        let normalized = if text.contains("://") {
            text.to_owned()
        } else {
            format!("http://{text}")
        };
        let without_scheme = if let Some((scheme, rest)) = normalized.split_once("://") {
            let proto = match scheme.to_ascii_lowercase().as_str() {
                "http" | "https" => UpstreamProxyProtocol::Http,
                "socks" | "socks5" | "socks5h" => UpstreamProxyProtocol::Socks5,
                "" => default_protocol,
                _ => return Err(map_proxy_error_code("proxy_conflict")),
            };
            (proto, rest)
        } else {
            (default_protocol, normalized.as_str())
        };
        let authority = without_scheme.1.split(['/', '?', '#']).next().unwrap_or("");
        if authority.contains('@') {
            return Err(SystemProxyError::new(
                "proxy_conflict",
                "当前系统代理启用了认证或反向排除规则，暂不支持串联，请取消串联或手动配置",
            ));
        }
        let (host, port_str) = if let Some(after_open) = authority.strip_prefix('[') {
            let Some(close) = after_open.find(']') else {
                return Err(map_proxy_error_code("proxy_conflict"));
            };
            let rest = &after_open[close + 1..];
            let Some(port_part) = rest.strip_prefix(':') else {
                return Err(map_proxy_error_code("proxy_conflict"));
            };
            (&after_open[..close], port_part)
        } else {
            let Some((h, p)) = authority.rsplit_once(':') else {
                return Err(map_proxy_error_code("proxy_conflict"));
            };
            (h, p)
        };
        if host.is_empty() {
            return Err(map_proxy_error_code("proxy_conflict"));
        }
        let port = port_str
            .parse::<u16>()
            .ok()
            .filter(|&p| p > 0)
            .ok_or_else(|| map_proxy_error_code("proxy_conflict"))?;
        Ok(Some(UpstreamProxyEndpoint {
            protocol: without_scheme.0,
            host: host.to_owned(),
            port,
        }))
    }

    pub(crate) fn gnome_desired_map(spec: &ProxyPortSpec) -> BTreeMap<String, Option<String>> {
        let mut desired = BTreeMap::new();
        desired.insert(format!("{GNOME_BASE}|autoconfig-url"), Some("''".into()));
        desired.insert(format!("{GNOME_BASE}|ignore-hosts"), Some("[]".into()));
        desired.insert(format!("{GNOME_BASE}|use-same-proxy"), Some("false".into()));
        desired.insert(
            format!("{GNOME_BASE}.http|use-authentication"),
            Some("false".into()),
        );
        for protocol in ["http", "https", "ftp", "socks"] {
            let (host, port) = match protocol {
                "http" if spec.http_port > 0 => ("'127.0.0.1'", spec.http_port),
                "https" if spec.https_port > 0 => ("'127.0.0.1'", spec.https_port),
                "socks" if spec.socks_port > 0 => ("'127.0.0.1'", spec.socks_port),
                _ => ("''", 0),
            };
            desired.insert(format!("{GNOME_BASE}.{protocol}|host"), Some(host.into()));
            desired.insert(
                format!("{GNOME_BASE}.{protocol}|port"),
                Some(port.to_string()),
            );
        }
        desired.insert(format!("{GNOME_BASE}|mode"), Some("'manual'".into()));
        desired
    }

    pub(crate) fn kde_desired_map(spec: &ProxyPortSpec) -> BTreeMap<String, Option<String>> {
        let mut desired = BTreeMap::new();
        desired.insert(
            "httpProxy".into(),
            Some(if spec.http_port > 0 {
                format!("http://127.0.0.1:{}", spec.http_port)
            } else {
                String::new()
            }),
        );
        desired.insert(
            "httpsProxy".into(),
            Some(if spec.https_port > 0 {
                format!("http://127.0.0.1:{}", spec.https_port)
            } else {
                String::new()
            }),
        );
        desired.insert("ftpProxy".into(), Some(String::new()));
        desired.insert(
            "socksProxy".into(),
            Some(if spec.socks_port > 0 {
                format!("socks://127.0.0.1:{}", spec.socks_port)
            } else {
                String::new()
            }),
        );
        desired.insert("NoProxyFor".into(), Some(String::new()));
        desired.insert("ReversedException".into(), Some("false".into()));
        desired.insert("Proxy Config Script".into(), Some(String::new()));
        desired.insert("ProxyType".into(), Some("1".into()));
        desired
    }

    pub(crate) fn extract_gnome_upstream(
        values: &BTreeMap<String, Option<String>>,
        spec: &ProxyPortSpec,
    ) -> Result<Option<UpstreamProxyConfig>, SystemProxyError> {
        let mode = values
            .get(&format!("{GNOME_BASE}|mode"))
            .and_then(|v| v.as_deref());
        if mode == Some("'none'") {
            return Ok(None);
        }
        if !spec.chain_existing {
            return Err(map_proxy_error_code("proxy_conflict"));
        }
        if mode == Some("'auto'") {
            return Err(map_proxy_error_code("proxy_chain_pac_unsupported"));
        }
        if mode != Some("'manual'") {
            return Err(map_proxy_error_code("proxy_conflict"));
        }
        if values
            .get(&format!("{GNOME_BASE}.http|use-authentication"))
            .and_then(|v| v.as_deref())
            .is_some_and(|v| v.trim() == "true")
        {
            return Err(SystemProxyError::new(
                "proxy_conflict",
                "当前系统代理启用了认证或反向排除规则，暂不支持串联，请取消串联或手动配置",
            ));
        }
        let read_ep = |name: &str,
                       proto: UpstreamProxyProtocol|
         -> Result<Option<UpstreamProxyEndpoint>, SystemProxyError> {
            let host = unquote_gsettings(
                values
                    .get(&format!("{GNOME_BASE}.{name}|host"))
                    .and_then(|v| v.as_deref()),
            );
            let port_val = values
                .get(&format!("{GNOME_BASE}.{name}|port"))
                .and_then(|v| v.as_deref())
                .unwrap_or("")
                .trim()
                .parse::<i64>()
                .unwrap_or(0);
            if host.is_empty() || port_val <= 0 {
                return Ok(None);
            }
            if port_val > 65535 || host.contains('@') {
                return Err(map_proxy_error_code("proxy_conflict"));
            }
            Ok(Some(UpstreamProxyEndpoint {
                protocol: proto,
                host,
                port: port_val as u16,
            }))
        };

        let http = read_ep("http", UpstreamProxyProtocol::Http)?;
        let use_same = values
            .get(&format!("{GNOME_BASE}|use-same-proxy"))
            .and_then(|v| v.as_deref())
            .is_some_and(|v| v.trim() == "true");
        let https = if use_same {
            http.clone()
        } else {
            read_ep("https", UpstreamProxyProtocol::Http)?
        };
        let socks5 = read_ep("socks", UpstreamProxyProtocol::Socks5)?;
        let upstream = UpstreamProxyConfig {
            http,
            https,
            socks5,
            bypass: parse_gsettings_list(
                values
                    .get(&format!("{GNOME_BASE}|ignore-hosts"))
                    .and_then(|v| v.as_deref()),
            ),
            exclude_simple_hostnames: false,
        };
        if !upstream.has_endpoint() {
            return Ok(None);
        }
        if conflicts_with_local_ports(&upstream, spec) {
            return Err(map_proxy_error_code("proxy_chain_loop"));
        }
        Ok(Some(upstream))
    }

    pub(crate) fn extract_kde_upstream(
        values: &BTreeMap<String, Option<String>>,
        spec: &ProxyPortSpec,
    ) -> Result<Option<UpstreamProxyConfig>, SystemProxyError> {
        let mode = values
            .get("ProxyType")
            .and_then(|v| v.as_deref())
            .unwrap_or("0");
        if mode == "0" {
            return Ok(None);
        }
        if !spec.chain_existing {
            return Err(map_proxy_error_code("proxy_conflict"));
        }
        if mode == "2" {
            return Err(map_proxy_error_code("proxy_chain_pac_unsupported"));
        }
        if mode == "3" {
            return Ok(None);
        }
        if mode != "1" {
            return Err(map_proxy_error_code("proxy_conflict"));
        }
        if values
            .get("ReversedException")
            .and_then(|v| v.as_deref())
            .is_some_and(|v| v.trim().eq_ignore_ascii_case("true"))
        {
            return Err(SystemProxyError::new(
                "proxy_conflict",
                "当前系统代理启用了认证或反向排除规则，暂不支持串联，请取消串联或手动配置",
            ));
        }
        let http = parse_kde_proxy_url(
            values.get("httpProxy").and_then(|v| v.as_deref()),
            UpstreamProxyProtocol::Http,
        )?;
        let https = parse_kde_proxy_url(
            values.get("httpsProxy").and_then(|v| v.as_deref()),
            UpstreamProxyProtocol::Http,
        )?;
        let socks5 = parse_kde_proxy_url(
            values.get("socksProxy").and_then(|v| v.as_deref()),
            UpstreamProxyProtocol::Socks5,
        )?;
        let bypass = values
            .get("NoProxyFor")
            .and_then(|v| v.as_deref())
            .unwrap_or("")
            .split([',', ';'])
            .map(|p| p.trim().to_owned())
            .filter(|p| !p.is_empty())
            .collect();
        let upstream = UpstreamProxyConfig {
            http,
            https,
            socks5,
            bypass,
            exclude_simple_hostnames: false,
        };
        if !upstream.has_endpoint() {
            return Ok(None);
        }
        if conflicts_with_local_ports(&upstream, spec) {
            return Err(map_proxy_error_code("proxy_chain_loop"));
        }
        Ok(Some(upstream))
    }

    pub(crate) fn can_restore_map(
        current: &BTreeMap<String, Option<String>>,
        before: &BTreeMap<String, Option<String>>,
        desired: &BTreeMap<String, Option<String>>,
        attempted: &HashSet<String>,
        core_keys: &[String],
        uses_listener: impl Fn(&BTreeMap<String, Option<String>>) -> bool,
    ) -> Result<bool, SystemProxyError> {
        for key in core_keys {
            let value = current.get(key);
            let before_val = before.get(key);
            if value != before_val && (!attempted.contains(key) || value != desired.get(key)) {
                if uses_listener(current) {
                    return Err(map_proxy_error_code("proxy_restore_conflict"));
                }
                return Ok(false);
            }
        }
        Ok(true)
    }
}

#[cfg(target_os = "linux")]
mod linux_impl {
    use std::collections::BTreeMap;
    use std::path::PathBuf;
    use std::time::Duration;

    use tokio::process::Command;
    use tokio::sync::Mutex;

    use super::linux_parse::*;
    use super::*;

    const MISSING_SENTINEL: &str = "__PAGASHELL_ABSENT_PROXY_KEY__";

    #[derive(Clone)]
    enum LinuxBackendKind {
        Gnome {
            gsettings: PathBuf,
        },
        Kde {
            read_tool: PathBuf,
            write_tool: PathBuf,
            dbus_send: PathBuf,
        },
    }

    async fn run_tool(path: &PathBuf, args: &[&str]) -> Result<String, SystemProxyError> {
        let out = tokio::time::timeout(
            Duration::from_secs(15),
            Command::new(path).args(args).output(),
        )
        .await
        .map_err(|_| map_proxy_error_code("proxy_failed"))?
        .map_err(|_| map_proxy_error_code("proxy_failed"))?;
        if !out.status.success() {
            return Err(map_proxy_error_code("proxy_failed"));
        }
        let text = String::from_utf8_lossy(&out.stdout);
        Ok(text.trim_end_matches(['\r', '\n']).to_owned())
    }

    fn find_executable(name: &str) -> Option<PathBuf> {
        let path_env = std::env::var_os("PATH")?;
        for dir in std::env::split_paths(&path_env) {
            if dir.as_os_str().is_empty() {
                continue;
            }
            let candidate = dir.join(name);
            if candidate.is_file() {
                return Some(candidate);
            }
        }
        None
    }

    fn check_env_and_desktop() -> Result<String, SystemProxyError> {
        for var in [
            "http_proxy",
            "https_proxy",
            "all_proxy",
            "HTTP_PROXY",
            "HTTPS_PROXY",
            "ALL_PROXY",
        ] {
            if std::env::var(var).is_ok_and(|v| !v.trim().is_empty()) {
                return Err(map_proxy_error_code("proxy_conflict"));
            }
        }
        let desktop = std::env::var("XDG_CURRENT_DESKTOP")
            .or_else(|_| std::env::var("DESKTOP_SESSION"))
            .unwrap_or_default()
            .to_ascii_lowercase();
        if !desktop.is_empty()
            && !["kde", "plasma", "gnome", "unity", "budgie", "pantheon"]
                .iter()
                .any(|d| desktop.contains(d))
        {
            return Err(map_proxy_error_code("proxy_unsupported"));
        }
        Ok(desktop)
    }

    impl LinuxBackendKind {
        async fn read_key(&self, key: &str) -> Result<Option<String>, SystemProxyError> {
            match self {
                Self::Gnome { gsettings } => {
                    let parts: Vec<&str> = key.split('|').collect();
                    let val = run_tool(gsettings, &["get", parts[0], parts[1]]).await?;
                    Ok(Some(if val == "@as []" { "[]".into() } else { val }))
                }
                Self::Kde { read_tool, .. } => {
                    let val = run_tool(
                        read_tool,
                        &[
                            "--file",
                            "kioslaverc",
                            "--group",
                            "Proxy Settings",
                            "--key",
                            key,
                            "--default",
                            MISSING_SENTINEL,
                        ],
                    )
                    .await?;
                    Ok((val != MISSING_SENTINEL).then_some(val))
                }
            }
        }

        async fn write_key(&self, key: &str, value: Option<&str>) -> Result<(), SystemProxyError> {
            match self {
                Self::Gnome { gsettings } => {
                    let parts: Vec<&str> = key.split('|').collect();
                    let val = value.unwrap_or("");
                    run_tool(gsettings, &["set", parts[0], parts[1], val]).await?;
                    Ok(())
                }
                Self::Kde { write_tool, .. } => {
                    let mut args = vec![
                        "--file",
                        "kioslaverc",
                        "--group",
                        "Proxy Settings",
                        "--key",
                        key,
                    ];
                    match value {
                        Some(v) => args.push(v),
                        None => args.push("--delete"),
                    }
                    run_tool(write_tool, &args).await?;
                    Ok(())
                }
            }
        }

        async fn reload(&self) -> Result<(), SystemProxyError> {
            if let Self::Kde { dbus_send, .. } = self {
                run_tool(
                    dbus_send,
                    &[
                        "--session",
                        "--type=signal",
                        "/KIO/Scheduler",
                        "org.kde.KIO.Scheduler.reparseSlaveConfiguration",
                        "string:",
                    ],
                )
                .await?;
            }
            Ok(())
        }
    }

    struct LinuxLeaseInner {
        before: Option<BTreeMap<String, Option<String>>>,
        attempted: HashSet<String>,
        applied: bool,
    }

    pub(super) struct LinuxSystemProxyLease {
        spec: ProxyPortSpec,
        backend: LinuxBackendKind,
        desired: BTreeMap<String, Option<String>>,
        mode_key: String,
        core_keys: Vec<String>,
        preview: Option<UpstreamProxyConfig>,
        inner: Mutex<LinuxLeaseInner>,
    }

    impl LinuxSystemProxyLease {
        async fn read_all(&self) -> Result<BTreeMap<String, Option<String>>, SystemProxyError> {
            let mut map = BTreeMap::new();
            for key in self.desired.keys() {
                map.insert(key.clone(), self.backend.read_key(key).await?);
            }
            Ok(map)
        }

        fn extract_upstream(
            &self,
            values: &BTreeMap<String, Option<String>>,
        ) -> Result<Option<UpstreamProxyConfig>, SystemProxyError> {
            match self.backend {
                LinuxBackendKind::Gnome { .. } => extract_gnome_upstream(values, &self.spec),
                LinuxBackendKind::Kde { .. } => extract_kde_upstream(values, &self.spec),
            }
        }

        fn uses_listener(&self, values: &BTreeMap<String, Option<String>>) -> bool {
            match self.backend {
                LinuxBackendKind::Gnome { .. } => {
                    values
                        .get(&format!("{GNOME_BASE}|mode"))
                        .and_then(|v| v.as_deref())
                        == Some("'manual'")
                        && ["http", "https", "socks"].iter().any(|proto| {
                            let h_key = format!("{GNOME_BASE}.{proto}|host");
                            let p_key = format!("{GNOME_BASE}.{proto}|port");
                            self.desired.get(&h_key).and_then(|v| v.as_deref())
                                == Some("'127.0.0.1'")
                                && values.get(&h_key) == self.desired.get(&h_key)
                                && values.get(&p_key) == self.desired.get(&p_key)
                        })
                }
                LinuxBackendKind::Kde { .. } => {
                    values.get("ProxyType").and_then(|v| v.as_deref()) == Some("1")
                        && ["httpProxy", "httpsProxy", "socksProxy"].iter().any(|k| {
                            self.desired
                                .get(*k)
                                .and_then(|v| v.as_deref())
                                .is_some_and(|v| !v.is_empty())
                                && values.get(*k) == self.desired.get(*k)
                        })
                }
            }
        }

        async fn matches_expected(
            &self,
            before: &BTreeMap<String, Option<String>>,
            attempted: &HashSet<String>,
        ) -> Result<bool, SystemProxyError> {
            let current = self.read_all().await?;
            Ok(self.desired.keys().all(|key| {
                let target = if attempted.contains(key) {
                    self.desired.get(key)
                } else {
                    before.get(key)
                };
                current.get(key) == target
            }))
        }
    }

    impl SystemProxyLeaseHandle for LinuxSystemProxyLease {
        fn chained_upstream(&self) -> Option<UpstreamProxyConfig> {
            self.preview.clone()
        }

        fn apply(&self) -> BoxFuture<'_, Result<Option<UpstreamProxyConfig>, SystemProxyError>> {
            Box::pin(async move {
                let mut inner = self.inner.lock().await;
                if inner.applied {
                    return Ok(self.preview.clone());
                }
                if let LinuxBackendKind::Gnome { gsettings } = &self.backend {
                    for key in self.desired.keys() {
                        let parts: Vec<&str> = key.split('|').collect();
                        if run_tool(gsettings, &["writable", parts[0], parts[1]]).await? != "true" {
                            return Err(map_proxy_error_code("proxy_permission"));
                        }
                    }
                }
                let before = self.read_all().await?;
                let upstream = self.extract_upstream(&before)?;
                inner.before = Some(before.clone());
                inner.applied = true;
                for (key, desired_val) in &self.desired {
                    if self.backend.read_key(key).await? != before.get(key).cloned().unwrap_or(None)
                    {
                        return Err(map_proxy_error_code("proxy_conflict"));
                    }
                    if key == &self.mode_key
                        && !self.matches_expected(&before, &inner.attempted).await?
                    {
                        return Err(map_proxy_error_code("proxy_conflict"));
                    }
                    inner.attempted.insert(key.clone());
                    self.backend.write_key(key, desired_val.as_deref()).await?;
                    if self.backend.read_key(key).await? != *desired_val {
                        return Err(map_proxy_error_code("proxy_failed"));
                    }
                }
                if !self.matches_expected(&before, &inner.attempted).await? {
                    return Err(map_proxy_error_code("proxy_conflict"));
                }
                self.backend.reload().await?;
                Ok(upstream)
            })
        }

        fn restore(&self) -> BoxFuture<'_, Result<(), SystemProxyError>> {
            Box::pin(async move {
                let mut inner = self.inner.lock().await;
                if !inner.applied {
                    return Ok(());
                }
                let Some(before) = inner.before.clone() else {
                    inner.applied = false;
                    return Ok(());
                };
                if inner.attempted.is_empty() {
                    inner.applied = false;
                    return Ok(());
                }
                let current = self.read_all().await?;
                if !can_restore_map(
                    &current,
                    &before,
                    &self.desired,
                    &inner.attempted,
                    &self.core_keys,
                    |vals| self.uses_listener(vals),
                )? {
                    inner.applied = false;
                    return Ok(());
                }
                let mut order = vec![self.mode_key.clone()];
                let mut rest: Vec<String> = self
                    .desired
                    .keys()
                    .filter(|k| *k != &self.mode_key)
                    .cloned()
                    .collect();
                rest.reverse();
                order.extend(rest);
                for key in order {
                    if !inner.attempted.contains(&key) {
                        continue;
                    }
                    let current = self.read_all().await?;
                    if !can_restore_map(
                        &current,
                        &before,
                        &self.desired,
                        &inner.attempted,
                        &self.core_keys,
                        |vals| self.uses_listener(vals),
                    )? {
                        inner.applied = false;
                        return Ok(());
                    }
                    let cur_val = self.backend.read_key(&key).await?;
                    let target_desired = self.desired.get(&key).cloned().unwrap_or(None);
                    let target_before = before.get(&key).cloned().unwrap_or(None);
                    if cur_val == target_desired && cur_val != target_before {
                        self.backend
                            .write_key(&key, target_before.as_deref())
                            .await?;
                        if self.backend.read_key(&key).await? != target_before {
                            return Err(map_proxy_error_code("proxy_restore_failed"));
                        }
                    }
                }
                self.backend.reload().await?;
                inner.applied = false;
                inner.attempted.clear();
                inner.before = None;
                Ok(())
            })
        }
    }

    pub(super) async fn prepare_linux_lease(
        spec: ProxyPortSpec,
    ) -> Result<Arc<LinuxSystemProxyLease>, SystemProxyError> {
        let desktop = check_env_and_desktop()?;
        let (backend, desired, mode_key, core_keys) =
            if desktop.contains("kde") || desktop.contains("plasma") {
                let mut found = None;
                for ver in ["6", "5"] {
                    if let (Some(r), Some(w)) = (
                        find_executable(&format!("kreadconfig{ver}")),
                        find_executable(&format!("kwriteconfig{ver}")),
                    ) {
                        found = Some((r, w));
                        break;
                    }
                }
                let (Some((read_tool, write_tool)), Some(dbus_send)) =
                    (found, find_executable("dbus-send"))
                else {
                    return Err(map_proxy_error_code("proxy_unsupported"));
                };
                let desired = kde_desired_map(&spec);
                let core_keys = vec![
                    "ProxyType".into(),
                    "httpProxy".into(),
                    "httpsProxy".into(),
                    "ftpProxy".into(),
                    "socksProxy".into(),
                ];
                (
                    LinuxBackendKind::Kde {
                        read_tool,
                        write_tool,
                        dbus_send,
                    },
                    desired,
                    "ProxyType".into(),
                    core_keys,
                )
            } else {
                let Some(gsettings) = find_executable("gsettings") else {
                    return Err(map_proxy_error_code("proxy_unsupported"));
                };
                let schemas = run_tool(&gsettings, &["list-schemas"]).await?;
                if !schemas.lines().any(|line| line.trim() == GNOME_BASE) {
                    return Err(map_proxy_error_code("proxy_unsupported"));
                }
                let desired = gnome_desired_map(&spec);
                let core_keys: Vec<String> = desired
                    .keys()
                    .filter(|k| {
                        k.ends_with("|host")
                            || k.ends_with("|port")
                            || *k == &format!("{GNOME_BASE}|mode")
                    })
                    .cloned()
                    .collect();
                (
                    LinuxBackendKind::Gnome { gsettings },
                    desired,
                    format!("{GNOME_BASE}|mode"),
                    core_keys,
                )
            };

        let mut lease = LinuxSystemProxyLease {
            spec,
            backend,
            desired,
            mode_key,
            core_keys,
            preview: None,
            inner: Mutex::new(LinuxLeaseInner {
                before: None,
                attempted: HashSet::new(),
                applied: false,
            }),
        };
        let snapshot = lease.read_all().await?;
        lease.preview = lease.extract_upstream(&snapshot)?;
        Ok(Arc::new(lease))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn win_settings_lifecycle_and_partial_takeover_checks() {
        use win_settings::*;

        let before = WinSettings {
            flags: K_DIRECT | K_MANUAL | K_AUTO_DETECT,
            server: "127.0.0.1:7890".into(),
            bypass: "localhost;<local>".into(),
        };
        let upstream = parse_upstream(&before).unwrap();
        assert_eq!(upstream.http.as_ref().unwrap().port, 7890);
        assert!(conflicts_with_local_ports(
            &upstream,
            &ProxyPortSpec {
                http_port: 7890,
                https_port: 7890,
                socks_port: 0,
                chain_existing: true,
            }
        ));

        let installed = local_settings(&before, 18080, 18080);
        assert_eq!(installed.flags & (K_PAC | K_AUTO_DETECT), 0);
        assert!(matches_installed(&installed, &installed));
        assert_eq!(
            manual_owner(&installed, &installed),
            ManualProxyOwner::Local
        );

        let mixed = WinSettings {
            flags: installed.flags,
            server: "http=127.0.0.1:18080,10.0.0.1:8888".into(),
            bypass: installed.bypass.clone(),
        };
        assert_eq!(manual_owner(&mixed, &installed), ManualProxyOwner::Mixed);
        assert!(!should_restore(&mixed, &before, &installed));

        let full_other = WinSettings {
            flags: installed.flags,
            server: "http=10.0.0.2:9000".into(),
            bypass: "corp.local".into(),
        };
        assert_eq!(
            manual_owner(&full_other, &installed),
            ManualProxyOwner::Other
        );
        assert!(!should_restore(&full_other, &before, &installed));

        let restored = restore_manual(&installed, &before, &installed);
        assert_eq!(restored, before);
    }

    #[test]
    fn linux_parse_handles_gnome_kde_and_loops() {
        use linux_parse::*;

        let mut gnome = std::collections::BTreeMap::new();
        gnome.insert(format!("{GNOME_BASE}|mode"), Some("'manual'".into()));
        gnome.insert(format!("{GNOME_BASE}|use-same-proxy"), Some("true".into()));
        gnome.insert(
            format!("{GNOME_BASE}.http|host"),
            Some("'127.0.0.1'".into()),
        );
        gnome.insert(format!("{GNOME_BASE}.http|port"), Some("7890".into()));
        gnome.insert(
            format!("{GNOME_BASE}|ignore-hosts"),
            Some("['localhost', '10.0.0.0/8']".into()),
        );

        let up = extract_gnome_upstream(
            &gnome,
            &ProxyPortSpec {
                http_port: 18080,
                https_port: 18080,
                socks_port: 1080,
                chain_existing: true,
            },
        )
        .unwrap()
        .unwrap();
        assert_eq!(up.https.as_ref().unwrap().port, 7890);
        assert_eq!(up.bypass, vec!["localhost", "10.0.0.0/8"]);

        let loop_err = extract_gnome_upstream(
            &gnome,
            &ProxyPortSpec {
                http_port: 7890,
                https_port: 7890,
                socks_port: 0,
                chain_existing: true,
            },
        )
        .unwrap_err();
        assert_eq!(loop_err.code, "proxy_chain_loop");

        let mut kde = std::collections::BTreeMap::new();
        kde.insert("ProxyType".into(), Some("2".into()));
        let pac_err = extract_kde_upstream(
            &kde,
            &ProxyPortSpec {
                http_port: 18080,
                https_port: 18080,
                socks_port: 0,
                chain_existing: true,
            },
        )
        .unwrap_err();
        assert_eq!(pac_err.code, "proxy_chain_pac_unsupported");

        // Exercise gnome_desired_map, kde_desired_map, and can_restore_map across all platforms.
        let spec = ProxyPortSpec {
            http_port: 18080,
            https_port: 18080,
            socks_port: 1080,
            chain_existing: true,
        };
        let gnome_desired = gnome_desired_map(&spec);
        assert_eq!(
            gnome_desired
                .get(&format!("{GNOME_BASE}|mode"))
                .unwrap()
                .as_deref(),
            Some("'manual'")
        );
        let kde_desired = kde_desired_map(&spec);
        assert_eq!(
            kde_desired.get("httpProxy").unwrap().as_deref(),
            Some("http://127.0.0.1:18080")
        );
        let before_kde = std::collections::BTreeMap::from([("ProxyType".into(), Some("0".into()))]);
        let mut partial_kde = kde_desired.clone();
        partial_kde.insert("httpsProxy".into(), Some("http://10.0.0.2:8888".into()));
        let attempted: HashSet<String> = kde_desired.keys().cloned().collect();
        let core = vec!["ProxyType".into(), "httpsProxy".into()];
        let err = can_restore_map(
            &partial_kde,
            &before_kde,
            &kde_desired,
            &attempted,
            &core,
            |_| true,
        )
        .unwrap_err();
        assert_eq!(err.code, "proxy_restore_conflict");
        assert!(can_restore_map(
            &kde_desired,
            &before_kde,
            &kde_desired,
            &attempted,
            &core,
            |_| true
        )
        .unwrap());
    }

    #[test]
    fn mac_scutil_and_networksetup_parsers_detect_local_listeners() {
        let scutil = mac_parse::ScutilProxyValues::parse(
            "<dictionary> {\n  HTTPEnable : 1\n  HTTPProxy : 127.0.0.1\n  HTTPPort : 18080\n}\n",
        );
        assert!(scutil.references_listener(&HashSet::from([18080])));
        assert!(!scutil.references_listener(&HashSet::from([19090])));

        let ns = "An asterisk (*) denotes that a network service is disabled.\nWi-Fi\n*Thunderbolt Bridge\n";
        assert_eq!(
            mac_parse::parse_networksetup_services(ns),
            vec!["Wi-Fi", "Thunderbolt Bridge"]
        );
        assert!(mac_parse::networksetup_entry_references_listener(
            "Enabled: Yes\nServer: 127.0.0.1\nPort: 18080\n",
            &HashSet::from([18080])
        ));
    }

    #[cfg(target_os = "macos")]
    #[tokio::test]
    async fn mac_proxy_socket_protocol_handles_apply_error_and_restore() {
        use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
        use tokio::net::{UnixListener, UnixStream};

        let dir = tempfile::tempdir().unwrap();
        let sock_path = dir.path().join("network.sock");
        let listener = UnixListener::bind(&sock_path).unwrap();

        let server_task = tokio::spawn(async move {
            let (stream, _) = listener.accept().await.unwrap();
            let (read, mut write) = stream.into_split();
            let mut reader = BufReader::new(read);
            let mut line = String::new();
            reader.read_line(&mut line).await.unwrap();
            assert!(line.contains("\"withTun\":true"));
            write
                .write_all(
                    b"{\"http\":{\"protocol\":\"http\",\"host\":\"127.0.0.1\",\"port\":7890},\"bypass\":[\"localhost\"],\"excludeSimpleHostnames\":true}\n",
                )
                .await
                .unwrap();

            line.clear();
            reader.read_line(&mut line).await.unwrap();
            assert_eq!(line.trim(), "apply");
            write.write_all(b"applied\n").await.unwrap();

            line.clear();
            reader.read_line(&mut line).await.unwrap();
            assert_eq!(line.trim(), "restore");
            write.write_all(b"restored\n").await.unwrap();
        });

        let client = UnixStream::connect(&sock_path).await.unwrap();
        let lease = macos_impl::test_mac_lease(
            client,
            ProxyPortSpec {
                http_port: 18080,
                https_port: 18080,
                socks_port: 0,
                chain_existing: true,
            },
            true,
        )
        .await
        .unwrap();
        let upstream = lease.chained_upstream().unwrap();
        assert_eq!(upstream.http.as_ref().unwrap().port, 7890);
        assert!(upstream.exclude_simple_hostnames);

        let applied = lease.apply().await.unwrap().unwrap();
        assert_eq!(applied.http.unwrap().port, 7890);
        lease.restore().await.unwrap();
        server_task.await.unwrap();
    }
}
