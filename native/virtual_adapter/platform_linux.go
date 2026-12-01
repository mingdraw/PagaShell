package main

import (
	"context"
	"encoding/json"
	"errors"
	"net"
	"net/netip"
	"os/exec"
	"strconv"
	"strings"
	"time"

	"golang.org/x/sys/unix"
)

func chooseInterface(id string) (string, error) {
	name := "pagatun" + id
	if _, err := net.InterfaceByName(name); err == nil {
		return "", errors.New("interface already exists")
	}
	return name, nil
}

func configureInterface(ctx context.Context, iface string, a addressSet) error {
	for _, cidr := range []string{a.link4, a.link6} {
		if _, err := linuxIP(ctx, "address", "add", cidr, "dev", iface); err != nil {
			return err
		}
	}
	_, err := linuxIP(ctx, "link", "set", "dev", iface, "up")
	return err
}

func recoverNetwork(ctx context.Context, p plan) error {
	// The nonpersistent TUN device and routes disappear when the helper stops.
	// systemd-resolved drops DNS settings attached to the removed link.
	name := "pagatun" + p.interfaceID()
	for {
		if _, err := net.InterfaceByName(name); err != nil {
			return nil
		}
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(200 * time.Millisecond):
		}
	}
}

func readRoutes(ctx context.Context) ([]hostRoute, error) {
	var routes []hostRoute
	for _, family := range []string{"-4", "-6"} {
		output, err := linuxIP(ctx, "-j", family, "route", "show", "table", "all")
		if err != nil {
			return nil, err
		}
		var rows []struct {
			Dst, Dev string
			Table    json.RawMessage
		}
		if err := json.Unmarshal(output, &rows); err != nil {
			return nil, err
		}
		for _, row := range rows {
			if row.Dst == "default" {
				if len(row.Table) != 0 && string(row.Table) != `"main"` &&
					!linuxTableMatches(row.Table, 254) {
					continue
				}
				block := "0.0.0.0/0"
				if family == "-6" {
					block = "::/0"
				}
				routes = append(routes, hostRoute{netip.MustParsePrefix(block), row.Dev})
				continue
			}
			if p, ok := routePrefix(row.Dst); ok {
				routes = append(routes, hostRoute{p, row.Dev})
			}
		}
	}
	return routes, nil
}

func linuxIP(ctx context.Context, args ...string) ([]byte, error) {
	var err error
	for _, name := range []string{"/usr/sbin/ip", "/sbin/ip", "/usr/bin/ip"} {
		var out []byte
		out, err = command(ctx, name, args...)
		if err == nil {
			return out, nil
		}
		var execErr *exec.ExitError
		if errors.As(err, &execErr) {
			return nil, err
		}
	}
	return nil, err
}

func linuxTableMatches(value json.RawMessage, table int) bool {
	number := strconv.Itoa(table)
	return string(value) == number || string(value) == strconv.Quote(number)
}

func configureRoutes(ctx context.Context, iface string, routes []string) (cleanup, error) {
	var added []string
	run := func(ctx context.Context, action, cidr string) error {
		family := "-4"
		if strings.Contains(cidr, ":") {
			family = "-6"
		}
		_, err := linuxIP(ctx, family, "route", action, cidr, "dev", iface, "table", "main")
		return err
	}
	undo := func(ctx context.Context) error {
		if _, err := net.InterfaceByName(iface); err != nil {
			return nil
		}
		current, err := readRoutes(ctx)
		if err != nil {
			return err
		}
		var result error
		for _, cidr := range added {
			for _, route := range current {
				if route.iface == iface && route.block.String() == cidr {
					result = errors.Join(result, run(ctx, "del", cidr))
					break
				}
			}
		}
		return result
	}
	for _, cidr := range routes {
		if err := run(ctx, "add", cidr); err != nil {
			return undo, err
		}
		added = append(added, cidr)
	}
	return undo, nil
}

func routeInterface(ctx context.Context, address string) (string, error) {
	out, err := linuxIP(ctx, "-j", "route", "get", address)
	if err != nil {
		return "", err
	}
	var rows []struct{ Dev string }
	if err := json.Unmarshal(out, &rows); err != nil || len(rows) != 1 || rows[0].Dev == "" {
		return "", errors.New("no route interface")
	}
	return rows[0].Dev, nil
}

func bindOriginalSocket(fd uintptr, iface *net.Interface, _ bool) error {
	return unix.SetsockoptString(int(fd), unix.SOL_SOCKET, unix.SO_BINDTODEVICE, iface.Name)
}

const resolved = "/usr/bin/resolvectl"

func checkDNS(ctx context.Context, p plan, probe string) error {
	output, err := command(ctx, resolved, "domain")
	if err != nil {
		return err
	}
	for _, line := range strings.Split(string(output), "\n") {
		_, domains, _ := strings.Cut(line, ":")
		for _, existing := range strings.Fields(domains) {
			if existing == "~." {
				continue // an existing catch-all remains the fallback
			}
			for _, wanted := range append([]string{probe}, p.Suffix...) {
				if dnsOverlap(strings.TrimPrefix(existing, "~"), wanted) {
					return errors.New("a resolver already handles the domain")
				}
			}
		}
	}
	return nil
}

func configureDNS(ctx context.Context, p plan, probe, iface, dns string) (cleanup, error) {
	undo := func(ctx context.Context) error {
		if _, err := net.InterfaceByName(iface); err != nil {
			return nil // resolved automatically drops settings for removed links
		}
		_, err := command(ctx, resolved, "revert", iface)
		return err
	}
	domains := []string{"domain", iface}
	for _, suffix := range p.resolverDomains(probe) {
		domains = append(domains, "~"+suffix)
	}
	for _, args := range [][]string{
		{"default-route", iface, "no"},
		{"dnsovertls", iface, "no"},
		{"dnssec", iface, "no"},
		domains, {"dns", iface, dns},
	} {
		if _, err := command(ctx, resolved, args...); err != nil {
			return undo, err
		}
	}
	return undo, nil
}

func verifyDNS(ctx context.Context, probe string, fake netip.Prefix) bool {
	// getent uses the same system resolver (NSS) as ordinary Linux applications.
	b, err := command(ctx, "/usr/bin/getent", "ahostsv4", probe)
	return err == nil && containsAddress(string(b), fake)
}
