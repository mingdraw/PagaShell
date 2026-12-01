package main

import (
	"net/netip"
	"testing"
)

const testID = "1234567890abcdef1234567890abcdef1234567890abcdef"

func TestCaptureRoutesPreserveVPNAndControl(t *testing.T) {
	p := plan{
		ID: testID, Port: 18080, Routes: []string{"10.110.167.11/32"},
		Suffix:     []string{"gateway.test"},
		ControlIPs: []string{"192.0.2.102", "2001:db8::102"},
	}
	old := []hostRoute{
		{netip.MustParsePrefix("0.0.0.0/0"), "primary"},
		{netip.MustParsePrefix("::/0"), "primary"},
		{netip.MustParsePrefix("10.0.0.0/8"), "vpn"},
		{netip.MustParsePrefix("198.19.0.0/16"), "vpn"},
	}
	selected, ok := chooseAddresses(p, old)
	if !ok || selected != addressSets[1] {
		t.Fatal("did not avoid occupied synthetic addresses")
	}
	routes, err := captureRoutes(p, selected, old)
	if err != nil {
		t.Fatal(err)
	}
	for _, tc := range []struct {
		address string
		want    bool
	}{
		{"192.0.2.103", true}, {"192.0.2.102", false}, {"2001:db8::103", true}, {"2001:db8::102", false},
		{"10.110.167.11", true}, {"10.110.167.12", false}, {"127.0.0.1", false},
		{"2001:db8:b::9", true}, {"8.9.10.11", true}, {"ff02::1", false},
	} {
		ip := netip.MustParseAddr(tc.address)
		original, newBits := -1, -1
		for _, route := range old {
			if route.block.Contains(ip) {
				original = max(original, route.block.Bits())
			}
		}
		for _, route := range prefixes(routes) {
			if route.Contains(ip) {
				newBits = max(newBits, route.Bits())
			}
		}
		if (newBits > original) != tc.want {
			t.Errorf("%s has capture /%d and original /%d, want captured: %v", ip, newBits, original, tc.want)
		}
	}
	if _, ok := chooseAddresses(p, append(old, hostRoute{netip.MustParsePrefix("10.110.167.11/32"), "vpn"})); ok {
		t.Fatal("chose to replace an existing host route")
	}
	if _, err := captureRoutes(p, selected, append(old, hostRoute{netip.MustParsePrefix("0.0.0.0/1"), "vpn"})); err == nil {
		t.Fatal("chose to compete with another split default")
	}
}

func TestPlanRejectsUnsupportedDNSAndRoutes(t *testing.T) {
	for _, tc := range []struct {
		name   string
		change func(*plan)
	}{
		{"missing owner", func(p *plan) { p.ID = "" }},
		{"exact DNS outside Windows", func(p *plan) { p.Exact = []string{"git.gateway.test"} }},
		{"mDNS", func(p *plan) { p.Suffix = []string{"company.local"} }},
		{"loopback", func(p *plan) { p.Routes = []string{"127.0.0.1/32"} }},
		{"default route rule", func(p *plan) { p.Routes = []string{"::/0"} }},
		{"unexpected control format", func(p *plan) { p.ControlIPs = []string{"https://gateway.test"} }},
	} {
		t.Run(tc.name, func(t *testing.T) {
			p := plan{ID: testID, Port: 18080, Suffix: []string{"gateway.test"}}
			tc.change(&p)
			if err := p.validate(false); err == nil {
				t.Fatal("unsafe control request accepted")
			}
		})
	}
}

func TestDefaultRouteProbeAvoidsASpecificVPNRoute(t *testing.T) {
	for _, values := range [][3]string{
		{sample4, "192.0.2.0/24", "0.0.0.0/0"},
		{sample6, "2001:db8::/32", "2000::/3"},
	} {
		sample := netip.MustParseAddr(values[0])
		vpn := netip.MustParsePrefix(values[1])
		family := netip.MustParsePrefix(values[2])
		probe := defaultRouteProbe(sample, family, []hostRoute{{vpn, "vpn"}})
		if !family.Contains(probe) || vpn.Contains(probe) {
			t.Fatalf("picked %s as the default route probe with VPN route %s", probe, vpn)
		}
	}
}
