package main

import (
	"context"
	"crypto/sha256"
	"encoding/base64"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"math/bits"
	"net"
	"net/netip"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"syscall"
	"unicode/utf16"
	"unsafe"

	"golang.org/x/sys/windows"
)

var (
	kernel          = syscall.NewLazyDLL("kernel32.dll")
	createMutex     = kernel.NewProc("CreateMutexW")
	systemDirectory = kernel.NewProc("GetSystemWindowsDirectoryW")
)

func lockNetwork() (func(), error) {
	name, _ := syscall.UTF16PtrFromString(`Global\PagaShell.ProxyTUN`)
	value, _, err := createMutex.Call(0, 0, uintptr(unsafe.Pointer(name)))
	if value == 0 {
		return nil, err
	}
	handle := syscall.Handle(value)
	// Mutex ownership stays with the Windows thread that acquired it.
	runtime.LockOSThread()
	if acquired, err := syscall.WaitForSingleObject(handle, 0); err != nil || (acquired != 0 && acquired != 0x80) {
		_ = syscall.CloseHandle(handle)
		runtime.UnlockOSThread()
		return nil, errors.New("another TUN helper owns the network")
	}
	release := kernel.NewProc("ReleaseMutex")
	return func() {
		_, _, _ = release.Call(value)
		_ = syscall.CloseHandle(handle)
		runtime.UnlockOSThread()
	}, nil
}

func verifyDriver() (func(), error) {
	exe, err := os.Executable()
	if err != nil {
		return nil, err
	}
	return verifyInstallationDriver(filepath.Dir(exe))
}

func winTunDigest() string {
	switch runtime.GOARCH {
	case "amd64":
		return "e5da8447dc2c320edc0fc52fa01885c103de8c118481f683643cacc3220dafce"
	case "arm64":
		return "f7ba89005544be9d85231a9e0d5f23b2d15b3311667e2dad0debd344918a3f80"
	default:
		return ""
	}
}

func verifyInstallationDriver(dir string) (func(), error) {
	dll := filepath.Join(dir, "wintun.dll")
	path, err := windows.UTF16PtrFromString(dll)
	if err != nil {
		return nil, err
	}
	// Keep a read-only share open until the verified DLL is mapped. No other
	// process can replace it between the checksum and the Wintun API call.
	handle, err := windows.CreateFile(path, windows.GENERIC_READ, windows.FILE_SHARE_READ,
		nil, windows.OPEN_EXISTING, windows.FILE_FLAG_OPEN_REPARSE_POINT, 0)
	if err != nil {
		return nil, err
	}
	file := os.NewFile(uintptr(handle), dll)
	fail := func(err error) (func(), error) { _ = file.Close(); return nil, err }
	var stat windows.ByHandleFileInformation
	if err := windows.GetFileInformationByHandle(handle, &stat); err != nil ||
		stat.FileAttributes&(windows.FILE_ATTRIBUTE_REPARSE_POINT|windows.FILE_ATTRIBUTE_DIRECTORY) != 0 {
		return fail(errors.New("unsafe Wintun DLL"))
	}
	sum := sha256.New()
	n, err := io.Copy(sum, io.LimitReader(file, 1<<20))
	if err != nil || n >= 1<<20 || hex.EncodeToString(sum.Sum(nil)) != winTunDigest() {
		return fail(errors.New("Wintun DLL digest mismatch"))
	}
	module, err := windows.LoadLibraryEx(dll, 0, windows.LOAD_LIBRARY_SEARCH_SYSTEM32)
	if err != nil {
		return fail(err)
	}
	return func() { _ = windows.FreeLibrary(module); _ = file.Close() }, nil
}

func chooseInterface(id string) (string, error) {
	name := "PagaShellTun-" + id
	if _, err := net.InterfaceByName(name); err == nil {
		return "", errors.New("interface already exists")
	}
	return name, nil
}

func exitSignals() []os.Signal { return []os.Signal{os.Interrupt, syscall.SIGTERM} }

func configureInterface(ctx context.Context, iface string, a addressSet) error {
	_, err := powershellWithInput(ctx, `
$p = [Console]::In.ReadToEnd() | ConvertFrom-Json
Set-NetIPInterface -InterfaceAlias $p.iface -AddressFamily IPv6 -DadTransmits 0 -RouterDiscovery Disabled
foreach ($value in $p.addresses) {
  $a = $value.Split('/')
  New-NetIPAddress -InterfaceAlias $p.iface -IPAddress $a[0] -PrefixLength ([byte] $a[1]) -PolicyStore ActiveStore | Out-Null
}
`, object{"iface": iface, "addresses": []string{a.link4, a.link6}})
	return err
}

func windowsRoot() (string, error) {
	buf := make([]uint16, 32768)
	count, _, err := systemDirectory.Call(uintptr(unsafe.Pointer(&buf[0])), uintptr(len(buf)))
	if count == 0 || count >= uintptr(len(buf)) {
		return "", err
	}
	return syscall.UTF16ToString(buf[:count]), nil
}

func powershell(ctx context.Context, statement string) ([]byte, error) {
	return powershellWithInput(ctx, statement, nil)
}

func powershellWithInput(ctx context.Context, statement string, input object) ([]byte, error) {
	root, err := windowsRoot()
	if err != nil {
		return nil, err
	}
	header := `
$ErrorActionPreference = 'Stop'
$env:PSModulePath = (Join-Path $PSHOME 'Modules') + ';' + (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\Modules')
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
`
	u := utf16.Encode([]rune(header + statement))
	source := make([]byte, len(u)*2)
	for i, unit := range u {
		binary.LittleEndian.PutUint16(source[i*2:], unit)
	}
	cmd := exec.CommandContext(ctx, filepath.Join(root, "System32", "WindowsPowerShell", "v1.0", "powershell.exe"),
		"-NoLogo", "-NoProfile", "-NonInteractive", "-EncodedCommand", base64.StdEncoding.EncodeToString(source))
	cmd.SysProcAttr = &syscall.SysProcAttr{CreationFlags: 0x08000000}
	cmd.Env = []string{
		"SystemRoot=" + root,
		"PATH=" + filepath.Join(root, "System32"),
		"PSModulePath=" + filepath.Join(root, "System32", "WindowsPowerShell", "v1.0", "Modules"),
	}
	if input != nil {
		data, err := json.Marshal(input)
		if err != nil {
			return nil, err
		}
		cmd.Stdin = strings.NewReader(string(data))
	}
	return cmd.Output()
}

func readRoutes(ctx context.Context) ([]hostRoute, error) {
	b, err := powershell(ctx, `ConvertTo-Json -Compress -InputObject @(Get-NetRoute -PolicyStore ActiveStore | Select-Object DestinationPrefix, InterfaceAlias)`)
	if err != nil {
		return nil, err
	}
	var entries []struct{ DestinationPrefix, InterfaceAlias string }
	if err := json.Unmarshal(b, &entries); err != nil {
		return nil, err
	}
	var routes []hostRoute
	for _, row := range entries {
		if p, ok := routePrefix(row.DestinationPrefix); ok {
			routes = append(routes, hostRoute{p, row.InterfaceAlias})
		}
	}
	return routes, nil
}

func configureRoutes(ctx context.Context, iface string, routes []string) (cleanup, error) {
	input := object{"iface": iface, "routes": routes}
	undo := func(ctx context.Context) error {
		return removeWindowsRoutes(ctx, input)
	}
	_, err := powershellWithInput(ctx, `
$p = [Console]::In.ReadToEnd() | ConvertFrom-Json
foreach ($route in $p.routes) {
  $hop = if ($route.Contains(':')) { '::' } else { '0.0.0.0' }
  New-NetRoute -DestinationPrefix $route -InterfaceAlias $p.iface -NextHop $hop -RouteMetric 0 -PolicyStore ActiveStore | Out-Null
}
`, input)
	return undo, err
}

func removeWindowsRoutes(ctx context.Context, input object) error {
	_, err := powershellWithInput(ctx, `
$p = [Console]::In.ReadToEnd() | ConvertFrom-Json
Get-NetRoute -PolicyStore ActiveStore | Where-Object {
  $_.InterfaceAlias -eq $p.iface -and ($p.all -or $_.DestinationPrefix -in $p.routes) -and
  $_.RouteMetric -eq 0 -and $_.NextHop -in @('0.0.0.0','::')
} | Remove-NetRoute -Confirm:$false
`, input)
	return err
}

func routeInterface(ctx context.Context, address string) (string, error) {
	interfaces, err := routeInterfaces(ctx, []string{address})
	if err != nil {
		return "", err
	}
	if name := interfaces[address]; name != "" {
		return name, nil
	}
	return "", errors.New("no unique route interface")
}

func routeInterfaces(ctx context.Context, addresses []string) (map[string]string, error) {
	if len(addresses) == 0 {
		return map[string]string{}, nil
	}
	out, err := powershellWithInput(ctx, `
$p = [Console]::In.ReadToEnd() | ConvertFrom-Json
$selected = @{}
foreach ($address in $p.addresses) {
  $links = @(Find-NetRoute -RemoteIPAddress $address -ErrorAction SilentlyContinue |
    Where-Object { $_.DestinationPrefix } | Select-Object -ExpandProperty InterfaceAlias -Unique)
  if ($links.Count -eq 1) { $selected[$address] = $links[0] }
}
ConvertTo-Json -InputObject $selected -Compress
`, object{"addresses": addresses})
	if err != nil {
		return nil, err
	}
	var result map[string]string
	if err := json.Unmarshal(out, &result); err != nil {
		return nil, err
	}
	return result, nil
}

func bindOriginalSocket(fd uintptr, iface *net.Interface, six bool) error {
	const unicastInterface = 31
	if six {
		return windows.SetsockoptInt(windows.Handle(fd), windows.IPPROTO_IPV6, unicastInterface, iface.Index)
	}
	return windows.SetsockoptInt(windows.Handle(fd), windows.IPPROTO_IP, unicastInterface, int(bits.ReverseBytes32(uint32(iface.Index))))
}

func checkDNS(ctx context.Context, p plan, probe string) error {
	b, err := powershell(ctx, `Get-DnsClientNrptPolicy -Effective | ForEach-Object { $_.Namespace }`)
	if err != nil {
		return err
	}
	for _, existing := range strings.Fields(string(b)) {
		for _, name := range append(append([]string{probe}, p.Exact...), p.Suffix...) {
			if dnsOverlap(existing, name) {
				return errors.New("a resolver already handles the domain")
			}
		}
	}
	return nil
}

func configureDNS(ctx context.Context, p plan, probe, _ string, dns string) (cleanup, error) {
	marker := "PagaShell TUN " + probe
	names := append(append([]string{}, p.Exact...), p.resolverDomains(probe)...)
	for _, suffix := range p.Suffix {
		names = append(names, "."+suffix)
	}
	input := object{"marker": marker, "dns": dns, "names": names}
	undo := func(ctx context.Context) error {
		return removeWindowsDNS(ctx, marker, []string{dns})
	}
	_, err := powershellWithInput(ctx, `
$p = [Console]::In.ReadToEnd() | ConvertFrom-Json
Add-DnsClientNrptRule -Namespace ([string[]] $p.names) -NameServers $p.dns -DisplayName $p.marker
Clear-DnsClientCache`, input)
	return undo, err
}

func removeWindowsDNS(ctx context.Context, marker string, dns []string) error {
	_, err := powershellWithInput(ctx, `
$p = [Console]::In.ReadToEnd() | ConvertFrom-Json
Get-DnsClientNrptRule | Where-Object { $_.DisplayName -eq $p.marker } |
ForEach-Object {
  $servers = @($_.NameServers)
  if ($servers.Count -ne 1 -or $servers[0] -notin $p.dns) { throw 'DNS rule changed' }
  Remove-DnsClientNrptRule -Name $_.Name -Confirm:$false
}
Clear-DnsClientCache`, object{"marker": marker, "dns": dns})
	return err
}

func recoverNetwork(ctx context.Context, p plan) error {
	var dns []string
	for _, a := range addressSets {
		dns = append(dns, a.dns)
	}
	if p.hasDNS() {
		if err := removeWindowsDNS(ctx, "PagaShell TUN "+p.probeDomain(), dns); err != nil {
			return err
		}
	}
	return removeWindowsRoutes(ctx, object{"iface": "PagaShellTun-" + p.interfaceID(), "all": true})
}

func verifyDNS(ctx context.Context, probe string, fake netip.Prefix) bool {
	b, err := powershell(ctx, "Resolve-DnsName -DnsOnly -NoHostsFile -QuickTimeout -Type A -Name '"+probe+
		"' | ForEach-Object { $_.IPAddress }")
	return err == nil && containsAddress(string(b), fake)
}
