package main

import (
	"errors"
	"net/netip"
	"regexp"
	"slices"
	"strconv"
	"strings"
)

type plan struct {
	Token        string
	ID           string
	Restore      bool
	Port         int
	Global       bool
	Exact        []string
	Suffix       []string
	Routes       []string
	ControlIPs   []string
	ControlHosts []string
}

var tokenPattern = regexp.MustCompile(`^[a-f0-9]{48}$`)
var domainPattern = regexp.MustCompile(`^[a-z0-9_-]+(\.[a-z0-9_-]+)*$`)
var reserved = prefixes([]string{
	"0.0.0.0/8", "127.0.0.0/8", "169.254.0.0/16", "224.0.0.0/3",
	"::/127", "::ffff:0:0/96", "fe80::/10", "ff00::/8",
})

func (p *plan) validate(exactDNS bool) error {
	count := len(p.Exact) + len(p.Suffix) + len(p.Routes)
	if !tokenPattern.MatchString(p.ID) || p.Port < 1 || p.Port > 65535 ||
		count > 256 || (!exactDNS && len(p.Exact) != 0) ||
		len(p.ControlIPs) > 64 || len(p.ControlHosts) > 64 {
		return errors.New("invalid TUN options")
	}
	for _, value := range p.ControlIPs {
		if ip, err := netip.ParseAddr(value); err != nil || ip.Zone() != "" ||
			ip.IsUnspecified() || ip.IsMulticast() {
			return errors.New("invalid control address")
		}
	}
	for _, names := range [][]string{p.Exact, p.Suffix} {
		for _, name := range names {
			if len(name) > 253 || !strings.Contains(name, ".") || !domainPattern.MatchString(name) ||
				strings.HasSuffix(name, ".invalid") ||
				dnsOverlap(name, "localhost") ||
				dnsOverlap(name, "local") ||
				dnsOverlap(name, "in-addr.arpa") ||
				dnsOverlap(name, "ip6.arpa") {
				return errors.New("invalid DNS namespace")
			}
			for _, label := range strings.Split(name, ".") {
				if len(label) > 63 {
					return errors.New("invalid DNS label")
				}
			}
		}
	}
	for i, s := range p.Routes {
		cidr, err := netip.ParsePrefix(s)
		if err != nil || cidr.Bits() == 0 {
			return errors.New("invalid TUN route")
		}
		for _, block := range reserved {
			if cidr.Overlaps(block) {
				return errors.New("reserved TUN route")
			}
		}
		p.Routes[i] = cidr.Masked().String()
	}
	return nil
}

func (p plan) hasDNS() bool { return len(p.Exact)+len(p.Suffix) != 0 }

func (p plan) matchesName(name string) bool {
	if p.Global || slices.Contains(p.Exact, name) {
		return true
	}
	for _, suffix := range p.Suffix {
		if name == suffix || strings.HasSuffix(name, "."+suffix) {
			return true
		}
	}
	return false
}

func (p plan) probeDomain() string {
	label := "ps-" + p.ID[:12]
	if len(p.Suffix) > 0 && len(p.Suffix[0])+len(label)+1 <= 253 {
		return label + "." + p.Suffix[0]
	}
	return label + ".pagashell.example"
}

func (p plan) interfaceID() string { return p.ID[:8] }

func (p plan) darwinOwnerFile() string { return "/var/run/pagashell-tun-" + p.ID + ".owner" }

func (p plan) resolverDomains(probe string) []string {
	for _, domain := range p.Suffix {
		if probe == domain || strings.HasSuffix(probe, "."+domain) {
			return p.Suffix
		}
	}
	return append([]string{probe}, p.Suffix...)
}

type hostRoute struct {
	block netip.Prefix
	iface string
}

type addressSet struct {
	link4, link6, dns, fake4, fake6 string
}

var addressSets = []addressSet{
	{"198.19.252.1/30", "fdac:198:19:ffff::1/126", "198.19.252.2", "198.19.0.0/17", "fdac:198:19:e000::/64"},
	{"198.18.252.1/30", "fdac:198:18:ffff::1/126", "198.18.252.2", "198.18.0.0/17", "fdac:198:18:e000::/64"},
}

func prefixes(values []string) []netip.Prefix {
	result := make([]netip.Prefix, 0, len(values))
	for _, s := range values {
		result = append(result, netip.MustParsePrefix(s).Masked())
	}
	return result
}

func chooseAddresses(p plan, current []hostRoute) (addressSet, bool) {
	wants := prefixes(p.Routes)
	for _, want := range wants {
		for _, existing := range current {
			// A longer existing route would bypass the gateway for part of a
			// rule. Never replace a route of identical specificity either.
			if existing.block.Bits() >= want.Bits() && want.Overlaps(existing.block) {
				return addressSet{}, false
			}
		}
	}
	for _, candidate := range addressSets {
		synthetic := []string{candidate.link4, candidate.link6}
		synthetic = append(synthetic, candidate.fake4, candidate.fake6)
		conflict := false
		for _, block := range prefixes(synthetic) {
			for _, existing := range current {
				if existing.block.Bits() != 0 && block.Overlaps(existing.block) {
					conflict = true
				}
			}
			for _, want := range wants {
				if block.Overlaps(want) {
					conflict = true
				}
			}
		}
		if !conflict {
			return candidate, true
		}
	}
	return addressSet{}, false
}

type object = map[string]any

// Install default coverage without replacing any existing on-link or VPN route.
// Control addresses are holes in the coverage, so their original route remains
// usable even after a forced stop; no persistent bypass route is necessary.
func captureRoutes(p plan, a addressSet, current []hostRoute) ([]string, error) {
	explicit := prefixes(append(append([]string{}, p.Routes...), a.dns+"/32", a.fake4, a.fake6))
	excluded := append([]netip.Prefix{}, reserved...)
	excluded = append(excluded, prefixes([]string{a.link4, a.link6})...)
	var protected []netip.Prefix
	for _, route := range current {
		if route.block.Bits() == 1 {
			return nil, errors.New("an existing tunnel owns a split default route")
		}
		if route.block.Bits() > 1 {
			protected = append(protected, route.block)
		}
	}
	var controls []netip.Prefix
	for _, raw := range p.ControlIPs {
		ip := netip.MustParseAddr(raw).Unmap()
		block := netip.PrefixFrom(ip, ip.BitLen())
		controls = append(controls, block)
		covered := false
		for _, original := range protected {
			covered = covered || original.Contains(ip)
		}
		if !covered {
			excluded = append(excluded, block)
		}
	}
	result := map[netip.Prefix]bool{}
	var visit func(netip.Prefix)
	visit = func(block netip.Prefix) {
		for _, original := range protected {
			if original.Bits() <= block.Bits() && original.Contains(block.Addr()) {
				return
			}
		}
		for _, hole := range excluded {
			if !block.Overlaps(hole) {
				continue
			}
			if hole.Bits() <= block.Bits() {
				return
			}
			left, right := splitPrefix(block)
			visit(left)
			visit(right)
			return
		}
		result[block] = true
	}
	for _, root := range prefixes([]string{"0.0.0.0/1", "128.0.0.0/1", "::/1", "8000::/1"}) {
		visit(root)
	}
	for _, block := range explicit {
		for _, control := range controls {
			if block.Overlaps(control) {
				return nil, errors.New("rule captures a control address")
			}
		}
		result[block] = true
	}
	if len(result) > 512 {
		return nil, errors.New("too many route exceptions")
	}
	var routes []string
	for route := range result {
		routes = append(routes, route.String())
	}
	slices.Sort(routes)
	return routes, nil
}

func splitPrefix(block netip.Prefix) (netip.Prefix, netip.Prefix) {
	ip, n := block.Addr(), block.Bits()
	raw := ip.AsSlice()
	raw[n/8] |= 1 << (7 - n%8)
	other, _ := netip.AddrFromSlice(raw)
	return netip.PrefixFrom(ip, n+1), netip.PrefixFrom(other, n+1)
}

func containsString(values []string, value string) bool {
	for _, item := range values {
		if item == value {
			return true
		}
	}
	return false
}

func dnsOverlap(a, b string) bool {
	a = strings.Trim(strings.ToLower(a), ".")
	b = strings.Trim(strings.ToLower(b), ".")
	return a == "" || b == "" || a == b ||
		strings.HasSuffix(a, "."+b) || strings.HasSuffix(b, "."+a)
}

// BSD netstat can abbreviate IPv4 routes (e.g. 10/8) and append an IPv6 zone.
func routePrefix(raw string) (netip.Prefix, bool) {
	addr, bits, hasBits := strings.Cut(raw, "/")
	addr, _, _ = strings.Cut(addr, "%")
	if !strings.Contains(addr, ":") && addr != "" {
		parts := strings.Split(addr, ".")
		if !hasBits {
			bits = strconv.Itoa(len(parts) * 8)
			hasBits = true
		}
		for len(parts) < 4 {
			parts = append(parts, "0")
		}
		addr = strings.Join(parts, ".")
	}
	if hasBits {
		p, err := netip.ParsePrefix(addr + "/" + bits)
		return p.Masked(), err == nil
	}
	host, err := netip.ParseAddr(addr)
	return netip.PrefixFrom(host, host.BitLen()), err == nil
}

func routeSamples(routes []string) []string {
	samples := make([]string, 0, len(routes))
	for _, route := range prefixes(routes) {
		address := route.Addr()
		if route.Bits() < address.BitLen() {
			address = address.Next()
		}
		samples = append(samples, address.String())
	}
	return samples
}
