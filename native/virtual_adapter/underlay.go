package main

import (
	"context"
	"errors"
	"net"
	"net/netip"
	"strings"
	"syscall"
	"time"
)

// The addresses are only used for kernel route lookups. No packets are sent.
const sample4 = "192.0.2.19"
const sample6 = "2001:db8:dead::19"

func originalDialer(ctx context.Context, routes []hostRoute) (protectedDial, error) {
	find := func(sample string, family netip.Prefix) *net.Interface {
		probe := defaultRouteProbe(netip.MustParseAddr(sample), family, routes)
		if !probe.IsValid() {
			return nil
		}
		name, err := routeInterface(ctx, probe.String())
		if err != nil {
			return nil
		}
		link, err := net.InterfaceByName(name)
		if err != nil || link.Flags&net.FlagUp == 0 || link.Flags&net.FlagLoopback != 0 {
			return nil
		}
		return link
	}
	v4 := find(sample4, netip.MustParsePrefix("0.0.0.0/0"))
	v6 := find(sample6, netip.MustParsePrefix("2000::/3"))
	if v4 == nil && v6 == nil {
		return nil, errors.New("no original route")
	}
	return func(ctx context.Context, network string, dst netip.AddrPort) (net.Conn, error) {
		link, family := v4, "4"
		if dst.Addr().Is6() {
			link, family = v6, "6"
		}
		if link == nil {
			return nil, errors.New("no original route for this address family")
		}
		// An interface that went away or was replaced cannot be a safe bypass.
		current, err := net.InterfaceByIndex(link.Index)
		if err != nil || current.Name != link.Name || current.Flags&net.FlagUp == 0 {
			return nil, errors.New("the original route interface changed")
		}
		dial := net.Dialer{Timeout: 8 * time.Second, Control: func(_, _ string, socket syscall.RawConn) error {
			var bindErr error
			if err := socket.Control(func(fd uintptr) {
				bindErr = bindOriginalSocket(fd, link, dst.Addr().Is6())
			}); err != nil {
				return err
			}
			return bindErr
		}}
		return dial.DialContext(ctx, network+family, dst.String())
	}, nil
}

func defaultRouteProbe(sample netip.Addr, family netip.Prefix, routes []hostRoute) netip.Addr {
	// A VPN can own a route to the usual probe address. Choose an address
	// outside all more-specific routes so we measure the default interface.
	excluded := append([]netip.Prefix(nil), reserved...)
	for _, route := range routes {
		if route.block.Bits() > 0 {
			excluded = append(excluded, route.block)
		}
	}
	preferred := true
	for _, block := range excluded {
		preferred = preferred && !block.Contains(sample)
	}
	if preferred {
		return sample
	}
	var find func(netip.Prefix) netip.Addr
	find = func(block netip.Prefix) netip.Addr {
		for _, excludedBlock := range excluded {
			if !block.Overlaps(excludedBlock) {
				continue
			}
			if excludedBlock.Bits() <= block.Bits() {
				return netip.Addr{}
			}
			left, right := splitPrefix(block)
			if ip := find(left); ip.IsValid() {
				return ip
			}
			return find(right)
		}
		return block.Addr()
	}
	return find(family)
}

func originalControlRoutes(ctx context.Context, controls []string) (map[string]string, error) {
	var routed []string
	for _, addr := range controls {
		if !netip.MustParseAddr(addr).IsLoopback() {
			routed = append(routed, addr)
		}
	}
	return routeInterfaces(ctx, routed)
}

func verifyRouteSelection(ctx context.Context, iface string, routes, controls []string, original map[string]string) error {
	addresses := append(append([]string{}, routes...), controls...)
	found, err := routeInterfaces(ctx, addresses)
	if err != nil {
		return err
	}
	for _, addr := range routes {
		if !strings.EqualFold(found[addr], iface) {
			return errors.New("capture route not selected")
		}
	}
	for _, addr := range controls {
		if netip.MustParseAddr(addr).IsLoopback() {
			continue
		}
		if strings.EqualFold(found[addr], iface) ||
			(original[addr] != "" && !strings.EqualFold(original[addr], found[addr])) {
			return errors.New("the original control route changed")
		}
	}
	return ctx.Err()
}
