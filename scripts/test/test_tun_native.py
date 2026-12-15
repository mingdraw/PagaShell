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
        select_route = False
        while (line := self.rfile.readline(4096)) not in (b"\r\n", b""):
            if line.strip().lower() == b"x-pagashell-adapter-route: select":
                select_route = True
        authority = request[1]
        self.server.requests.put((authority, select_route))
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

    def reconfigure(self, plan):
        request = json.dumps({**plan, "token": self.app_token})
        self.socket.sendall(b"reconfigure " + request.encode() + b"\n")
        self.expect("reconfigured")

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


def exchange(proxy, address, succeeds=True, *, select_route=False):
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
    actual, selected = proxy.requests.get(timeout=5)
    require(actual == expected, f"expected CONNECT {expected}, got {actual}")
    require(selected == select_route, f"unexpected exit selection for {address}")
    require((reply == b"pong") == succeeds, f"unexpected TCP result for {address}")


def native_case(executable, proxy, ending, *, global_mode=False):
    lease_id = secrets.token_hex(24)
    suffix = f"paga-{lease_id[:12]}.test"
    second_suffix = f"paga-{lease_id[12:24]}.test"
    hostname = f"git.{suffix}"
    exact = [f"exact.paga-{lease_id[12:24]}.test"] if sys.platform == "win32" else []
    plan = {
        "id": lease_id, "port": proxy.server_address[1], "controlIps": [CONTROL_IP],
        "global": global_mode,
        "routes": [] if global_mode else [f"{TARGET_IP}/32"],
        "suffix": [suffix], "exact": exact,
    }
    if sys.platform == "darwin" and ending == "stop" and not global_mode:
        plan["suffix"].append(second_suffix)
    target_before, unrelated_before, ipv6_before, control_before = map(
        route, (TARGET_IP, UNRELATED_IP, UNRELATED_IPV6, CONTROL_IP)
    )

    def check_routes():
        require(route(TARGET_IP) != target_before, "matching IP route was not installed")
        require(route(UNRELATED_IP) != unrelated_before, "default IPv4 traffic was not captured")
        require(route(UNRELATED_IPV6) != ipv6_before, "default IPv6 traffic was not captured")
        require(route(CONTROL_IP) == control_before, "gateway control path changed")

    helper = Helper(executable, plan)
    try:
        helper.expect("ready")
        check_routes()
        ip = ipaddress.ip_address(socket.getaddrinfo(hostname, CONNECT_PORT, socket.AF_INET)[0][4][0])
        require(any(ip in ipaddress.ip_network(block) for block in FAKE_IP_RANGES),
                f"system DNS did not return a TUN fake IP for {hostname}")
        exchange(proxy, hostname)
        exchange(proxy, suffix)
        exchange(proxy, TARGET_IP)
        exchange(proxy, UNRELATED_IP, select_route=not global_mode)
        exchange(proxy, UNRELATED_IPV6, select_route=not global_mode)
        if exact:
            exchange(proxy, exact[0])
        exchange(proxy, f"rejected.{suffix}", succeeds=False)

        if ending == "stop" and not global_mode:
            if sys.platform == "darwin":
                # Remove the last gateway, prepare only its control bypass, then
                # republish both suffixes without restarting the adapter.
                exchange(proxy, f"git.{second_suffix}")
                controls_only = {**plan, "suffix": [], "routes": []}
                helper.reconfigure({**controls_only, "controlIps": []})
                for domain in plan["suffix"]:
                    clean_dns(plan, domain)
                helper.reconfigure(controls_only)
                helper.reconfigure(plan)
                check_routes()
                exchange(proxy, f"git.{second_suffix}")
                exchange(proxy, f"uncached.{second_suffix}")
                exchange(proxy, TARGET_IP)
            helper.reconfigure({**plan, "global": True, "routes": []})
            check_routes()
            exchange(proxy, UNRELATED_IP)
            helper.reconfigure(plan)
            check_routes()
            exchange(proxy, UNRELATED_IP, select_route=True)
            exchange(proxy, TARGET_IP)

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
        require(route(TARGET_IP) == target_before, "matching IP route was not restored")
        require(route(UNRELATED_IP) == unrelated_before, "unmatched route changed during cleanup")
        require(route(UNRELATED_IPV6) == ipv6_before, "IPv6 route was not restored")
        require(route(CONTROL_IP) == control_before, "gateway control path changed during cleanup")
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
    args = parser.parse_args()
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
                native_case(helper, proxy, ending)
            native_case(helper, proxy, "stop", global_mode=True)
        finally:
            proxy.shutdown()
            listener.join()


if __name__ == "__main__":
    main()
