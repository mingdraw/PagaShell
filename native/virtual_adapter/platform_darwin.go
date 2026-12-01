package main

import (
	"context"
	"errors"
	"fmt"
	"net"
	"net/netip"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"time"

	"golang.org/x/sys/unix"
)

func chooseInterface(_ string) (string, error) {
	interfaces, err := net.Interfaces()
	if err != nil {
		return "", err
	}
	used := map[string]bool{}
	for _, iface := range interfaces {
		used[iface.Name] = true
	}
	for i := 0; i < 256; i++ {
		name := "utun" + strconv.Itoa(i)
		if !used[name] {
			return name, nil
		}
	}
	return "", errors.New("no free utun interface")
}

func configureInterface(ctx context.Context, iface string, a addressSet) error {
	v4 := netip.MustParsePrefix(a.link4)
	// utun is point-to-point. The peer is the virtual DNS server.
	if _, err := command(ctx, "/sbin/ifconfig", iface, "inet", v4.Addr().String(),
		a.dns, "netmask", "255.255.255.252", "up"); err != nil {
		return err
	}
	_, err := command(ctx, "/sbin/ifconfig", iface, "inet6", a.link6, "up")
	return err
}

func readRoutes(ctx context.Context) ([]hostRoute, error) {
	var routes []hostRoute
	for _, family := range []string{"inet", "inet6"} {
		output, err := command(ctx, "/usr/sbin/netstat", "-rn", "-W", "-f", family)
		if err != nil {
			return nil, err
		}
		for _, line := range strings.Split(string(output), "\n") {
			fields := strings.Fields(line)
			if len(fields) < 4 || fields[0] == "Destination" {
				continue
			}
			if fields[0] == "default" {
				block := "0.0.0.0/0"
				if family == "inet6" {
					block = "::/0"
				}
				routes = append(routes, hostRoute{netip.MustParsePrefix(block), fields[3]})
				continue
			}
			if p, ok := routePrefix(fields[0]); ok {
				if strings.Contains(fields[2], "H") {
					p = netip.PrefixFrom(p.Addr(), p.Addr().BitLen())
				}
				routes = append(routes, hostRoute{p, fields[3]})
			}
		}
	}
	return routes, nil
}

func configureRoutes(ctx context.Context, iface string, routes []string) (cleanup, error) {
	var added []netip.Prefix
	run := func(ctx context.Context, action string, block netip.Prefix) error {
		family := "-inet6"
		if block.Addr().Is4() {
			family = "-inet"
		}
		_, err := command(ctx, "/sbin/route", "-n", action, family, "-net", block.String(), "-interface", iface)
		return err
	}
	undo := func(ctx context.Context) error {
		current, err := readRoutes(ctx)
		if err != nil {
			return err
		}
		var result error
		for _, block := range added {
			for _, record := range current {
				if record.block == block && record.iface == iface {
					result = errors.Join(result, run(ctx, "delete", block))
				}
			}
		}
		return result
	}
	for _, block := range prefixes(routes) {
		// Use add; never replace an existing route on another interface.
		if err := run(ctx, "add", block); err != nil {
			owned := false
			if existing, err := readRoutes(ctx); err == nil {
				for _, route := range existing {
					owned = owned || (route.block == block && route.iface == iface)
				}
			}
			if !owned {
				return undo, err
			}
			continue // point-to-point peer routes are added by ifconfig
		}
		added = append(added, block)
	}
	return undo, nil
}

func routeInterface(ctx context.Context, address string) (string, error) {
	family := "-inet6"
	if !strings.Contains(address, ":") {
		family = "-inet"
	}
	b, err := command(ctx, "/sbin/route", "-n", "get", family, address)
	if err != nil {
		return "", err
	}
	for _, line := range strings.Split(string(b), "\n") {
		if name, ok := strings.CutPrefix(strings.TrimSpace(line), "interface:"); ok {
			return strings.TrimSpace(name), nil
		}
	}
	return "", errors.New("no route interface")
}

func bindOriginalSocket(fd uintptr, iface *net.Interface, six bool) error {
	if six {
		return unix.SetsockoptInt(int(fd), unix.IPPROTO_IPV6, unix.IPV6_BOUND_IF, iface.Index)
	}
	return unix.SetsockoptInt(int(fd), unix.IPPROTO_IP, unix.IP_BOUND_IF, iface.Index)
}

const resolverDir = "/etc/resolver"

func checkDNS(ctx context.Context, p plan, probe string) error {
	output, err := command(ctx, "/usr/sbin/scutil", "--dns")
	if err != nil {
		return err
	}
	existing := regexp.MustCompile(`(?m)^\s*domain\s*:\s*(\S+)`).FindAllStringSubmatch(string(output), -1)
	for _, item := range existing {
		for _, name := range append([]string{probe}, p.Suffix...) {
			if dnsOverlap(item[1], name) {
				return errors.New("a resolver already handles the domain")
			}
		}
	}
	return nil
}

func configureDNS(_ context.Context, p plan, probe, _ string, dns string) (cleanup, error) {
	if err := os.Mkdir(resolverDir, 0755); err != nil && !os.IsExist(err) {
		return nil, err
	}
	info, err := os.Lstat(resolverDir)
	if err != nil || !info.IsDir() || info.Mode().Perm()&0022 != 0 {
		return nil, errors.New("unsafe resolver directory")
	}
	content := resolverContent(probe, dns)
	var files []string
	undo := func(context.Context) error {
		var result error
		for _, name := range files {
			b, err := os.ReadFile(name)
			switch {
			case os.IsNotExist(err):
				continue
			case err != nil:
				result = errors.Join(result, err)
			case string(b) == content:
				if err := os.Remove(name); !os.IsNotExist(err) {
					result = errors.Join(result, err)
				}
			case strings.Contains(string(b), dns):
				return errors.New("resolver still points to the TUN after an external change")
			}
		}
		return result
	}
	seen := map[string]bool{}
	for _, domain := range p.resolverDomains(probe) {
		if seen[domain] {
			continue
		}
		seen[domain] = true
		name := filepath.Join(resolverDir, domain)
		f, err := os.OpenFile(name, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0644)
		if err != nil {
			return undo, err
		}
		_, writeErr := f.WriteString(content)
		err = errors.Join(writeErr, f.Close())
		if err != nil {
			_ = os.Remove(name)
			return undo, err
		}
		files = append(files, name)
	}
	return undo, nil
}

func resolverContent(probe, dns string) string {
	return fmt.Sprintf("# PagaShell TUN %s\nnameserver %s\n", probe, dns)
}

func recoverNetwork(ctx context.Context, p plan) error {
	if p.hasDNS() {
		probe := p.probeDomain()
		for _, domain := range p.resolverDomains(probe) {
			file := filepath.Join(resolverDir, domain)
			b, err := os.ReadFile(file)
			if os.IsNotExist(err) {
				continue
			}
			if err != nil {
				return err
			}
			for _, a := range addressSets {
				if string(b) == resolverContent(probe, a.dns) {
					if err := os.Remove(file); err != nil && !os.IsNotExist(err) {
						return err
					}
					break
				}
				if strings.HasPrefix(string(b), "# PagaShell TUN "+probe+"\n") &&
					strings.Contains(string(b), a.dns) {
					return errors.New("resolver changed")
				}
			}
		}
	}
	// The kernel closes the original worker's utun on process exit.
	b, err := os.ReadFile(p.darwinOwnerFile())
	if os.IsNotExist(err) {
		_ = os.Remove(p.darwinOwnerFile() + ".pending")
		return nil
	}
	if err != nil {
		return err
	}
	iface, addresses, ok := strings.Cut(string(b), "\n")
	if !ok || !strings.HasPrefix(iface, "utun") {
		return errors.New("invalid TUN owner record")
	}
	for {
		device, err := net.InterfaceByName(iface)
		if err != nil {
			break
		}
		assigned, err := device.Addrs()
		if err != nil {
			return err
		}
		owned := false
		for _, a := range assigned {
			ip, _, _ := strings.Cut(a.String(), "/")
			owned = owned || containsString(strings.Fields(addresses), ip)
		}
		if !owned {
			break
		}
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(150 * time.Millisecond):
		}
	}
	return os.Remove(p.darwinOwnerFile())
}

func verifyDNS(ctx context.Context, probe string, fake netip.Prefix) bool {
	b, err := command(ctx, "/usr/bin/dscacheutil", "-q", "host", "-a", "name", probe)
	return err == nil && containsAddress(string(b), fake)
}
