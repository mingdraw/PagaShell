use std::collections::{HashMap, HashSet};
use std::ffi::OsString;
use std::fs::{File, OpenOptions};
use std::io::{self, Read};
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr};
use std::os::windows::ffi::{OsStrExt, OsStringExt};
use std::os::windows::io::{AsRawSocket, FromRawHandle};
use std::path::{Path, PathBuf};
use std::ptr;
use std::str::FromStr;
use std::sync::mpsc;
use std::thread;
use std::time::Duration;

use anyhow::{bail, Result};
use ipnet::IpNet;
use sha2::{Digest, Sha256};
use socket2::Socket;
use tokio::time::timeout;
use windows_sys::core::{GUID, PCWSTR, PWSTR};
use windows_sys::Win32::Foundation::{
    CloseHandle, FreeLibrary, GetLastError, LocalFree, ERROR_ALREADY_EXISTS, ERROR_BUFFER_OVERFLOW,
    ERROR_FILE_NOT_FOUND, ERROR_MORE_DATA, ERROR_NOT_FOUND, ERROR_NO_DATA, ERROR_NO_MORE_ITEMS,
    ERROR_OBJECT_ALREADY_EXISTS, GENERIC_ALL, GENERIC_READ, GENERIC_WRITE, HANDLE, HLOCAL, HMODULE,
    INVALID_HANDLE_VALUE, NO_ERROR, WAIT_ABANDONED, WAIT_OBJECT_0,
};
use windows_sys::Win32::NetworkManagement::Dns::{
    DnsFree, DnsFreeRecordList, DnsQuery_W, DNS_QUERY_BYPASS_CACHE, DNS_QUERY_NO_HOSTS_FILE,
    DNS_QUERY_NO_MULTICAST, DNS_QUERY_NO_NETBT, DNS_RECORDA, DNS_TYPE_A,
};
use windows_sys::Win32::NetworkManagement::IpHelper::{
    ConvertInterfaceAliasToLuid, ConvertInterfaceLuidToAlias, CreateIpForwardEntry2,
    CreateUnicastIpAddressEntry, DeleteIpForwardEntry2, FreeMibTable, GetAdaptersAddresses,
    GetBestRoute2, GetIpForwardTable2, GetIpInterfaceEntry, InitializeIpForwardEntry,
    InitializeUnicastIpAddressEntry, SetIpInterfaceEntry, IP_ADAPTER_ADDRESSES_LH,
    MIB_IF_TYPE_LOOPBACK, MIB_IPFORWARD_ROW2, MIB_IPFORWARD_TABLE2, MIB_IPINTERFACE_ROW,
    MIB_UNICASTIPADDRESS_ROW,
};
use windows_sys::Win32::NetworkManagement::Ndis::{IfOperStatusUp, NET_LUID_LH};
use windows_sys::Win32::Networking::WinSock::{
    setsockopt, IpDadStatePreferred, NlroManual, RouterDiscoveryDisabled, AF_INET, AF_INET6,
    AF_UNSPEC, IPPROTO_IP, IPPROTO_IPV6, IPV6_UNICAST_IF, IP_UNICAST_IF, MIB_IPPROTO_NETMGMT,
    SOCKADDR_IN, SOCKADDR_IN6, SOCKADDR_INET, SOCKET, SOCKET_ADDRESS,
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
use windows_sys::Win32::System::LibraryLoader::{
    GetProcAddress, LoadLibraryExW, LOAD_LIBRARY_SEARCH_SYSTEM32,
};
use windows_sys::Win32::System::Registry::{
    RegCloseKey, RegCreateKeyExW, RegDeleteTreeW, RegEnumKeyExW, RegOpenKeyExW, RegQueryValueExW,
    RegSetValueExW, HKEY, HKEY_CURRENT_USER, HKEY_LOCAL_MACHINE, KEY_READ, KEY_WRITE, REG_DWORD,
    REG_MULTI_SZ, REG_OPTION_NON_VOLATILE, REG_SZ,
};
use windows_sys::Win32::System::SystemInformation::GetSystemWindowsDirectoryW;
use windows_sys::Win32::System::SystemServices::{ACCESS_ALLOWED_ACE_TYPE, ACCESS_DENIED_ACE_TYPE};
use windows_sys::Win32::System::Threading::{
    CreateMutexW, GetCurrentProcess, OpenProcessToken, ReleaseMutex, WaitForSingleObject,
};
use windows_sys::Win32::UI::Shell::{
    FOLDERID_LocalAppData, FOLDERID_Profile, FOLDERID_ProgramData, FOLDERID_ProgramFiles,
    FOLDERID_ProgramFilesCommon, FOLDERID_ProgramFilesCommonX86, FOLDERID_ProgramFilesX86,
    FOLDERID_Public, FOLDERID_RoamingAppData, SHGetKnownFolderPath,
};

use super::{interface_by_name, NetInterface};
use crate::config::{dns_overlap, AddressSet, HostRoute, Plan, ADDRESS_SETS};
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

fn adapter_ip(address: &SOCKET_ADDRESS) -> Option<IpAddr> {
    let sa = address.lpSockaddr;
    if sa.is_null() {
        return None;
    }
    // The addresses belong to the live GetAdaptersAddresses buffer.
    match unsafe { (*sa).sa_family } {
        AF_INET => {
            let sin = unsafe { &*(sa as *const SOCKADDR_IN) };
            let raw = unsafe { sin.sin_addr.S_un.S_addr };
            Some(IpAddr::V4(Ipv4Addr::from(u32::from_be(raw))))
        }
        AF_INET6 => {
            let sin = unsafe { &*(sa as *const SOCKADDR_IN6) };
            Some(IpAddr::V6(Ipv6Addr::from(unsafe { sin.sin6_addr.u.Byte })))
        }
        _ => None,
    }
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
            addrs.extend(adapter_ip(&entry.Address));
        }
        let mut dns_servers = Vec::new();
        let mut dns = adapter.FirstDnsServerAddress;
        while !dns.is_null() {
            let entry = unsafe { &*dns };
            dns = entry.Next;
            dns_servers.extend(adapter_ip(&entry.Address));
        }
        result.push(NetInterface {
            name,
            index,
            up,
            loopback,
            addrs,
            dns_servers,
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

struct MibForwardTableGuard(*mut MIB_IPFORWARD_TABLE2);

impl Drop for MibForwardTableGuard {
    fn drop(&mut self) {
        if !self.0.is_null() {
            unsafe {
                FreeMibTable(self.0.cast());
            }
        }
    }
}

fn ip_to_sockaddr_inet(ip: IpAddr) -> SOCKADDR_INET {
    let mut sa: SOCKADDR_INET = unsafe { std::mem::zeroed() };
    match ip {
        IpAddr::V4(v4) => {
            sa.Ipv4.sin_family = AF_INET;
            sa.Ipv4.sin_addr.S_un.S_addr = u32::from(v4).to_be();
        }
        IpAddr::V6(v6) => {
            sa.Ipv6.sin6_family = AF_INET6;
            sa.Ipv6.sin6_addr.u.Byte = v6.octets();
        }
    }
    sa
}

fn sockaddr_inet_to_ip(sa: &SOCKADDR_INET) -> Option<IpAddr> {
    let family = unsafe { sa.si_family };
    if family == AF_INET {
        let raw = unsafe { sa.Ipv4.sin_addr.S_un.S_addr };
        Some(IpAddr::V4(Ipv4Addr::from(u32::from_be(raw))))
    } else if family == AF_INET6 {
        let raw = unsafe { sa.Ipv6.sin6_addr.u.Byte };
        Some(IpAddr::V6(Ipv6Addr::from(raw)))
    } else {
        None
    }
}

fn alias_to_luid(iface: &str) -> Result<NET_LUID_LH> {
    let wide = to_wide_null(iface);
    let mut luid: NET_LUID_LH = unsafe { std::mem::zeroed() };
    let rc = unsafe { ConvertInterfaceAliasToLuid(wide.as_ptr(), &mut luid) };
    if rc != NO_ERROR {
        return Err(io::Error::from_raw_os_error(rc as i32).into());
    }
    Ok(luid)
}

fn luid_to_alias(luid: &NET_LUID_LH) -> Option<String> {
    let mut buf = [0u16; 257];
    let rc = unsafe { ConvertInterfaceLuidToAlias(luid, buf.as_mut_ptr(), buf.len()) };
    if rc != NO_ERROR {
        return None;
    }
    let len = buf.iter().position(|&c| c == 0).unwrap_or(buf.len());
    Some(
        OsString::from_wide(&buf[..len])
            .to_string_lossy()
            .into_owned(),
    )
}

pub async fn configure_interface(
    iface: &str,
    addresses: AddressSet,
    _limit: Duration,
) -> Result<()> {
    let luid = alias_to_luid(iface)?;
    let mut v6_iface: MIB_IPINTERFACE_ROW = unsafe { std::mem::zeroed() };
    v6_iface.Family = AF_INET6;
    v6_iface.InterfaceLuid = luid;
    let rc = unsafe { GetIpInterfaceEntry(&mut v6_iface) };
    if rc != NO_ERROR {
        return Err(io::Error::from_raw_os_error(rc as i32).into());
    }
    v6_iface.DadTransmits = 0;
    v6_iface.RouterDiscoveryBehavior = RouterDiscoveryDisabled;
    v6_iface.NlMtu = 1500;
    v6_iface.SitePrefixLength = 0;
    let rc = unsafe { SetIpInterfaceEntry(&mut v6_iface) };
    if rc != NO_ERROR {
        return Err(io::Error::from_raw_os_error(rc as i32).into());
    }

    for cidr in [addresses.link4, addresses.link6] {
        let net = IpNet::from_str(cidr)?;
        let mut row: MIB_UNICASTIPADDRESS_ROW = unsafe { std::mem::zeroed() };
        unsafe { InitializeUnicastIpAddressEntry(&mut row) };
        row.InterfaceLuid = luid;
        row.Address = ip_to_sockaddr_inet(net.addr());
        row.OnLinkPrefixLength = net.prefix_len();
        row.DadState = IpDadStatePreferred;
        let rc = unsafe { CreateUnicastIpAddressEntry(&row) };
        if rc != NO_ERROR && rc != ERROR_OBJECT_ALREADY_EXISTS {
            return Err(io::Error::from_raw_os_error(rc as i32).into());
        }
    }
    Ok(())
}

pub async fn read_routes(_limit: Duration) -> Result<Vec<HostRoute>> {
    let mut table: *mut MIB_IPFORWARD_TABLE2 = ptr::null_mut();
    let rc = unsafe { GetIpForwardTable2(AF_UNSPEC, &mut table) };
    if rc != NO_ERROR {
        return Err(io::Error::from_raw_os_error(rc as i32).into());
    }
    if table.is_null() {
        return Ok(Vec::new());
    }
    let _guard = MibForwardTableGuard(table);
    let count = unsafe { (*table).NumEntries } as usize;
    let rows = unsafe { std::slice::from_raw_parts((*table).Table.as_ptr(), count) };

    let mut alias_cache: HashMap<u64, String> = HashMap::new();
    let mut routes = Vec::with_capacity(count);
    for row in rows {
        let Some(ip) = sockaddr_inet_to_ip(&row.DestinationPrefix.Prefix) else {
            continue;
        };
        let Ok(net) = IpNet::new(ip, row.DestinationPrefix.PrefixLength) else {
            continue;
        };
        let luid_val = unsafe { row.InterfaceLuid.Value };
        let iface = alias_cache
            .entry(luid_val)
            .or_insert_with(|| luid_to_alias(&row.InterfaceLuid).unwrap_or_default());
        routes.push(HostRoute {
            block: net.trunc(),
            iface: iface.clone(),
        });
    }
    Ok(routes)
}

pub struct RouteUndo {
    iface: String,
    routes: Vec<String>,
}

impl RouteUndo {
    pub async fn undo(&self, _limit: Duration) -> Result<()> {
        remove_windows_routes(&self.iface, Some(&self.routes))
    }

    pub fn merge(&mut self, other: RouteUndo) {
        for route in other.routes {
            if !self.routes.contains(&route) {
                self.routes.push(route);
            }
        }
    }

    pub async fn remove_routes(&mut self, routes: &[String], _limit: Duration) -> Result<()> {
        if routes.is_empty() {
            return Ok(());
        }
        remove_windows_routes(&self.iface, Some(routes))?;
        self.routes.retain(|route| !routes.contains(route));
        Ok(())
    }
}

pub async fn configure_routes(
    iface: &str,
    routes: &[String],
    _limit: Duration,
    undo_out: &mut Option<RouteUndo>,
) -> Result<()> {
    *undo_out = Some(RouteUndo {
        iface: iface.to_string(),
        routes: Vec::new(),
    });
    let luid = alias_to_luid(iface)?;
    for route in routes {
        let net = IpNet::from_str(route)?.trunc();
        let mut row: MIB_IPFORWARD_ROW2 = unsafe { std::mem::zeroed() };
        unsafe { InitializeIpForwardEntry(&mut row) };
        row.InterfaceLuid = luid;
        row.DestinationPrefix.Prefix = ip_to_sockaddr_inet(net.network());
        row.DestinationPrefix.PrefixLength = net.prefix_len();
        row.NextHop = ip_to_sockaddr_inet(match net {
            IpNet::V4(_) => IpAddr::V4(Ipv4Addr::UNSPECIFIED),
            IpNet::V6(_) => IpAddr::V6(Ipv6Addr::UNSPECIFIED),
        });
        row.Metric = 0;
        row.Protocol = MIB_IPPROTO_NETMGMT;
        row.Origin = NlroManual;
        if let Some(undo) = undo_out.as_mut() {
            undo.routes.push(route.clone());
        }
        let rc = unsafe { CreateIpForwardEntry2(&row) };
        if rc != NO_ERROR && rc != ERROR_OBJECT_ALREADY_EXISTS {
            if let Some(undo) = undo_out.as_mut() {
                undo.routes.pop();
            }
            return Err(io::Error::from_raw_os_error(rc as i32).into());
        }
    }
    Ok(())
}

fn remove_windows_routes(iface: &str, routes: Option<&[String]>) -> Result<()> {
    let Ok(luid) = alias_to_luid(iface) else {
        // When the adapter is already destroyed, Windows has removed its routes.
        return Ok(());
    };
    let target_luid = unsafe { luid.Value };
    let filter: Option<HashSet<IpNet>> = routes.map(|list| {
        list.iter()
            .filter_map(|r| IpNet::from_str(r).ok().map(|n| n.trunc()))
            .collect()
    });

    let mut table: *mut MIB_IPFORWARD_TABLE2 = ptr::null_mut();
    let rc = unsafe { GetIpForwardTable2(AF_UNSPEC, &mut table) };
    if rc != NO_ERROR {
        return Err(io::Error::from_raw_os_error(rc as i32).into());
    }
    if table.is_null() {
        return Ok(());
    }
    let _guard = MibForwardTableGuard(table);
    let count = unsafe { (*table).NumEntries } as usize;
    let rows = unsafe { std::slice::from_raw_parts((*table).Table.as_ptr(), count) };

    for row in rows {
        if unsafe { row.InterfaceLuid.Value } != target_luid || row.Metric != 0 {
            continue;
        }
        let Some(hop) = sockaddr_inet_to_ip(&row.NextHop) else {
            continue;
        };
        if !hop.is_unspecified() {
            continue;
        }
        if let Some(ref targets) = filter {
            let Some(ip) = sockaddr_inet_to_ip(&row.DestinationPrefix.Prefix) else {
                continue;
            };
            let Ok(net) = IpNet::new(ip, row.DestinationPrefix.PrefixLength) else {
                continue;
            };
            if !targets.contains(&net.trunc()) {
                continue;
            }
        }
        let rc = unsafe { DeleteIpForwardEntry2(row) };
        if rc != NO_ERROR && rc != ERROR_NOT_FOUND {
            return Err(io::Error::from_raw_os_error(rc as i32).into());
        }
    }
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
    _limit: Duration,
) -> Result<HashMap<String, String>> {
    if addresses.is_empty() {
        return Ok(HashMap::new());
    }
    let mut result = HashMap::with_capacity(addresses.len());
    for address in addresses {
        let Ok(ip) = IpAddr::from_str(address) else {
            continue;
        };
        let dest = ip_to_sockaddr_inet(ip);
        let mut best_route: MIB_IPFORWARD_ROW2 = unsafe { std::mem::zeroed() };
        let mut best_source: SOCKADDR_INET = unsafe { std::mem::zeroed() };
        let rc = unsafe {
            GetBestRoute2(
                ptr::null(),
                0,
                ptr::null(),
                &dest,
                0,
                &mut best_route,
                &mut best_source,
            )
        };
        if rc == NO_ERROR {
            if let Some(alias) = luid_to_alias(&best_route.InterfaceLuid) {
                if !alias.is_empty() {
                    result.insert(address.clone(), alias);
                }
            }
        }
    }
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

const NRPT_LOCAL_ROOT: &str =
    r"SYSTEM\CurrentControlSet\Services\Dnscache\Parameters\DnsPolicyConfig";
const NRPT_POLICY_ROOT: &str = r"SOFTWARE\Policies\Microsoft\Windows NT\DNSClient\DnsPolicyConfig";
const NRPT_CONFIG_OPTION_GENERIC_DNS_SERVER: u32 = 0x0000_0008;

struct RegKeyGuard(HKEY);

impl Drop for RegKeyGuard {
    fn drop(&mut self) {
        if !self.0.is_null() {
            unsafe {
                RegCloseKey(self.0);
            }
        }
    }
}

fn reg_open_hklm(subkey: &str, access: u32) -> Result<Option<RegKeyGuard>> {
    reg_open(HKEY_LOCAL_MACHINE, subkey, access)
}

fn reg_open(root: HKEY, subkey: &str, access: u32) -> Result<Option<RegKeyGuard>> {
    let wide = to_wide_null(subkey);
    let mut handle: HKEY = ptr::null_mut();
    let rc = unsafe { RegOpenKeyExW(root, wide.as_ptr(), 0, access, &mut handle) };
    if rc == ERROR_FILE_NOT_FOUND || rc == ERROR_NOT_FOUND {
        return Ok(None);
    }
    if rc != NO_ERROR {
        return Err(io::Error::from_raw_os_error(rc as i32).into());
    }
    Ok(Some(RegKeyGuard(handle)))
}

fn manual_proxy_host(part: &str) -> Option<&str> {
    let endpoint = part.split_once('=').map_or(part, |(_, host)| host).trim();
    let endpoint = endpoint
        .split_once("://")
        .map_or(endpoint, |(_, host)| host);
    // Only the server may reach the resolver, even for a URI with user info.
    let endpoint = endpoint.rsplit('@').next()?.split(['/', '?', '#']).next()?;
    let host = if let Some(host) = endpoint.strip_prefix('[') {
        host.split_once(']')?.0
    } else if endpoint.parse::<IpAddr>().is_ok() {
        endpoint
    } else {
        endpoint.split(':').next()?
    };
    (!host.is_empty()).then_some(host)
}

pub(super) async fn system_endpoints(_limit: Duration) -> Result<HashSet<String>> {
    let mut hosts: HashSet<_> = list_interfaces()?
        .into_iter()
        .filter(|iface| iface.up)
        .flat_map(|iface| iface.dns_servers)
        .map(|ip| ip.to_string())
        .collect();
    if let Some(key) = reg_open(
        HKEY_CURRENT_USER,
        r"Software\Microsoft\Windows\CurrentVersion\Internet Settings",
        KEY_READ,
    )? {
        let mut enabled = [0u8; 4];
        let mut size = 4;
        let mut kind = 0;
        let rc = unsafe {
            RegQueryValueExW(
                key.0,
                to_wide_null("ProxyEnable").as_ptr(),
                ptr::null(),
                &mut kind,
                enabled.as_mut_ptr(),
                &mut size,
            )
        };
        if rc == NO_ERROR && kind == REG_DWORD && u32::from_le_bytes(enabled) != 0 {
            for value in reg_read_strings(key.0, "ProxyServer")? {
                hosts.extend(
                    value
                        .split(';')
                        .filter_map(manual_proxy_host)
                        .map(str::to_owned),
                );
            }
        }
    }
    Ok(hosts)
}

fn reg_enum_subkeys(parent: HKEY) -> Result<Vec<String>> {
    let mut names = Vec::new();
    let mut index = 0u32;
    loop {
        let mut buf = [0u16; 260];
        let mut len = buf.len() as u32;
        let rc = unsafe {
            RegEnumKeyExW(
                parent,
                index,
                buf.as_mut_ptr(),
                &mut len,
                ptr::null(),
                ptr::null_mut(),
                ptr::null_mut(),
                ptr::null_mut(),
            )
        };
        if rc == ERROR_NO_MORE_ITEMS {
            break;
        }
        if rc != NO_ERROR {
            return Err(io::Error::from_raw_os_error(rc as i32).into());
        }
        names.push(
            OsString::from_wide(&buf[..len as usize])
                .to_string_lossy()
                .into_owned(),
        );
        index += 1;
    }
    Ok(names)
}

fn reg_read_strings(key: HKEY, value_name: &str) -> Result<Vec<String>> {
    let wide_name = to_wide_null(value_name);
    let mut value_type = 0u32;
    let mut byte_len = 0u32;
    let rc = unsafe {
        RegQueryValueExW(
            key,
            wide_name.as_ptr(),
            ptr::null(),
            &mut value_type,
            ptr::null_mut(),
            &mut byte_len,
        )
    };
    if rc == ERROR_FILE_NOT_FOUND || rc == ERROR_NOT_FOUND {
        return Ok(Vec::new());
    }
    if rc != NO_ERROR && rc != ERROR_MORE_DATA {
        return Err(io::Error::from_raw_os_error(rc as i32).into());
    }
    if byte_len == 0 || (value_type != REG_SZ && value_type != REG_MULTI_SZ) {
        return Ok(Vec::new());
    }
    let mut buf = vec![0u8; byte_len as usize];
    let rc = unsafe {
        RegQueryValueExW(
            key,
            wide_name.as_ptr(),
            ptr::null(),
            &mut value_type,
            buf.as_mut_ptr(),
            &mut byte_len,
        )
    };
    if rc != NO_ERROR {
        return Err(io::Error::from_raw_os_error(rc as i32).into());
    }
    let units: Vec<u16> = buf[..byte_len as usize]
        .as_chunks::<2>()
        .0
        .iter()
        .copied()
        .map(u16::from_le_bytes)
        .collect();
    if value_type == REG_MULTI_SZ {
        Ok(units
            .split(|&c| c == 0)
            .filter(|part| !part.is_empty())
            .map(|part| OsString::from_wide(part).to_string_lossy().into_owned())
            .collect())
    } else {
        let end = units.iter().position(|&c| c == 0).unwrap_or(units.len());
        if end == 0 {
            Ok(Vec::new())
        } else {
            Ok(vec![OsString::from_wide(&units[..end])
                .to_string_lossy()
                .into_owned()])
        }
    }
}

fn reg_set_dword(key: HKEY, name: &str, value: u32) -> Result<()> {
    let wide_name = to_wide_null(name);
    let bytes = value.to_le_bytes();
    let rc = unsafe {
        RegSetValueExW(
            key,
            wide_name.as_ptr(),
            0,
            REG_DWORD,
            bytes.as_ptr(),
            bytes.len() as u32,
        )
    };
    if rc != NO_ERROR {
        return Err(io::Error::from_raw_os_error(rc as i32).into());
    }
    Ok(())
}

fn reg_set_sz(key: HKEY, name: &str, value: &str) -> Result<()> {
    let wide_name = to_wide_null(name);
    let wide_value = to_wide_null(value);
    let byte_len = (wide_value.len() * std::mem::size_of::<u16>()) as u32;
    let rc = unsafe {
        RegSetValueExW(
            key,
            wide_name.as_ptr(),
            0,
            REG_SZ,
            wide_value.as_ptr().cast(),
            byte_len,
        )
    };
    if rc != NO_ERROR {
        return Err(io::Error::from_raw_os_error(rc as i32).into());
    }
    Ok(())
}

fn reg_set_multi_sz(key: HKEY, name: &str, values: &[String]) -> Result<()> {
    let wide_name = to_wide_null(name);
    let mut encoded: Vec<u16> = Vec::new();
    for value in values {
        if value.is_empty() {
            continue;
        }
        encoded.extend(OsString::from(value).encode_wide());
        encoded.push(0);
    }
    if encoded.is_empty() {
        encoded.push(0);
    }
    encoded.push(0);
    let byte_len = (encoded.len() * std::mem::size_of::<u16>()) as u32;
    let rc = unsafe {
        RegSetValueExW(
            key,
            wide_name.as_ptr(),
            0,
            REG_MULTI_SZ,
            encoded.as_ptr().cast(),
            byte_len,
        )
    };
    if rc != NO_ERROR {
        return Err(io::Error::from_raw_os_error(rc as i32).into());
    }
    Ok(())
}

fn nrpt_rule_guid(id: &str) -> String {
    let hex: String = id
        .chars()
        .filter(|c| c.is_ascii_hexdigit())
        .take(32)
        .collect();
    if hex.len() == 32 {
        format!(
            "{{{}-{}-{}-{}-{}}}",
            &hex[0..8],
            &hex[8..12],
            &hex[12..16],
            &hex[16..20],
            &hex[20..32]
        )
    } else {
        format!("PagaShell-TUN-{id}")
    }
}

fn flush_dns_cache() {
    let dll = to_wide_null("dnsapi.dll");
    let module =
        unsafe { LoadLibraryExW(dll.as_ptr(), ptr::null_mut(), LOAD_LIBRARY_SEARCH_SYSTEM32) };
    if module.is_null() {
        return;
    }
    if let Some(proc) = unsafe { GetProcAddress(module, c"DnsFlushResolverCache".as_ptr().cast()) }
    {
        let flush: unsafe extern "system" fn() -> i32 = unsafe { std::mem::transmute(proc) };
        unsafe {
            let _ = flush();
        }
    }
    unsafe {
        FreeLibrary(module);
    }
}

fn read_nrpt_namespaces(root_path: &str) -> Result<Vec<String>> {
    let Some(root) = reg_open_hklm(root_path, KEY_READ)? else {
        return Ok(Vec::new());
    };
    let mut namespaces = Vec::new();
    for subkey in reg_enum_subkeys(root.0)? {
        let wide = to_wide_null(&subkey);
        let mut child: HKEY = ptr::null_mut();
        let rc = unsafe { RegOpenKeyExW(root.0, wide.as_ptr(), 0, KEY_READ, &mut child) };
        if rc != NO_ERROR {
            continue;
        }
        let child_guard = RegKeyGuard(child);
        if let Ok(entries) = reg_read_strings(child_guard.0, "Name") {
            namespaces.extend(entries);
        }
    }
    Ok(namespaces)
}

pub async fn check_dns(plan: &Plan, probe: &str, _limit: Duration) -> Result<()> {
    for root_path in [NRPT_POLICY_ROOT, NRPT_LOCAL_ROOT] {
        for existing in read_nrpt_namespaces(root_path)? {
            if dns_overlap(&existing, probe)
                || plan.exact.iter().any(|name| dns_overlap(&existing, name))
                || plan.suffix.iter().any(|name| dns_overlap(&existing, name))
            {
                bail!("a resolver already handles the domain");
            }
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
    _limit: Duration,
    undo_out: &mut Option<DnsUndo>,
) -> Result<()> {
    let marker = format!("PagaShell TUN {probe}");
    let mut names = plan.exact.clone();
    names.extend(plan.resolver_domains(probe));
    for suffix in &plan.suffix {
        names.push(format!(".{suffix}"));
    }
    *undo_out = Some(DnsUndo {
        marker: marker.clone(),
        dns: dns.to_string(),
    });
    let subkey = format!(r"{NRPT_LOCAL_ROOT}\{}", nrpt_rule_guid(&plan.id));
    let wide_subkey = to_wide_null(&subkey);
    let mut hkey: HKEY = ptr::null_mut();
    let rc = unsafe {
        RegCreateKeyExW(
            HKEY_LOCAL_MACHINE,
            wide_subkey.as_ptr(),
            0,
            ptr::null(),
            REG_OPTION_NON_VOLATILE,
            KEY_WRITE,
            ptr::null(),
            &mut hkey,
            ptr::null_mut(),
        )
    };
    if rc != NO_ERROR {
        return Err(io::Error::from_raw_os_error(rc as i32).into());
    }
    let guard = RegKeyGuard(hkey);
    if let Err(err) = reg_set_sz(guard.0, "DisplayName", &marker) {
        drop(guard);
        let _ = unsafe { RegDeleteTreeW(HKEY_LOCAL_MACHINE, wide_subkey.as_ptr()) };
        return Err(err);
    }
    reg_set_dword(guard.0, "Version", 2)?;
    reg_set_sz(guard.0, "GenericDNSServers", dns)?;
    reg_set_dword(
        guard.0,
        "ConfigOptions",
        NRPT_CONFIG_OPTION_GENERIC_DNS_SERVER,
    )?;
    reg_set_multi_sz(guard.0, "Name", &names)?;
    reg_set_sz(guard.0, "Comment", "")?;
    drop(guard);
    flush_dns_cache();
    Ok(())
}

fn should_remove_nrpt_rule(
    display_name: Option<&str>,
    marker: &str,
    servers_raw: Option<&str>,
    name_entries: &[String],
    dns: &[&str],
) -> Result<bool> {
    if display_name != Some(marker) {
        return Ok(false);
    }
    let servers: Vec<&str> = servers_raw
        .map(|s| {
            s.split(';')
                .map(str::trim)
                .filter(|part| !part.is_empty())
                .collect()
        })
        .unwrap_or_default();
    if servers.is_empty() && name_entries.is_empty() {
        return Ok(true);
    }
    if servers.len() != 1 || !dns.contains(&servers[0]) {
        bail!("DNS rule changed");
    }
    Ok(true)
}

async fn remove_windows_dns(_limit: Duration, marker: &str, dns: &[&str]) -> Result<()> {
    let Some(root) = reg_open_hklm(NRPT_LOCAL_ROOT, KEY_READ | KEY_WRITE)? else {
        return Ok(());
    };
    let subkeys = reg_enum_subkeys(root.0)?;
    let mut removed = false;
    for subkey in subkeys {
        let wide = to_wide_null(&subkey);
        let mut child: HKEY = ptr::null_mut();
        let rc = unsafe { RegOpenKeyExW(root.0, wide.as_ptr(), 0, KEY_READ, &mut child) };
        if rc != NO_ERROR {
            continue;
        }
        let child_guard = RegKeyGuard(child);
        let display = reg_read_strings(child_guard.0, "DisplayName")?;
        let servers_raw = reg_read_strings(child_guard.0, "GenericDNSServers")?;
        let name_entries = reg_read_strings(child_guard.0, "Name")?;
        if !should_remove_nrpt_rule(
            display.first().map(String::as_str),
            marker,
            servers_raw.first().map(String::as_str),
            &name_entries,
            dns,
        )? {
            continue;
        }
        drop(child_guard);
        let rc = unsafe { RegDeleteTreeW(root.0, wide.as_ptr()) };
        if rc != NO_ERROR && rc != ERROR_FILE_NOT_FOUND && rc != ERROR_NOT_FOUND {
            return Err(io::Error::from_raw_os_error(rc as i32).into());
        }
        removed = true;
    }
    if removed {
        flush_dns_cache();
    }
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
    remove_windows_routes(&format!("PagaShellTun-{}", plan.interface_id()), None)
}

struct DnsRecordGuard(*mut DNS_RECORDA);

impl Drop for DnsRecordGuard {
    fn drop(&mut self) {
        if !self.0.is_null() {
            unsafe {
                DnsFree(self.0.cast(), DnsFreeRecordList);
            }
        }
    }
}

pub async fn verify_dns(probe: &str, fake: IpNet, limit: Duration) -> bool {
    let query_name = probe.to_string();
    let res = timeout(
        limit,
        tokio::task::spawn_blocking(move || -> std::result::Result<Vec<IpAddr>, u32> {
            let wide = to_wide_null(&query_name);
            let options = DNS_QUERY_BYPASS_CACHE
                | DNS_QUERY_NO_HOSTS_FILE
                | DNS_QUERY_NO_NETBT
                | DNS_QUERY_NO_MULTICAST;
            let mut records: *mut DNS_RECORDA = ptr::null_mut();
            let rc = unsafe {
                DnsQuery_W(
                    wide.as_ptr(),
                    DNS_TYPE_A,
                    options,
                    ptr::null_mut(),
                    &mut records,
                    ptr::null_mut(),
                )
            };
            if rc != NO_ERROR {
                return Err(rc);
            }
            let _guard = DnsRecordGuard(records);
            let mut ips = Vec::new();
            let mut cur = records;
            while !cur.is_null() {
                let rec = unsafe { &*cur };
                cur = rec.pNext;
                if rec.wType == DNS_TYPE_A {
                    let raw = unsafe { rec.Data.A.IpAddress };
                    ips.push(IpAddr::V4(Ipv4Addr::from(raw.to_ne_bytes())));
                }
            }
            Ok(ips)
        }),
    )
    .await;
    match res {
        Ok(Ok(Ok(ips))) => ips.into_iter().any(|ip| fake.contains(&ip)),
        _ => false,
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

#[derive(Default)]
struct WindowsKnownFolders {
    program_files: Option<String>,
    program_files_x86: Option<String>,
    common_program_files: Option<String>,
    common_program_files_x86: Option<String>,
    program_data: Option<String>,
    public_dir: Option<String>,
    user_profile: Option<String>,
    app_data: Option<String>,
    local_app_data: Option<String>,
}

fn known_folder_path(folder_id: &GUID) -> Option<String> {
    let mut raw: PWSTR = ptr::null_mut();
    let hr = unsafe { SHGetKnownFolderPath(folder_id, 0, ptr::null_mut(), &mut raw) };
    if hr != 0 || raw.is_null() {
        return None;
    }
    let path = unsafe {
        let s = pwstr_to_string(raw);
        CoTaskMemFree(raw.cast());
        s
    };
    if path.is_empty() {
        None
    } else {
        Some(path)
    }
}

fn windows_drive(root: &str) -> Option<String> {
    let bytes = root.as_bytes();
    if bytes.len() >= 2 && bytes[0].is_ascii_alphabetic() && bytes[1] == b':' {
        Some(root[..2].to_string())
    } else {
        None
    }
}

fn processor_architecture() -> &'static str {
    #[cfg(target_arch = "x86_64")]
    {
        "AMD64"
    }
    #[cfg(target_arch = "aarch64")]
    {
        "ARM64"
    }
    #[cfg(not(any(target_arch = "x86_64", target_arch = "aarch64")))]
    {
        "x86"
    }
}

fn build_windows_system_environment(
    root: &str,
    folders: &WindowsKnownFolders,
) -> Vec<(&'static str, String)> {
    let mut env = Vec::with_capacity(24);
    if !root.is_empty() {
        let root_path = Path::new(root);
        let system32 = root_path.join("System32");
        let wbem = system32.join("Wbem");
        let powershell = system32.join("WindowsPowerShell").join("v1.0");
        let path = format!(
            "{};{};{};{}",
            system32.display(),
            root_path.display(),
            wbem.display(),
            powershell.display(),
        );
        let temp = root_path.join("Temp").to_string_lossy().into_owned();
        let comspec = system32.join("cmd.exe").to_string_lossy().into_owned();
        let driver_data = system32
            .join("Drivers")
            .join("DriverData")
            .to_string_lossy()
            .into_owned();
        env.push(("SystemRoot", root.to_string()));
        env.push(("WINDIR", root.to_string()));
        if let Some(drive) = windows_drive(root) {
            env.push(("SystemDrive", drive));
        }
        env.push(("PATH", path));
        env.push(("ComSpec", comspec));
        env.push(("DriverData", driver_data));
        env.push(("TEMP", temp.clone()));
        env.push(("TMP", temp));
    }
    env.push(("OS", "Windows_NT".to_string()));
    env.push((
        "PATHEXT",
        ".COM;.EXE;.BAT;.CMD;.VBS;.VBE;.JS;.JSE;.WSF;.WSH;.MSC".to_string(),
    ));
    env.push((
        "PROCESSOR_ARCHITECTURE",
        processor_architecture().to_string(),
    ));
    if let Ok(cpus) = std::thread::available_parallelism() {
        env.push(("NUMBER_OF_PROCESSORS", cpus.get().to_string()));
    }
    if let Some(dir) = folders.program_files.as_deref().filter(|s| !s.is_empty()) {
        env.push(("ProgramFiles", dir.to_string()));
        #[cfg(target_pointer_width = "64")]
        env.push(("ProgramW6432", dir.to_string()));
    }
    if let Some(dir) = folders
        .program_files_x86
        .as_deref()
        .filter(|s| !s.is_empty())
    {
        env.push(("ProgramFiles(x86)", dir.to_string()));
    }
    if let Some(dir) = folders
        .common_program_files
        .as_deref()
        .filter(|s| !s.is_empty())
    {
        env.push(("CommonProgramFiles", dir.to_string()));
        #[cfg(target_pointer_width = "64")]
        env.push(("CommonProgramW6432", dir.to_string()));
    }
    if let Some(dir) = folders
        .common_program_files_x86
        .as_deref()
        .filter(|s| !s.is_empty())
    {
        env.push(("CommonProgramFiles(x86)", dir.to_string()));
    }
    if let Some(dir) = folders.program_data.as_deref().filter(|s| !s.is_empty()) {
        env.push(("ProgramData", dir.to_string()));
        env.push(("ALLUSERSPROFILE", dir.to_string()));
    }
    if let Some(dir) = folders.public_dir.as_deref().filter(|s| !s.is_empty()) {
        env.push(("PUBLIC", dir.to_string()));
    }
    if let Some(dir) = folders.user_profile.as_deref().filter(|s| !s.is_empty()) {
        env.push(("USERPROFILE", dir.to_string()));
    }
    if let Some(dir) = folders.app_data.as_deref().filter(|s| !s.is_empty()) {
        env.push(("APPDATA", dir.to_string()));
    }
    if let Some(dir) = folders.local_app_data.as_deref().filter(|s| !s.is_empty()) {
        env.push(("LOCALAPPDATA", dir.to_string()));
    }
    env
}

fn windows_system_environment(root: &str) -> Vec<(&'static str, String)> {
    let folders = WindowsKnownFolders {
        program_files: known_folder_path(&FOLDERID_ProgramFiles),
        program_files_x86: known_folder_path(&FOLDERID_ProgramFilesX86),
        common_program_files: known_folder_path(&FOLDERID_ProgramFilesCommon),
        common_program_files_x86: known_folder_path(&FOLDERID_ProgramFilesCommonX86),
        program_data: known_folder_path(&FOLDERID_ProgramData),
        public_dir: known_folder_path(&FOLDERID_Public),
        user_profile: known_folder_path(&FOLDERID_Profile),
        app_data: known_folder_path(&FOLDERID_RoamingAppData),
        local_app_data: known_folder_path(&FOLDERID_LocalAppData),
    };
    build_windows_system_environment(root, &folders)
}

pub fn installation_environment() -> Vec<(&'static str, String)> {
    let root = windows_root().unwrap_or_default();
    windows_system_environment(&root)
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
    let created = if unsafe { CreateDirectoryW(target.as_ptr(), &attrs) } == 0 {
        let err = unsafe { GetLastError() };
        if err != ERROR_ALREADY_EXISTS {
            return Err(io::Error::from_raw_os_error(err as i32).into());
        }
        false
    } else {
        true
    };
    if created {
        protect_installation_path(dir)?;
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

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn proxy_conflict_checks_only_resolve_server_hosts() {
        let list = "http=proxy.test:3128; https=https://user:pass@server.test:8080/;socks=[fd00::1]:1080;fd00::2;127.0.0.1:9000;http=;";
        assert_eq!(
            list.split(';')
                .filter_map(manual_proxy_host)
                .collect::<Vec<_>>(),
            [
                "proxy.test",
                "server.test",
                "fd00::1",
                "fd00::2",
                "127.0.0.1"
            ]
        );
    }

    #[test]
    fn windows_drive_extracts_drive_prefix() {
        assert_eq!(windows_drive(r"C:\Windows"), Some("C:".to_string()));
        assert_eq!(windows_drive(r"D:\Win"), Some("D:".to_string()));
        assert_eq!(windows_drive(""), None);
        assert_eq!(windows_drive(r"\Windows"), None);
    }

    #[test]
    fn build_windows_system_environment_includes_setupapi_essentials() {
        let folders = WindowsKnownFolders {
            program_files: Some(r"C:\Program Files".to_string()),
            program_files_x86: Some(r"C:\Program Files (x86)".to_string()),
            common_program_files: Some(r"C:\Program Files\Common Files".to_string()),
            common_program_files_x86: Some(r"C:\Program Files (x86)\Common Files".to_string()),
            program_data: Some(r"C:\ProgramData".to_string()),
            public_dir: Some(r"C:\Users\Public".to_string()),
            user_profile: Some(r"C:\Users\Admin".to_string()),
            app_data: Some(r"C:\Users\Admin\AppData\Roaming".to_string()),
            local_app_data: Some(r"C:\Users\Admin\AppData\Local".to_string()),
        };
        let env: HashMap<&'static str, String> =
            build_windows_system_environment(r"C:\Windows", &folders)
                .into_iter()
                .collect();

        assert_eq!(
            env.get("SystemRoot").map(String::as_str),
            Some(r"C:\Windows")
        );
        assert_eq!(env.get("WINDIR").map(String::as_str), Some(r"C:\Windows"));
        assert_eq!(env.get("SystemDrive").map(String::as_str), Some("C:"));
        assert_eq!(
            env.get("ComSpec").map(String::as_str),
            Some(r"C:\Windows\System32\cmd.exe")
        );
        assert_eq!(
            env.get("DriverData").map(String::as_str),
            Some(r"C:\Windows\System32\Drivers\DriverData")
        );
        assert_eq!(
            env.get("TEMP").map(String::as_str),
            Some(r"C:\Windows\Temp")
        );
        assert_eq!(env.get("TMP").map(String::as_str), Some(r"C:\Windows\Temp"));
        assert_eq!(env.get("OS").map(String::as_str), Some("Windows_NT"));
        assert_eq!(
            env.get("ProgramFiles").map(String::as_str),
            Some(r"C:\Program Files")
        );
        assert_eq!(
            env.get("ProgramData").map(String::as_str),
            Some(r"C:\ProgramData")
        );
        assert_eq!(
            env.get("ALLUSERSPROFILE").map(String::as_str),
            Some(r"C:\ProgramData")
        );
        let path = env.get("PATH").expect("PATH must be present");
        assert!(path.contains(r"C:\Windows\System32"));
        assert!(path.contains(r"C:\Windows\System32\Wbem"));
        assert!(path.contains(r"C:\Windows\System32\WindowsPowerShell\v1.0"));
        assert!(!path.contains(r"C:\Users\Admin"));
    }

    #[test]
    fn installation_environment_resolves_live_windows_system_vars() {
        let env: HashMap<&'static str, String> = installation_environment().into_iter().collect();
        for required in [
            "SystemRoot",
            "WINDIR",
            "SystemDrive",
            "PATH",
            "ComSpec",
            "DriverData",
            "TEMP",
            "TMP",
            "OS",
            "PATHEXT",
            "PROCESSOR_ARCHITECTURE",
            "ProgramFiles",
            "ProgramData",
            "ALLUSERSPROFILE",
        ] {
            let value = env
                .get(required)
                .unwrap_or_else(|| panic!("missing required Windows env var {required}"));
            assert!(
                !value.is_empty(),
                "expected non-empty Windows env var {required}"
            );
        }
    }

    #[test]
    fn sockaddr_inet_roundtrips_ipv4_and_ipv6() {
        let v4 = IpAddr::V4(Ipv4Addr::new(198, 19, 252, 1));
        assert_eq!(sockaddr_inet_to_ip(&ip_to_sockaddr_inet(v4)), Some(v4));

        let v6 = IpAddr::V6(Ipv6Addr::from_str("fdac:198:19:ffff::1").unwrap());
        assert_eq!(sockaddr_inet_to_ip(&ip_to_sockaddr_inet(v6)), Some(v6));
    }

    #[tokio::test]
    async fn native_iphelper_read_routes_returns_host_routes() {
        let routes = read_routes(Duration::from_secs(5))
            .await
            .expect("GetIpForwardTable2 should succeed");
        assert!(!routes.is_empty(), "expected non-empty Windows route table");
    }

    #[test]
    fn nrpt_rule_guid_formats_standard_guid_from_session_id() {
        assert_eq!(
            nrpt_rule_guid("0123456789abcdef0123456789abcdef0123456789abcdef"),
            "{01234567-89ab-cdef-0123-456789abcdef}"
        );
    }

    #[test]
    fn read_nrpt_namespaces_reads_registry_cleanly() {
        let _ = read_nrpt_namespaces(NRPT_POLICY_ROOT).expect("policy root read should succeed");
        let _ = read_nrpt_namespaces(NRPT_LOCAL_ROOT).expect("local root read should succeed");
    }

    #[test]
    fn should_remove_nrpt_rule_handles_partial_and_modified_rules() {
        let marker = "PagaShell TUN ps-0123456789ab.corp.test";
        let dns = ["198.19.252.2"];
        assert!(should_remove_nrpt_rule(Some(marker), marker, None, &[], &dns).unwrap());
        assert!(
            should_remove_nrpt_rule(Some(marker), marker, Some("198.19.252.2"), &[], &dns).unwrap()
        );
        assert!(should_remove_nrpt_rule(
            Some(marker),
            marker,
            Some("1.1.1.1"),
            &["corp.test".into()],
            &dns
        )
        .is_err());
        assert!(
            should_remove_nrpt_rule(Some(marker), marker, None, &["corp.test".into()], &dns)
                .is_err()
        );
        assert!(
            !should_remove_nrpt_rule(Some("other"), marker, Some("1.1.1.1"), &[], &dns).unwrap()
        );
    }
}
