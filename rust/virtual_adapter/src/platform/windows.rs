use std::collections::HashMap;
use std::ffi::OsString;
use std::fs::{File, OpenOptions};
use std::io::{self, Read};
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr};
use std::os::windows::ffi::{OsStrExt, OsStringExt};
use std::os::windows::io::{AsRawSocket, FromRawHandle};
use std::path::{Path, PathBuf};
use std::ptr;
use std::sync::mpsc;
use std::thread;
use std::time::Duration;

use anyhow::{bail, Result};
use ipnet::IpNet;
use serde::Deserialize;
use serde_json::json;
use sha2::{Digest, Sha256};
use socket2::Socket;
use tokio::io::AsyncWriteExt;
use tokio::process::Command;
use tokio::time::timeout;
use windows_sys::core::{PCWSTR, PWSTR};
use windows_sys::Win32::Foundation::{
    CloseHandle, FreeLibrary, GetLastError, LocalFree, ERROR_ALREADY_EXISTS, ERROR_BUFFER_OVERFLOW,
    ERROR_NO_DATA, GENERIC_ALL, GENERIC_READ, GENERIC_WRITE, HANDLE, HLOCAL, HMODULE,
    INVALID_HANDLE_VALUE, NO_ERROR, WAIT_ABANDONED, WAIT_OBJECT_0,
};
use windows_sys::Win32::NetworkManagement::IpHelper::{
    GetAdaptersAddresses, IP_ADAPTER_ADDRESSES_LH, MIB_IF_TYPE_LOOPBACK,
};
use windows_sys::Win32::NetworkManagement::Ndis::IfOperStatusUp;
use windows_sys::Win32::Networking::WinSock::{
    setsockopt, AF_INET, AF_INET6, AF_UNSPEC, IPPROTO_IP, IPPROTO_IPV6, IPV6_UNICAST_IF,
    IP_UNICAST_IF, SOCKADDR_IN, SOCKADDR_IN6, SOCKET,
};
use windows_sys::Win32::Security::Authorization::{
    ConvertStringSecurityDescriptorToSecurityDescriptorW, ConvertStringSidToSidW,
    GetNamedSecurityInfoW, SetNamedSecurityInfoW, SDDL_REVISION_1, SE_FILE_OBJECT,
};
use windows_sys::Win32::Security::{
    CreateWellKnownSid, EqualSid, GetAce, GetSecurityDescriptorDacl, GetSecurityDescriptorOwner,
    GetTokenInformation, TokenElevation, WinBuiltinAdministratorsSid, WinLocalSystemSid,
    ACCESS_ALLOWED_ACE, ACL, DACL_SECURITY_INFORMATION, INHERIT_ONLY_ACE,
    OWNER_SECURITY_INFORMATION, PROTECTED_DACL_SECURITY_INFORMATION, PSECURITY_DESCRIPTOR, PSID,
    SECURITY_ATTRIBUTES, TOKEN_ELEVATION, TOKEN_QUERY,
};
use windows_sys::Win32::Storage::FileSystem::{
    CreateDirectoryW, CreateFileW, GetFileAttributesW, GetFileInformationByHandle,
    BY_HANDLE_FILE_INFORMATION, DELETE, FILE_ATTRIBUTE_DIRECTORY, FILE_ATTRIBUTE_REPARSE_POINT,
    FILE_FLAG_OPEN_REPARSE_POINT, FILE_SHARE_READ, INVALID_FILE_ATTRIBUTES, OPEN_EXISTING,
    WRITE_DAC, WRITE_OWNER,
};
use windows_sys::Win32::System::Com::CoTaskMemFree;
use windows_sys::Win32::System::LibraryLoader::{LoadLibraryExW, LOAD_LIBRARY_SEARCH_SYSTEM32};
use windows_sys::Win32::System::SystemInformation::GetSystemWindowsDirectoryW;
use windows_sys::Win32::System::SystemServices::{ACCESS_ALLOWED_ACE_TYPE, ACCESS_DENIED_ACE_TYPE};
use windows_sys::Win32::System::Threading::{
    CreateMutexW, GetCurrentProcess, OpenProcessToken, ReleaseMutex, WaitForSingleObject,
    CREATE_NO_WINDOW,
};
use windows_sys::Win32::UI::Shell::{FOLDERID_ProgramFiles, SHGetKnownFolderPath};

use super::{contains_address, interface_by_name, NetInterface};
use crate::config::{dns_overlap, route_prefix, AddressSet, HostRoute, Plan, ADDRESS_SETS};
use crate::install::installation_digest;

const INSTALLATION_SECURITY: &str = "O:BAG:BAD:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)(A;OICI;GRGX;;;BU)";
const TRUSTED_INSTALLER_SID: &str =
    "S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464";

fn to_wide_null(s: &str) -> Vec<u16> {
    let mut wide: Vec<u16> = OsString::from(s).encode_wide().collect();
    wide.push(0);
    wide
}

fn path_to_wide_null(path: &Path) -> Vec<u16> {
    let mut wide: Vec<u16> = path.as_os_str().encode_wide().collect();
    wide.push(0);
    wide
}

unsafe fn pwstr_to_string(ptr: PWSTR) -> String {
    if ptr.is_null() {
        return String::new();
    }
    let mut len = 0usize;
    while *ptr.add(len) != 0 {
        len += 1;
    }
    let slice = std::slice::from_raw_parts(ptr, len);
    OsString::from_wide(slice).to_string_lossy().into_owned()
}

/// Holds the global Windows named mutex on a dedicated OS thread so async task
/// migration across Tokio worker threads can never violate thread-affine mutex
/// ownership.
pub struct NetworkLock {
    release_tx: Option<mpsc::Sender<()>>,
    join: Option<thread::JoinHandle<()>>,
}

impl Drop for NetworkLock {
    fn drop(&mut self) {
        if let Some(tx) = self.release_tx.take() {
            let _ = tx.send(());
        }
        if let Some(join) = self.join.take() {
            let _ = join.join();
        }
    }
}

pub fn lock_network() -> Result<NetworkLock> {
    let (ready_tx, ready_rx) = mpsc::channel::<Result<()>>();
    let (release_tx, release_rx) = mpsc::channel::<()>();
    let join = thread::spawn(move || {
        let name = to_wide_null(r"Global\PagaShell.ProxyTUN");
        let handle = unsafe { CreateMutexW(ptr::null(), 0, name.as_ptr()) };
        if handle.is_null() {
            let _ = ready_tx.send(Err(io::Error::last_os_error().into()));
            return;
        }
        let wait = unsafe { WaitForSingleObject(handle, 0) };
        if wait != WAIT_OBJECT_0 && wait != WAIT_ABANDONED {
            unsafe {
                CloseHandle(handle);
            }
            let _ = ready_tx.send(Err(anyhow::anyhow!("another TUN helper owns the network")));
            return;
        }
        let _ = ready_tx.send(Ok(()));
        let _ = release_rx.recv();
        unsafe {
            ReleaseMutex(handle);
            CloseHandle(handle);
        }
    });

    match ready_rx.recv() {
        Ok(Ok(())) => Ok(NetworkLock {
            release_tx: Some(release_tx),
            join: Some(join),
        }),
        Ok(Err(err)) => {
            let _ = join.join();
            Err(err)
        }
        Err(err) => {
            let _ = join.join();
            Err(err.into())
        }
    }
}

pub struct DriverGuard {
    module: HMODULE,
    _file: File,
}

// HMODULE is a process-wide handle safe to release from any thread.
unsafe impl Send for DriverGuard {}

impl Drop for DriverGuard {
    fn drop(&mut self) {
        unsafe {
            FreeLibrary(self.module);
        }
    }
}

pub fn verify_driver() -> Result<DriverGuard> {
    let exe = std::env::current_exe()?;
    let dir = exe
        .parent()
        .ok_or_else(|| anyhow::anyhow!("missing executable parent directory"))?;
    verify_installation_driver(dir)
}

fn win_tun_digest() -> &'static str {
    #[cfg(target_arch = "x86_64")]
    {
        "e5da8447dc2c320edc0fc52fa01885c103de8c118481f683643cacc3220dafce"
    }
    #[cfg(target_arch = "aarch64")]
    {
        "f7ba89005544be9d85231a9e0d5f23b2d15b3311667e2dad0debd344918a3f80"
    }
    #[cfg(not(any(target_arch = "x86_64", target_arch = "aarch64")))]
    {
        ""
    }
}

fn hex_encode(bytes: &[u8]) -> String {
    let mut out = String::with_capacity(bytes.len() * 2);
    for b in bytes {
        use std::fmt::Write;
        let _ = write!(&mut out, "{b:02x}");
    }
    out
}

fn verify_installation_driver(dir: &Path) -> Result<DriverGuard> {
    let dll = dir.join("wintun.dll");
    let wide = path_to_wide_null(&dll);
    // Keep a read-only share open until the verified DLL is mapped. No other
    // process can replace it between the checksum and the Wintun API call.
    let handle = unsafe {
        CreateFileW(
            wide.as_ptr(),
            GENERIC_READ,
            FILE_SHARE_READ,
            ptr::null(),
            OPEN_EXISTING,
            FILE_FLAG_OPEN_REPARSE_POINT,
            ptr::null_mut(),
        )
    };
    if handle == INVALID_HANDLE_VALUE {
        return Err(io::Error::last_os_error().into());
    }
    let mut file = unsafe { File::from_raw_handle(handle) };
    let mut info: BY_HANDLE_FILE_INFORMATION = unsafe { std::mem::zeroed() };
    if unsafe { GetFileInformationByHandle(handle, &mut info) } == 0
        || (info.dwFileAttributes & (FILE_ATTRIBUTE_REPARSE_POINT | FILE_ATTRIBUTE_DIRECTORY)) != 0
    {
        bail!("unsafe Wintun DLL");
    }
    let mut hasher = Sha256::new();
    let mut total = 0usize;
    let mut buf = [0u8; 16 * 1024];
    loop {
        let remaining = (1usize << 20).saturating_sub(total);
        if remaining == 0 {
            bail!("Wintun DLL digest mismatch");
        }
        let max_read = remaining.min(buf.len());
        let n = file.read(&mut buf[..max_read])?;
        if n == 0 {
            break;
        }
        total += n;
        hasher.update(&buf[..n]);
    }
    let digest = hex_encode(&hasher.finalize());
    if digest != win_tun_digest() {
        bail!("Wintun DLL digest mismatch");
    }
    let module =
        unsafe { LoadLibraryExW(wide.as_ptr(), ptr::null_mut(), LOAD_LIBRARY_SEARCH_SYSTEM32) };
    if module.is_null() {
        return Err(io::Error::last_os_error().into());
    }
    Ok(DriverGuard {
        module,
        _file: file,
    })
}

pub fn list_interfaces() -> Result<Vec<NetInterface>> {
    let mut buf_len: u32 = 32 * 1024;
    let mut buf: Vec<u8>;
    loop {
        buf = vec![0u8; buf_len as usize];
        let rc = unsafe {
            GetAdaptersAddresses(
                AF_UNSPEC as u32,
                0,
                ptr::null_mut(),
                buf.as_mut_ptr() as *mut IP_ADAPTER_ADDRESSES_LH,
                &mut buf_len,
            )
        };
        if rc == NO_ERROR {
            break;
        }
        if rc == ERROR_NO_DATA {
            return Ok(Vec::new());
        }
        if rc == ERROR_BUFFER_OVERFLOW {
            continue;
        }
        bail!("GetAdaptersAddresses failed with error {rc}");
    }

    let mut result = Vec::new();
    let mut cur = buf.as_ptr() as *const IP_ADAPTER_ADDRESSES_LH;
    while !cur.is_null() {
        let adapter = unsafe { &*cur };
        cur = adapter.Next;
        let name = unsafe { pwstr_to_string(adapter.FriendlyName) };
        let v4_idx = unsafe { adapter.Anonymous1.Anonymous.IfIndex };
        let index = if v4_idx != 0 {
            v4_idx
        } else {
            adapter.Ipv6IfIndex
        };
        let up = adapter.OperStatus == IfOperStatusUp;
        let loopback = adapter.IfType == MIB_IF_TYPE_LOOPBACK;
        let mut addrs = Vec::new();
        let mut unicast = adapter.FirstUnicastAddress;
        while !unicast.is_null() {
            let entry = unsafe { &*unicast };
            unicast = entry.Next;
            let sa = entry.Address.lpSockaddr;
            if sa.is_null() {
                continue;
            }
            let family = unsafe { (*sa).sa_family };
            if family == AF_INET {
                let sin = unsafe { &*(sa as *const SOCKADDR_IN) };
                let raw = unsafe { sin.sin_addr.S_un.S_addr };
                addrs.push(IpAddr::V4(Ipv4Addr::from(u32::from_be(raw))));
            } else if family == AF_INET6 {
                let sin6 = unsafe { &*(sa as *const SOCKADDR_IN6) };
                let raw = unsafe { sin6.sin6_addr.u.Byte };
                addrs.push(IpAddr::V6(Ipv6Addr::from(raw)));
            }
        }
        result.push(NetInterface {
            name,
            index,
            up,
            loopback,
            addrs,
        });
    }
    Ok(result)
}

pub fn choose_interface(id: &str) -> Result<String> {
    let name = format!("PagaShellTun-{id}");
    if interface_by_name(&name).is_ok() {
        bail!("interface already exists");
    }
    Ok(name)
}

fn windows_root() -> Result<String> {
    let mut buf = vec![0u16; 32768];
    let count = unsafe { GetSystemWindowsDirectoryW(buf.as_mut_ptr(), buf.len() as u32) } as usize;
    if count == 0 || count >= buf.len() {
        return Err(io::Error::last_os_error().into());
    }
    Ok(OsString::from_wide(&buf[..count])
        .to_string_lossy()
        .into_owned())
}

fn base64_encode(input: &[u8]) -> String {
    const TABLE: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::with_capacity(input.len().div_ceil(3) * 4);
    for chunk in input.chunks(3) {
        let b0 = chunk[0] as u32;
        let b1 = if chunk.len() > 1 { chunk[1] as u32 } else { 0 };
        let b2 = if chunk.len() > 2 { chunk[2] as u32 } else { 0 };
        let triple = (b0 << 16) | (b1 << 8) | b2;
        out.push(TABLE[((triple >> 18) & 0x3f) as usize] as char);
        out.push(TABLE[((triple >> 12) & 0x3f) as usize] as char);
        out.push(if chunk.len() > 1 {
            TABLE[((triple >> 6) & 0x3f) as usize] as char
        } else {
            '='
        });
        out.push(if chunk.len() > 2 {
            TABLE[(triple & 0x3f) as usize] as char
        } else {
            '='
        });
    }
    out
}

async fn powershell(limit: Duration, statement: &str) -> Result<Vec<u8>> {
    powershell_with_input(limit, statement, None).await
}

async fn powershell_with_input(
    limit: Duration,
    statement: &str,
    input: Option<serde_json::Value>,
) -> Result<Vec<u8>> {
    let root = windows_root()?;
    let header = "\n$ErrorActionPreference = 'Stop'\n$env:PSModulePath = (Join-Path $PSHOME 'Modules') + ';' + (Join-Path $env:SystemRoot 'System32\\WindowsPowerShell\\v1.0\\Modules')\n[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)\n";
    let full = format!("{header}{statement}");
    let mut utf16le = Vec::with_capacity(full.len() * 2);
    for unit in full.encode_utf16() {
        utf16le.extend_from_slice(&unit.to_le_bytes());
    }
    let encoded = base64_encode(&utf16le);
    let ps_exe = Path::new(&root)
        .join("System32")
        .join("WindowsPowerShell")
        .join("v1.0")
        .join("powershell.exe");

    let mut cmd = Command::new(ps_exe);
    cmd.args([
        "-NoLogo",
        "-NoProfile",
        "-NonInteractive",
        "-EncodedCommand",
        &encoded,
    ])
    .creation_flags(CREATE_NO_WINDOW)
    .env_clear()
    .env("SystemRoot", &root)
    .env("PATH", Path::new(&root).join("System32"))
    .env(
        "PSModulePath",
        Path::new(&root)
            .join("System32")
            .join("WindowsPowerShell")
            .join("v1.0")
            .join("Modules"),
    )
    .stdout(std::process::Stdio::piped())
    .stderr(std::process::Stdio::piped())
    .kill_on_drop(true);

    if input.is_some() {
        cmd.stdin(std::process::Stdio::piped());
    } else {
        cmd.stdin(std::process::Stdio::null());
    }

    let mut child = cmd.spawn()?;
    if let Some(payload) = input {
        let data = serde_json::to_vec(&payload)?;
        if let Some(mut stdin) = child.stdin.take() {
            stdin.write_all(&data).await?;
            stdin.shutdown().await?;
        }
    }
    let output = timeout(limit, child.wait_with_output())
        .await
        .map_err(|_| anyhow::anyhow!("PowerShell command timed out"))??;
    if !output.status.success() {
        bail!("PowerShell command failed: {}", output.status);
    }
    Ok(output.stdout)
}

pub async fn configure_interface(
    iface: &str,
    addresses: AddressSet,
    limit: Duration,
) -> Result<()> {
    powershell_with_input(
        limit,
        r#"
$p = [Console]::In.ReadToEnd() | ConvertFrom-Json
Set-NetIPInterface -InterfaceAlias $p.iface -AddressFamily IPv6 -DadTransmits 0 -RouterDiscovery Disabled
foreach ($value in $p.addresses) {
  $a = $value.Split('/')
  New-NetIPAddress -InterfaceAlias $p.iface -IPAddress $a[0] -PrefixLength ([byte] $a[1]) -PolicyStore ActiveStore | Out-Null
}
"#,
        Some(json!({
            "iface": iface,
            "addresses": [addresses.link4, addresses.link6],
        })),
    )
    .await?;
    Ok(())
}

#[derive(Deserialize)]
#[serde(rename_all = "PascalCase")]
struct WinRouteEntry {
    destination_prefix: String,
    interface_alias: String,
}

pub async fn read_routes(limit: Duration) -> Result<Vec<HostRoute>> {
    let out = powershell(
        limit,
        "ConvertTo-Json -Compress -InputObject @(Get-NetRoute -PolicyStore ActiveStore | Select-Object DestinationPrefix, InterfaceAlias)",
    )
    .await?;
    let entries: Vec<WinRouteEntry> = serde_json::from_slice(&out)?;
    let mut routes = Vec::with_capacity(entries.len());
    for row in entries {
        if let Some(p) = route_prefix(&row.destination_prefix) {
            routes.push(HostRoute {
                block: p,
                iface: row.interface_alias,
            });
        }
    }
    Ok(routes)
}

pub struct RouteUndo {
    iface: String,
    routes: Vec<String>,
}

impl RouteUndo {
    pub async fn undo(&self, limit: Duration) -> Result<()> {
        remove_windows_routes(
            limit,
            json!({
                "iface": self.iface,
                "routes": self.routes,
            }),
        )
        .await
    }

    pub fn merge(&mut self, other: RouteUndo) {
        for route in other.routes {
            if !self.routes.contains(&route) {
                self.routes.push(route);
            }
        }
    }

    pub async fn remove_routes(&mut self, routes: &[String], limit: Duration) -> Result<()> {
        if routes.is_empty() {
            return Ok(());
        }
        remove_windows_routes(
            limit,
            json!({
                "iface": self.iface,
                "routes": routes,
            }),
        )
        .await?;
        self.routes.retain(|route| !routes.contains(route));
        Ok(())
    }
}

pub async fn configure_routes(
    iface: &str,
    routes: &[String],
    limit: Duration,
) -> (RouteUndo, Result<()>) {
    let undo = RouteUndo {
        iface: iface.to_string(),
        routes: routes.to_vec(),
    };
    let res = powershell_with_input(
        limit,
        r#"
$p = [Console]::In.ReadToEnd() | ConvertFrom-Json
foreach ($route in $p.routes) {
  $hop = if ($route.Contains(':')) { '::' } else { '0.0.0.0' }
  New-NetRoute -DestinationPrefix $route -InterfaceAlias $p.iface -NextHop $hop -RouteMetric 0 -PolicyStore ActiveStore | Out-Null
}
"#,
        Some(json!({
            "iface": iface,
            "routes": routes,
        })),
    )
    .await
    .map(|_| ());
    (undo, res)
}

async fn remove_windows_routes(limit: Duration, input: serde_json::Value) -> Result<()> {
    powershell_with_input(
        limit,
        r#"
$p = [Console]::In.ReadToEnd() | ConvertFrom-Json
Get-NetRoute -PolicyStore ActiveStore | Where-Object {
  $_.InterfaceAlias -eq $p.iface -and ($p.all -or $_.DestinationPrefix -in $p.routes) -and
  $_.RouteMetric -eq 0 -and $_.NextHop -in @('0.0.0.0','::')
} | Remove-NetRoute -Confirm:$false
"#,
        Some(input),
    )
    .await?;
    Ok(())
}

pub async fn route_interface(address: &str, limit: Duration) -> Result<String> {
    let interfaces = route_interfaces(&[address.to_string()], limit).await?;
    if let Some(name) = interfaces.get(address) {
        if !name.is_empty() {
            return Ok(name.clone());
        }
    }
    bail!("no unique route interface")
}

pub async fn route_interfaces(
    addresses: &[String],
    limit: Duration,
) -> Result<HashMap<String, String>> {
    if addresses.is_empty() {
        return Ok(HashMap::new());
    }
    let out = powershell_with_input(
        limit,
        r#"
$p = [Console]::In.ReadToEnd() | ConvertFrom-Json
$selected = @{}
foreach ($address in $p.addresses) {
  $links = @(Find-NetRoute -RemoteIPAddress $address -ErrorAction SilentlyContinue |
    Where-Object { $_.DestinationPrefix } | Select-Object -ExpandProperty InterfaceAlias -Unique)
  if ($links.Count -eq 1) { $selected[$address] = $links[0] }
}
ConvertTo-Json -InputObject $selected -Compress
"#,
        Some(json!({ "addresses": addresses })),
    )
    .await?;
    let result: HashMap<String, String> = serde_json::from_slice(&out)?;
    Ok(result)
}

pub fn bind_original_socket(sock: &Socket, iface: &NetInterface, ipv6: bool) -> io::Result<()> {
    let raw = sock.as_raw_socket() as SOCKET;
    let (level, opt, val) = if ipv6 {
        (IPPROTO_IPV6, IPV6_UNICAST_IF, iface.index)
    } else {
        (IPPROTO_IP, IP_UNICAST_IF, iface.index.to_be())
    };
    let rc = unsafe {
        setsockopt(
            raw,
            level,
            opt,
            (&val as *const u32).cast::<u8>(),
            std::mem::size_of::<u32>() as i32,
        )
    };
    if rc != 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}

pub async fn check_dns(plan: &Plan, probe: &str, limit: Duration) -> Result<()> {
    let out = powershell(
        limit,
        "Get-DnsClientNrptPolicy -Effective | ForEach-Object { $_.Namespace }",
    )
    .await?;
    let text = String::from_utf8_lossy(&out);
    for existing in text.split_whitespace() {
        if dns_overlap(existing, probe)
            || plan.exact.iter().any(|name| dns_overlap(existing, name))
            || plan.suffix.iter().any(|name| dns_overlap(existing, name))
        {
            bail!("a resolver already handles the domain");
        }
    }
    Ok(())
}

pub struct DnsUndo {
    marker: String,
    dns: String,
}

impl DnsUndo {
    pub async fn undo(&self, limit: Duration) -> Result<()> {
        remove_windows_dns(limit, &self.marker, &[self.dns.as_str()]).await
    }
}

pub async fn configure_dns(
    plan: &Plan,
    probe: &str,
    _iface: &str,
    dns: &str,
    limit: Duration,
) -> (Option<DnsUndo>, Result<()>) {
    let marker = format!("PagaShell TUN {probe}");
    let mut names = plan.exact.clone();
    names.extend(plan.resolver_domains(probe));
    for suffix in &plan.suffix {
        names.push(format!(".{suffix}"));
    }
    let undo = Some(DnsUndo {
        marker: marker.clone(),
        dns: dns.to_string(),
    });
    let res = powershell_with_input(
        limit,
        r#"
$p = [Console]::In.ReadToEnd() | ConvertFrom-Json
Add-DnsClientNrptRule -Namespace ([string[]] $p.names) -NameServers $p.dns -DisplayName $p.marker
Clear-DnsClientCache"#,
        Some(json!({
            "marker": marker,
            "dns": dns,
            "names": names,
        })),
    )
    .await
    .map(|_| ());
    (undo, res)
}

async fn remove_windows_dns(limit: Duration, marker: &str, dns: &[&str]) -> Result<()> {
    powershell_with_input(
        limit,
        r#"
$p = [Console]::In.ReadToEnd() | ConvertFrom-Json
Get-DnsClientNrptRule | Where-Object { $_.DisplayName -eq $p.marker } |
ForEach-Object {
  $servers = @($_.NameServers)
  if ($servers.Count -ne 1 -or $servers[0] -notin $p.dns) { throw 'DNS rule changed' }
  Remove-DnsClientNrptRule -Name $_.Name -Confirm:$false
}
Clear-DnsClientCache"#,
        Some(json!({
            "marker": marker,
            "dns": dns,
        })),
    )
    .await?;
    Ok(())
}

pub async fn recover_network(plan: &Plan, limit: Duration) -> Result<()> {
    let dns: Vec<&str> = ADDRESS_SETS.iter().map(|a| a.dns).collect();
    if plan.has_dns() {
        remove_windows_dns(
            limit,
            &format!("PagaShell TUN {}", plan.probe_domain()),
            &dns,
        )
        .await?;
    }
    remove_windows_routes(
        limit,
        json!({
            "iface": format!("PagaShellTun-{}", plan.interface_id()),
            "all": true,
        }),
    )
    .await
}

pub async fn verify_dns(probe: &str, fake: IpNet, limit: Duration) -> bool {
    let script = format!(
        "Resolve-DnsName -DnsOnly -NoHostsFile -QuickTimeout -Type A -Name '{probe}' | ForEach-Object {{ $_.IPAddress }}"
    );
    match powershell(limit, &script).await {
        Ok(out) => contains_address(&String::from_utf8_lossy(&out), fake),
        Err(_) => false,
    }
}

// --- Windows installation & ACL verification ---

pub fn installation_root() -> Result<PathBuf> {
    let mut raw: PWSTR = ptr::null_mut();
    let hr = unsafe { SHGetKnownFolderPath(&FOLDERID_ProgramFiles, 0, ptr::null_mut(), &mut raw) };
    if hr != 0 || raw.is_null() {
        bail!("failed to resolve Program Files folder: 0x{hr:08x}");
    }
    let parent = unsafe {
        let s = pwstr_to_string(raw);
        CoTaskMemFree(raw.cast());
        s
    };
    Ok(PathBuf::from(parent).join("PagaShell Virtual Adapter"))
}

pub fn installed_helper_name() -> &'static str {
    "pagashell-tun-helper.exe"
}

pub fn installation_files() -> &'static [&'static str] {
    &[
        "pagashell-tun-helper.exe",
        "wintun.dll",
        "wintun.LICENSE.txt",
    ]
}

pub fn is_installation_administrator() -> bool {
    unsafe {
        let mut token: HANDLE = ptr::null_mut();
        if OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &mut token) == 0 {
            return false;
        }
        let mut elevation = TOKEN_ELEVATION { TokenIsElevated: 0 };
        let mut ret_len = 0u32;
        let ok = GetTokenInformation(
            token,
            TokenElevation,
            (&mut elevation as *mut TOKEN_ELEVATION).cast(),
            std::mem::size_of::<TOKEN_ELEVATION>() as u32,
            &mut ret_len,
        );
        CloseHandle(token);
        ok != 0 && elevation.TokenIsElevated != 0
    }
}

pub fn installed_driver_matches(dir: &Path) -> bool {
    installation_digest(&dir.join("wintun.dll"))
        .map(|digest| hex_encode(&digest) == win_tun_digest())
        .unwrap_or(false)
}

pub fn installation_environment() -> Vec<(&'static str, String)> {
    let root = windows_root().unwrap_or_default();
    let path = Path::new(&root)
        .join("System32")
        .to_string_lossy()
        .into_owned();
    vec![("SystemRoot", root), ("PATH", path)]
}

struct LocalFreeGuard(HLOCAL);

impl Drop for LocalFreeGuard {
    fn drop(&mut self) {
        if !self.0.is_null() {
            unsafe {
                LocalFree(self.0);
            }
        }
    }
}

fn security_descriptor_from_sddl(sddl: &str) -> Result<(PSECURITY_DESCRIPTOR, LocalFreeGuard)> {
    let wide = to_wide_null(sddl);
    let mut sd: PSECURITY_DESCRIPTOR = ptr::null_mut();
    let ok = unsafe {
        ConvertStringSecurityDescriptorToSecurityDescriptorW(
            wide.as_ptr(),
            SDDL_REVISION_1,
            &mut sd,
            ptr::null_mut(),
        )
    };
    if ok == 0 || sd.is_null() {
        return Err(io::Error::last_os_error().into());
    }
    Ok((sd, LocalFreeGuard(sd)))
}

pub fn ensure_installation_root(dir: &Path) -> Result<()> {
    let parent = dir
        .parent()
        .ok_or_else(|| anyhow::anyhow!("missing parent directory"))?;
    verify_windows_installation_path(parent, true)?;
    let (sd, _sd_guard) = security_descriptor_from_sddl(INSTALLATION_SECURITY)?;
    let target = path_to_wide_null(dir);
    let attrs = SECURITY_ATTRIBUTES {
        nLength: std::mem::size_of::<SECURITY_ATTRIBUTES>() as u32,
        lpSecurityDescriptor: sd,
        bInheritHandle: 0,
    };
    if unsafe { CreateDirectoryW(target.as_ptr(), &attrs) } == 0 {
        let err = unsafe { GetLastError() };
        if err != ERROR_ALREADY_EXISTS {
            return Err(io::Error::from_raw_os_error(err as i32).into());
        }
    }
    verify_installation_directory(dir)
}

pub fn verify_installation_root(dir: &Path) -> Result<()> {
    let parent = dir
        .parent()
        .ok_or_else(|| anyhow::anyhow!("missing parent directory"))?;
    verify_windows_installation_path(parent, true)?;
    verify_installation_directory(dir)
}

pub fn verify_installation_directory(path: &Path) -> Result<()> {
    verify_windows_installation_path(path, true)
}

pub fn verify_installation_file(path: &Path) -> Result<()> {
    verify_windows_installation_path(path, false)
}

fn verify_windows_installation_path(path: &Path, directory: bool) -> Result<()> {
    let wide = path_to_wide_null(path);
    let attrs = unsafe { GetFileAttributesW(wide.as_ptr()) };
    if attrs == INVALID_FILE_ATTRIBUTES {
        return Err(io::Error::last_os_error().into());
    }
    if (attrs & FILE_ATTRIBUTE_REPARSE_POINT) != 0
        || ((attrs & FILE_ATTRIBUTE_DIRECTORY) != 0) != directory
    {
        bail!(
            "unsafe virtual adapter installation path {}",
            path.display()
        );
    }
    let mut owner: PSID = ptr::null_mut();
    let mut dacl: *mut ACL = ptr::null_mut();
    let mut sd: PSECURITY_DESCRIPTOR = ptr::null_mut();
    let rc = unsafe {
        GetNamedSecurityInfoW(
            wide.as_ptr() as PCWSTR,
            SE_FILE_OBJECT,
            OWNER_SECURITY_INFORMATION | DACL_SECURITY_INFORMATION,
            &mut owner,
            ptr::null_mut(),
            &mut dacl,
            ptr::null_mut(),
            &mut sd,
        )
    };
    if rc != NO_ERROR {
        return Err(io::Error::from_raw_os_error(rc as i32).into());
    }
    let _sd_guard = LocalFreeGuard(sd);

    if owner.is_null() || !trusted_installation_sid(owner) {
        bail!(
            "untrusted virtual adapter installation owner at {}",
            path.display()
        );
    }
    if dacl.is_null() {
        bail!(
            "missing virtual adapter installation permissions at {}",
            path.display()
        );
    }
    let write_mask: u32 =
        GENERIC_ALL | GENERIC_WRITE | DELETE | WRITE_DAC | WRITE_OWNER | 0x116 | 0x40;
    let ace_count = unsafe { (*dacl).AceCount } as u32;
    for i in 0..ace_count {
        let mut ace_ptr: *mut std::ffi::c_void = ptr::null_mut();
        if unsafe { GetAce(dacl, i, &mut ace_ptr) } == 0 {
            return Err(io::Error::last_os_error().into());
        }
        let ace = unsafe { &*(ace_ptr as *const ACCESS_ALLOWED_ACE) };
        if (u32::from(ace.Header.AceFlags) & INHERIT_ONLY_ACE) != 0 {
            continue;
        }
        match u32::from(ace.Header.AceType) {
            ACCESS_DENIED_ACE_TYPE => continue,
            ACCESS_ALLOWED_ACE_TYPE => {
                let sid = (&ace.SidStart as *const u32).cast_mut().cast();
                if (ace.Mask & write_mask) != 0 && !trusted_installation_sid(sid) {
                    bail!("ordinary users can modify {}", path.display());
                }
            }
            _ => {
                bail!(
                    "unrecognized virtual adapter installation permission at {}",
                    path.display()
                );
            }
        }
    }
    Ok(())
}

fn trusted_installation_sid(sid: PSID) -> bool {
    if sid.is_null() {
        return false;
    }
    unsafe {
        for well_known in [WinLocalSystemSid, WinBuiltinAdministratorsSid] {
            let mut buf = [0u8; 68];
            let mut size = buf.len() as u32;
            if CreateWellKnownSid(
                well_known,
                ptr::null_mut(),
                buf.as_mut_ptr().cast(),
                &mut size,
            ) != 0
                && EqualSid(sid, buf.as_mut_ptr().cast()) != 0
            {
                return true;
            }
        }
        let ti_wide = to_wide_null(TRUSTED_INSTALLER_SID);
        let mut ti_sid: PSID = ptr::null_mut();
        if ConvertStringSidToSidW(ti_wide.as_ptr(), &mut ti_sid) != 0 && !ti_sid.is_null() {
            let _guard = LocalFreeGuard(ti_sid);
            if EqualSid(sid, ti_sid) != 0 {
                return true;
            }
        }
    }
    false
}

pub fn stage_installation(root: &Path) -> Result<PathBuf> {
    let dir = tempfile::Builder::new().prefix("stage-").tempdir_in(root)?;
    let path = dir.keep();
    if let Err(err) = protect_installation_path(&path) {
        let _ = std::fs::remove_dir(&path);
        return Err(err);
    }
    Ok(path)
}

pub fn create_installation_file(path: &Path) -> Result<File> {
    let file = OpenOptions::new().write(true).create_new(true).open(path)?;
    if let Err(err) = protect_installation_path(path) {
        drop(file);
        return Err(err);
    }
    Ok(file)
}

pub fn finalize_staged_directory(_staged: &Path) -> Result<()> {
    Ok(())
}

fn protect_installation_path(path: &Path) -> Result<()> {
    let (sd, _sd_guard) = security_descriptor_from_sddl(INSTALLATION_SECURITY)?;
    let mut owner: PSID = ptr::null_mut();
    let mut owner_defaulted = 0;
    if unsafe { GetSecurityDescriptorOwner(sd, &mut owner, &mut owner_defaulted) } == 0 {
        return Err(io::Error::last_os_error().into());
    }
    let mut dacl_present = 0;
    let mut dacl: *mut ACL = ptr::null_mut();
    let mut dacl_defaulted = 0;
    if unsafe { GetSecurityDescriptorDacl(sd, &mut dacl_present, &mut dacl, &mut dacl_defaulted) }
        == 0
    {
        return Err(io::Error::last_os_error().into());
    }
    let wide = path_to_wide_null(path);
    let rc = unsafe {
        SetNamedSecurityInfoW(
            wide.as_ptr() as PWSTR,
            SE_FILE_OBJECT,
            OWNER_SECURITY_INFORMATION
                | DACL_SECURITY_INFORMATION
                | PROTECTED_DACL_SECURITY_INFORMATION,
            owner,
            ptr::null_mut(),
            dacl,
            ptr::null_mut(),
        )
    };
    if rc != NO_ERROR {
        return Err(io::Error::from_raw_os_error(rc as i32).into());
    }
    Ok(())
}
