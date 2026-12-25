#!/usr/bin/env python3
"""Verify the native TUN helper and system resolver on a desktop test host."""

import argparse
from contextlib import contextmanager
import ipaddress
import json
import os
from pathlib import Path
import queue
import secrets
import socket
import socketserver
import subprocess
import sys
import threading
import time


TARGET_IP = "192.0.2.17"
UNRELATED_IP = "203.0.113.19"
UNRELATED_IPV6 = "2001:db8:dead::19"
CONTROL_IP = "198.51.100.19"
CONNECT_PORT = 443
FAKE_IP_RANGES = ("198.19.0.0/17", "198.18.0.0/17")


class FixtureProxy(socketserver.ThreadingTCPServer):
    daemon_threads = True

    def __init__(self):
        super().__init__(("127.0.0.1", 0), ConnectHandler)
        self.requests = queue.Queue()
        self.rejected = set()


class ConnectHandler(socketserver.StreamRequestHandler):
    def handle(self):
        self.request.settimeout(5)
        request = self.rfile.readline(4096).decode("ascii").strip().split()
        if len(request) != 3 or request[0] != "CONNECT":
            return
        adapter_route = None
        while (line := self.rfile.readline(4096)) not in (b"\r\n", b""):
            if line.lower().startswith(b"x-pagashell-adapter-route:"):
                adapter_route = line.split(b":", 1)[1].strip().lower()
        authority = request[1]
        self.server.requests.put((authority, adapter_route))
        if authority in self.server.rejected:
            self.wfile.write(b"HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\n\r\n")
            return
        self.wfile.write(b"HTTP/1.1 200 Connection Established\r\n\r\n")
        if self.rfile.read(4) == b"ping":
            self.wfile.write(b"pong")


class Helper:
    def __init__(self, executable, plan):
        self.process = None
        self.socket = None
        self.lines = None
        try:
            token, self.app_token = secrets.token_hex(24), secrets.token_hex(24)
            with socket.create_server(("127.0.0.1", 0)) as listener:
                listener.settimeout(10)
                self.process = subprocess.Popen(
                    [str(executable), str(listener.getsockname()[1]), token, self.app_token],
                    stdin=subprocess.DEVNULL,
                )
                self.socket, _ = listener.accept()
            self.socket.settimeout(65)
            self.lines = self.socket.makefile("rb")
            require(self.status() == token, "unexpected helper token")
            request = json.dumps({**plan, "token": self.app_token})
            self.socket.sendall(request.encode() + b"\n")
        except BaseException:
            self.close()
            raise

    def status(self):
        return self.lines.readline(4096).decode("ascii").strip()

    def reconfigure(self, plan, expected="reconfigured"):
        request = json.dumps({**plan, "token": self.app_token})
        self.socket.sendall(b"reconfigure " + request.encode() + b"\n")
        self.expect(expected)

    def stop(self):
        self.socket.sendall(b"stop\n")
        self.expect("stopped")
        self.close()

    def expect(self, expected):
        status = self.status()
        require(status == expected, f"expected helper status {expected}, got {status!r}")

    def close(self):
        if self.socket is not None:
            try:
                self.socket.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass
            if self.lines is not None:
                self.lines.close()
                self.lines = None
            self.socket.close()
            self.socket = None
        if self.process is not None:
            try:
                self.process.wait(timeout=25)
            except subprocess.TimeoutExpired:
                self.process.kill()
                self.process.wait(timeout=5)
                raise
            finally:
                self.process = None


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def powershell(source):
    root = Path(os.environ["SystemRoot"])
    return subprocess.run(
        [str(root / "System32/WindowsPowerShell/v1.0/powershell.exe"),
         "-NoLogo", "-NoProfile", "-NonInteractive", "-Command", source],
        check=True, capture_output=True, text=True, timeout=8,
    ).stdout


def route(address):
    if sys.platform == "win32":
        return powershell(
            f"Find-NetRoute -RemoteIPAddress '{address}' -ErrorAction SilentlyContinue | "
            "Where-Object DestinationPrefix | ForEach-Object { "
            "'{0}|{1}|{2}' -f $_.InterfaceIndex, $_.DestinationPrefix, $_.NextHop }"
        ).strip()
    if sys.platform == "darwin":
        result = subprocess.run(
            ["/sbin/route", "-n", "get", "-inet6" if ":" in address else "-inet", address],
            capture_output=True, text=True, timeout=8,
        )
        return tuple(line.strip() for line in result.stdout.splitlines()
                     if line.strip().startswith(("interface:", "gateway:")))
    result = subprocess.run(
        ["ip", "-j", "route", "get", address], capture_output=True, text=True, timeout=8,
    )
    if result.returncode:
        return ()
    return tuple((row.get("dev"), row.get("gateway"), row.get("table"))
                 for row in json.loads(result.stdout))


def system_proxy():
    # Never log the user's proxy hosts, PAC URL or bypass list.
    settings, exceptions = {}, []
    if sys.platform == "darwin":
        text = subprocess.check_output(["/usr/sbin/scutil", "--proxy"], text=True, timeout=8)
        in_exceptions = False
        for line in text.splitlines():
            key, sep, value = line.strip().partition(" : ")
            if line.startswith("  ") and not line.startswith("   "):
                in_exceptions = key == "ExceptionsList"
                if sep and not in_exceptions and not value.startswith("<"):
                    settings[key] = value
            elif in_exceptions and sep and key.isdigit():
                exceptions.append(value)
    elif sys.platform == "win32":
        import winreg
        path = r"Software\Microsoft\Windows\CurrentVersion\Internet Settings"
        with winreg.OpenKey(winreg.HKEY_CURRENT_USER, path) as key:
            for name in ("ProxyEnable", "ProxyServer", "ProxyOverride", "AutoConfigURL"):
                try:
                    settings[name] = winreg.QueryValueEx(key, name)
                except FileNotFoundError:
                    pass
    return settings, exceptions


def check_proxy(before, plan):
    settings, original = before
    expected = {entry.lower() for entry in original}
    if (sys.platform == "darwin" and plan.get("standaloneRules")
            and any(settings.get(k + "Enable") == "1" for k in ("HTTP", "HTTPS", "SOCKS"))
            and settings.get("ProxyAutoConfigEnable") != "1"
            and settings.get("ProxyAutoDiscoveryEnable") != "1"):
        for domain in plan["suffix"]:
            expected.update((domain, f"*.{domain}"))
        for block in map(ipaddress.ip_network, plan["routes"]):
            expected.add(str(block.network_address) if block.num_addresses == 1 else str(block))
    # configd publishes asynchronously. An already existing exception must
    # keep its position and survive withdrawal of the matching rule.
    deadline = time.monotonic() + 3
    while True:
        after, entries = system_proxy()
        require(settings == after, "system proxy endpoint or mode changed")
        if (entries[:len(original)] == original
                and {entry.lower() for entry in entries} == expected
                and len(entries) == len(original) + len(expected - {s.lower() for s in original})):
            return
        require(time.monotonic() < deadline, "unexpected change in proxy exceptions")
        time.sleep(0.1)


def clean_dns(plan, suffix):
    if sys.platform == "win32":
        marker = f"PagaShell TUN ps-{plan['id'][:12]}.{suffix}"
        remaining = powershell(
            f"Get-DnsClientNrptRule | Where-Object DisplayName -eq '{marker}' | "
            "ForEach-Object Name"
        ).strip()
        require(not remaining, "Windows NRPT rule was not removed")
    elif sys.platform == "darwin":
        require(not (Path("/etc/resolver") / suffix).exists(), "macOS resolver was not removed")
    else:
        iface = f"pagatun{plan['id'][:8]}"
        require(iface not in {name for _, name in socket.if_nameindex()},
                "Linux TUN interface and its DNS policy were not removed")
        rules = subprocess.check_output(["ip", "-j", "-6", "rule", "show"], text=True, timeout=8)
        require(all(rule.get("oif") != iface for rule in json.loads(rules)),
                "Linux TUN policy routing rule was not removed")


def exchange(proxy, address, succeeds=True):
    host = f"[{address}]" if ":" in address else address
    expected = f"{host}:{CONNECT_PORT}"
    if not succeeds:
        proxy.rejected.add(expected)
    reply = b""
    try:
        with socket.create_connection((address, CONNECT_PORT), timeout=5) as connection:
            connection.sendall(b"ping")
            reply = connection.makefile("rb").read(4)
    except OSError:
        if succeeds:
            raise
    actual, adapter_route = proxy.requests.get(timeout=5)
    require(actual == expected, f"expected CONNECT {expected}, got {actual}")
    require(adapter_route == b"gateway", f"unexpected exit selection for {address}")
    require((reply == b"pong") == succeeds, f"unexpected TCP result for {address}")


def native_case(executable, proxy, ending, *, global_mode=False, vpn_probes=(), rules_only=False):
    lease_id = secrets.token_hex(24)
    suffix = f"paga-{lease_id[:12]}.test"
    second_suffix = f"paga-{lease_id[12:24]}.test"
    hostname = f"git.{suffix}"
    exact = [f"exact.paga-{lease_id[12:24]}.test"] if sys.platform == "win32" else []
    plan = {
        "id": lease_id, "port": proxy.server_address[1], "controlIps": [CONTROL_IP],
        "global": global_mode, "standaloneRules": not global_mode,
        "routes": [] if global_mode else [f"{TARGET_IP}/32"],
        "suffix": [suffix], "exact": exact,
    }
    if sys.platform == "darwin" and ending == "stop" and not global_mode:
        plan["suffix"].append(second_suffix)
    target_before, unrelated_before, ipv6_before, control_before = map(
        route, (TARGET_IP, UNRELATED_IP, UNRELATED_IPV6, CONTROL_IP)
    )
    vpn_routes = {address: route(address) for address in vpn_probes}
    require(all(vpn_routes.values()), "VPN probe has no original route")
    proxy_before = system_proxy()

    def check_routes(active):
        # Compare kernel path selection without sending traffic to an
        # unrelated destination on the host's real network.
        networks = list(map(ipaddress.ip_network, active.get("routes", [])))
        for address, before in (
            (TARGET_IP, target_before),
            (UNRELATED_IP, unrelated_before),
            (UNRELATED_IPV6, ipv6_before),
        ):
            captured = active.get("global") or any(ipaddress.ip_address(address) in n for n in networks)
            after = route(address)
            if captured:
                require(after and after != before, f"missing capture route for {address}")
            else:
                require(after == before, f"original route changed for {address}")
        require(route(CONTROL_IP) == control_before, "gateway control path changed")
        if not active.get("global"):
            for address, original in vpn_routes.items():
                require(route(address) == original, "an out-of-rule VPN path changed")
        check_proxy(proxy_before, active)

    helper = Helper(executable, plan)
    try:
        helper.expect("ready")
        check_routes(plan)
        ip = ipaddress.ip_address(socket.getaddrinfo(hostname, CONNECT_PORT, socket.AF_INET)[0][4][0])
        require(any(ip in ipaddress.ip_network(block) for block in FAKE_IP_RANGES),
                f"system DNS did not return a TUN fake IP for {hostname}")
        exchange(proxy, hostname)
        exchange(proxy, suffix)
        exchange(proxy, TARGET_IP)
        if global_mode:
            exchange(proxy, UNRELATED_IP)
            exchange(proxy, UNRELATED_IPV6)
        if exact:
            exchange(proxy, exact[0])
        exchange(proxy, f"rejected.{suffix}", succeeds=False)

        if ending == "stop" and not global_mode:
            # Change both families on the same lease, keeping the split DNS
            # mapping. A conflicting update must leave that lease untouched.
            replacement = {**plan, "routes": [f"{UNRELATED_IP}/32", f"{UNRELATED_IPV6}/128"]}
            helper.reconfigure(replacement)
            check_routes(replacement)
            exchange(proxy, UNRELATED_IP)
            exchange(proxy, UNRELATED_IPV6)
            helper.reconfigure({**plan, "routes": [f"{CONTROL_IP}/32"]},
                               expected="reconfigure-failed:conflict")
            check_routes(replacement)
            exchange(proxy, hostname)
            helper.reconfigure(plan)
            check_routes(plan)
            exchange(proxy, TARGET_IP)
            if sys.platform == "darwin":
                # Remove the last gateway, prepare only its control bypass, then
                # republish both suffixes without restarting the adapter.
                exchange(proxy, f"git.{second_suffix}")
                controls_only = {**plan, "suffix": [], "routes": []}
                helper.reconfigure({**controls_only, "controlIps": []})
                check_routes(controls_only)
                for domain in plan["suffix"]:
                    clean_dns(plan, domain)
                helper.reconfigure(controls_only)
                helper.reconfigure(plan)
                check_routes(plan)
                exchange(proxy, f"git.{second_suffix}")
                exchange(proxy, f"uncached.{second_suffix}")
                exchange(proxy, TARGET_IP)
            if not rules_only:
                global_plan = {**plan, "global": True, "standaloneRules": False, "routes": []}
                helper.reconfigure(global_plan)
                check_routes(global_plan)
                exchange(proxy, UNRELATED_IP)
                exchange(proxy, UNRELATED_IPV6)
                helper.reconfigure(plan)
                check_routes(plan)
                exchange(proxy, TARGET_IP)
                exchange(proxy, hostname)

        if ending == "stop":
            helper.stop()
        elif ending == "owner-disconnect":
            helper.close()
        else:
            helper.process.kill()
            helper.close()
            recovery = Helper(executable, {**plan, "restore": True})
            try:
                recovery.expect("stopped")
            finally:
                recovery.close()
        check_routes({})
        for domain in plan["suffix"]:
            clean_dns(plan, domain)
    except BaseException:
        try:
            helper.close()
            recovery = Helper(executable, {**plan, "restore": True})
            try:
                recovery.expect("stopped")
            finally:
                recovery.close()
        except Exception as cleanup_error:
            print(f"TUN cleanup retry failed: {cleanup_error}", file=sys.stderr)
        raise
    finally:
        helper.close()
    print(f"PASS {'global' if global_mode else 'rule'} {ending}")


def installation_status(component):
    result = subprocess.run(
        [component, "installation-status"],
        capture_output=True, text=True, check=True, timeout=10,
    )
    return json.loads(result.stdout)


@contextmanager
def installed_component(bundle):
    if installation_status(bundle)["state"] != "notInstalled":
        raise RuntimeError("Run in a test environment without a PagaShell virtual adapter installation")
    try:
        subprocess.run([bundle, "install"], check=True, timeout=40)
        status = installation_status(bundle)
        if status["state"] != "installed":
            raise RuntimeError(f"Virtual adapter installation did not activate: {status['state']}")
        installed = Path(status["path"])
        if not installed.is_absolute() or not installed.is_file() or installed == bundle:
            raise RuntimeError("Invalid installed virtual adapter path")
        print("PASS virtual adapter installation")
        yield installed
    finally:
        subprocess.run([bundle, "uninstall"], check=True, timeout=40)
        if installation_status(bundle)["state"] != "notInstalled":
            raise RuntimeError("Virtual adapter uninstall did not remove the installed component")
        print("PASS virtual adapter uninstall")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--helper", type=Path, required=True)
    parser.add_argument("--vpn-probe", action="append", type=ipaddress.ip_address, default=[],
                        help="check this VPN path after rule edits, mode changes and cleanup (repeatable)")
    parser.add_argument("--rules-only", action="store_true",
                        help="skip global capture on a test host with an existing split-default VPN")
    args = parser.parse_args()
    probes = [str(address) for address in args.vpn_probe]
    if any("%" in addr or addr in (TARGET_IP, UNRELATED_IP, UNRELATED_IPV6, CONTROL_IP)
           for addr in probes):
        parser.error("VPN probes must be unscoped IPs outside the test targets")
    if sys.platform == "win32":
        import ctypes
        elevated = ctypes.windll.shell32.IsUserAnAdmin()
    else:
        elevated = os.geteuid() == 0
    if not elevated:
        parser.error("Run on the target platform in an administrator terminal")
    bundled = args.helper.resolve(strict=True)
    with installed_component(bundled) as helper, FixtureProxy() as proxy:
        listener = threading.Thread(target=proxy.serve_forever, daemon=True)
        listener.start()
        try:
            for ending in ("stop", "owner-disconnect", "worker-death"):
                native_case(helper, proxy, ending, vpn_probes=probes, rules_only=args.rules_only)
            if not args.rules_only:
                native_case(helper, proxy, "stop", global_mode=True, vpn_probes=probes)
        finally:
            proxy.shutdown()
            listener.join()


if __name__ == "__main__":
    main()
