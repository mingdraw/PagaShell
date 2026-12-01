package main

import (
	"context"
	"errors"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"testing"
	"time"

	"golang.org/x/net/dns/dnsmessage"
	"gvisor.dev/gvisor/pkg/buffer"
	"gvisor.dev/gvisor/pkg/tcpip"
	"gvisor.dev/gvisor/pkg/tcpip/adapters/gonet"
	"gvisor.dev/gvisor/pkg/tcpip/header"
	"gvisor.dev/gvisor/pkg/tcpip/link/channel"
	"gvisor.dev/gvisor/pkg/tcpip/network/ipv4"
	"gvisor.dev/gvisor/pkg/tcpip/stack"
	"gvisor.dev/gvisor/pkg/tcpip/transport/tcp"
)

type memoryLink struct{ *channel.Endpoint }

func (memoryLink) Name() string { return "memory" }
func (memoryLink) Type() string { return "memory" }

func TestFakeDNSAndTCPPacketsReachCONNECTWithOriginalName(t *testing.T) {
	requests := make(chan string, 1)
	proxy := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		requests <- r.Method + " " + r.Host
		w.WriteHeader(http.StatusBadGateway)
	}))
	defer proxy.Close()
	p := plan{
		ID: testID, Suffix: []string{"gateway.test"},
		Port:         proxy.Listener.Addr().(*net.TCPAddr).Port,
		ControlHosts: []string{"ssh.gateway.test"},
	}
	fallback := make(chan struct{}, 1)
	plane := newPacketPlane(p, addressSets[0], func(context.Context, string, netip.AddrPort) (net.Conn, error) {
		fallback <- struct{}{}
		return nil, errors.New("no direct exit expected")
	})
	defer plane.cancel()
	if got := plane.dns.answer(query(t, "ssh.gateway.test.", dnsmessage.TypeA), false); got != nil {
		t.Fatal("resolver synthesized the gateway's own address")
	}
	raw := plane.dns.answer(query(t, "git.gateway.test.", dnsmessage.TypeA), true)
	var reply dnsmessage.Message
	if err := reply.Unpack(raw); err != nil || len(reply.Answers) != 1 {
		t.Fatalf("invalid DNS reply: %v", err)
	}
	remote := reply.Answers[0].Body.(*dnsmessage.AResource).A
	v6 := plane.dns.answer(query(t, "git.gateway.test.", dnsmessage.TypeAAAA), true)
	if err := reply.Unpack(v6); err != nil || len(reply.Answers) != 1 {
		t.Fatalf("invalid AAAA reply: %v", err)
	}
	if name, _ := plane.dns.nameFor(netip.AddrFrom16(reply.Answers[0].Body.(*dnsmessage.AAAAResource).AAAA)); name != "git.gateway.test" {
		t.Fatalf("IPv6 synthetic address mapped to %q", name)
	}

	tun := memoryLink{channel.New(16, 1500, "")}
	userspace, err := plane.attach(tun)
	if err != nil {
		t.Fatal(err)
	}
	defer userspace.Close()
	app := stack.New(stack.Options{
		NetworkProtocols:   []stack.NetworkProtocolFactory{ipv4.NewProtocol},
		TransportProtocols: []stack.TransportProtocolFactory{tcp.NewProtocol},
	})
	defer app.Close()
	client := channel.New(16, 1500, "")
	const nic = 1
	if err := app.CreateNIC(nic, client); err != nil {
		t.Fatal(err)
	}
	if err := app.AddProtocolAddress(nic, tcpip.ProtocolAddress{
		Protocol: ipv4.ProtocolNumber, AddressWithPrefix: tcpip.AddressWithPrefix{
			Address: tcpip.AddrFrom4([4]byte{198, 19, 252, 1}), PrefixLen: 32,
		},
	}, stack.AddressProperties{}); err != nil {
		t.Fatal(err)
	}
	app.SetRouteTable([]tcpip.Route{{Destination: header.IPv4EmptySubnet, NIC: nic}})
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	pump := func(from, to *channel.Endpoint) {
		for {
			pkt := from.ReadContext(ctx)
			if pkt == nil {
				return
			}
			in := stack.NewPacketBuffer(stack.PacketBufferOptions{Payload: buffer.MakeWithView(pkt.ToView())})
			to.InjectInbound(ipv4.ProtocolNumber, in)
			in.DecRef()
			pkt.DecRef()
		}
	}
	go pump(client, tun.Endpoint)
	go pump(tun.Endpoint, client)
	conn, err := gonet.DialContextTCP(ctx, app, tcpip.FullAddress{NIC: nic, Addr: tcpip.AddrFrom4(remote), Port: 443}, ipv4.ProtocolNumber)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	select {
	case authority := <-requests:
		if authority != "CONNECT git.gateway.test:443" {
			t.Fatalf("unexpected authority %q", authority)
		}
	case <-ctx.Done():
		t.Fatal("packet did not reach the gateway")
	}
	_ = conn.SetReadDeadline(time.Now().Add(time.Second))
	if _, err := conn.Read(make([]byte, 1)); err == nil {
		t.Fatal("broken gateway reported success")
	}
	select {
	case <-fallback:
		t.Fatal("a matched connection tried the original network")
	default:
	}
}

func query(t *testing.T, host string, kind dnsmessage.Type) []byte {
	t.Helper()
	request := dnsmessage.Message{Questions: []dnsmessage.Question{
		{Name: dnsmessage.MustNewName(host), Type: kind, Class: dnsmessage.ClassINET},
	}}
	packet, err := request.Pack()
	if err != nil {
		t.Fatal(err)
	}
	return packet
}

func TestUnmatchedTrafficUsesOriginalExitAndMatchedUDPIsRejected(t *testing.T) {
	proxy := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method == http.MethodConnect && r.Header.Get(adapterRouteHeader) == "select" {
			w.Header().Set(adapterRouteHeader, "direct")
			w.WriteHeader(http.StatusConflict)
			return
		}
		w.WriteHeader(http.StatusBadGateway)
	}))
	defer proxy.Close()
	selected := make(chan netip.AddrPort, 1)
	p := plan{
		ID: testID, Port: proxy.Listener.Addr().(*net.TCPAddr).Port,
		Routes: []string{"10.110.167.11/32"},
	}
	plane := newPacketPlane(p, addressSets[0], func(_ context.Context, protocol string, dest netip.AddrPort) (net.Conn, error) {
		if protocol != "tcp" {
			return nil, errors.New("expected TCP")
		}
		selected <- dest
		local, outside := net.Pipe()
		go func() {
			defer outside.Close()
			_, _ = outside.Write([]byte("direct"))
		}()
		return local, nil
	})
	defer plane.cancel()
	client, in := net.Pipe()
	defer in.Close()
	defer client.Close()
	_ = client.SetDeadline(time.Now().Add(time.Second))
	want := netip.MustParseAddrPort("192.0.2.17:443")
	go plane.serve(in, want, true)
	body := make([]byte, 6)
	if _, err := io.ReadFull(client, body); err != nil || string(body) != "direct" {
		t.Fatalf("unmatched traffic was not relayed: %q %v", body, err)
	}
	if dest := <-selected; dest != want {
		t.Fatalf("unexpected original destination %v", dest)
	}

	// An explicitly matched UDP target may not use the same direct exit.
	called := false
	plane.direct = func(context.Context, string, netip.AddrPort) (net.Conn, error) {
		called = true
		return nil, errors.New("matched UDP escaped")
	}
	plane.serve(in, netip.MustParseAddrPort("10.110.167.11:443"), false)
	if called {
		t.Fatal("matched UDP fell back to the original route")
	}
}
