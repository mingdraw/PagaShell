package main

import (
	"context"
	"encoding/binary"
	"io"
	"net"
	"net/netip"
	"slices"
	"strings"
	"sync"
	"time"

	"golang.org/x/net/dns/dnsmessage"
)

type splitDNS struct {
	plan         plan
	server       netip.Addr
	fake4, fake6 netip.Prefix
	mu           sync.Mutex
	names        []string
	index        map[string]uint32
}

func newSplitDNS(p plan, a addressSet) *splitDNS {
	return &splitDNS{
		plan: p, server: netip.MustParseAddr(a.dns),
		fake4: netip.MustParsePrefix(a.fake4), fake6: netip.MustParsePrefix(a.fake6),
		names: []string{""}, index: map[string]uint32{},
	}
}

func (d *splitDNS) inFakeRange(ip netip.Addr) bool {
	return d.fake4.Contains(ip) || d.fake6.Contains(ip)
}

func (d *splitDNS) nameFor(ip netip.Addr) (string, bool) {
	if !d.inFakeRange(ip) {
		return "", false
	}
	raw := ip.AsSlice()
	if ip.Is6() && binary.BigEndian.Uint32(raw[8:12]) != 0 {
		return "", true
	}
	index := binary.BigEndian.Uint32(raw[len(raw)-4:])
	if ip.Is4() {
		index &= uint32((1 << (32 - d.fake4.Bits())) - 1)
	}
	d.mu.Lock()
	defer d.mu.Unlock()
	if index >= uint32(len(d.names)) {
		return "", true
	}
	return d.names[index], true
}

func (d *splitDNS) address(name string, six bool) netip.Addr {
	d.mu.Lock()
	defer d.mu.Unlock()
	index, ok := d.index[name]
	if !ok {
		// Never reuse a synthetic address within a lease: an application can
		// keep an older DNS answer after its TTL has expired.
		if len(d.names) >= (1<<(32-d.fake4.Bits()))-1 {
			return netip.Addr{}
		}
		index = uint32(len(d.names))
		d.names = append(d.names, name)
		d.index[name] = index
	}
	if six {
		raw := d.fake6.Addr().As16()
		binary.BigEndian.PutUint32(raw[12:], index)
		return netip.AddrFrom16(raw)
	}
	raw := d.fake4.Addr().As4()
	binary.BigEndian.PutUint32(raw[:], binary.BigEndian.Uint32(raw[:])+index)
	return netip.AddrFrom4(raw)
}

// A nil reply means this is an ordinary DNS request for the selected original
// resolver. Domain matches never require that resolver to know the private name.
func (d *splitDNS) answer(packet []byte, synthetic bool) []byte {
	var request dnsmessage.Message
	if request.Unpack(packet) != nil || request.Response || len(request.Questions) != 1 {
		return nil
	}
	return d.answerQuery(request, synthetic)
}

func (d *splitDNS) answerQuery(request dnsmessage.Message, synthetic bool) []byte {
	q := request.Questions[0]
	host := strings.TrimSuffix(strings.ToLower(q.Name.String()), ".")
	control := slices.ContainsFunc(d.plan.ControlHosts, func(value string) bool {
		return strings.EqualFold(strings.TrimSuffix(value, "."), host)
	})
	matched := !control && (host == d.plan.probeDomain() || d.plan.matchesName(host))
	if !synthetic && !matched {
		return nil
	}
	reply := dnsmessage.Message{
		Header: dnsmessage.Header{ID: request.ID, Response: true, RecursionAvailable: true,
			RecursionDesired: request.RecursionDesired, OpCode: request.OpCode},
		Questions: request.Questions,
	}
	switch {
	case !matched || !domainPattern.MatchString(host) || len(host) > 253 ||
		q.Class != dnsmessage.ClassINET || request.OpCode != 0:
		reply.RCode = dnsmessage.RCodeRefused
	case q.Type == dnsmessage.TypeA || q.Type == dnsmessage.TypeAAAA:
		ip := d.address(host, q.Type == dnsmessage.TypeAAAA)
		if !ip.IsValid() {
			reply.RCode = dnsmessage.RCodeServerFailure
			break
		}
		a := dnsmessage.Resource{Header: dnsmessage.ResourceHeader{Name: q.Name, Type: q.Type, Class: q.Class, TTL: 5}}
		if ip.Is4() {
			a.Body = &dnsmessage.AResource{A: ip.As4()}
		} else {
			a.Body = &dnsmessage.AAAAResource{AAAA: ip.As16()}
		}
		reply.Answers = []dnsmessage.Resource{a}
	}
	result, _ := reply.Pack()
	return result
}

func (p *packetPlane) serveDNS(client net.Conn, target netip.AddrPort, tcp bool) {
	synthetic := target.Addr() == p.dns.server
	for {
		_ = client.SetDeadline(time.Now().Add(12 * time.Second))
		var data []byte
		var err error
		if tcp {
			data, err = readFrame(client, 65535)
		} else {
			buf := make([]byte, maxUDP)
			var n int
			n, err = client.Read(buf)
			data = buf[:n]
		}
		if err != nil {
			return
		}
		var request dnsmessage.Message
		if request.Unpack(data) != nil || request.Response || len(request.Questions) != 1 {
			return // port 53 is reserved for well-formed DNS in the adapter
		}
		answer := p.dns.answerQuery(request, synthetic)
		if answer == nil && !synthetic {
			answer = p.relayDNS(target, data, tcp)
		}
		if answer == nil {
			return
		}
		if tcp {
			err = writeFrame(client, answer)
		} else {
			_, err = client.Write(answer)
		}
		if err != nil {
			return
		}
	}
}

func (p *packetPlane) relayDNS(target netip.AddrPort, data []byte, tcp bool) []byte {
	ctx, cancel := context.WithTimeout(p.ctx, 5*time.Second)
	defer cancel()
	network := "udp"
	if tcp {
		network = "tcp"
	}
	var conn net.Conn
	var err error
	matched := slices.ContainsFunc(p.rules, func(rule netip.Prefix) bool { return rule.Contains(target.Addr()) })
	switch {
	case !matched:
		conn, err = p.direct(ctx, network, target)
	case tcp:
		conn, err = openCONNECT(ctx, p.plan.Port, target.String(), false)
	default:
		return nil
	}
	if err != nil {
		return nil
	}
	defer conn.Close()
	stop := context.AfterFunc(ctx, func() { _ = conn.Close() })
	defer stop()
	if tcp {
		if writeFrame(conn, data) != nil {
			return nil
		}
		reply, _ := readFrame(conn, 65535)
		return reply
	}
	if _, err := conn.Write(data); err != nil {
		return nil
	}
	reply := make([]byte, maxUDP)
	n, err := conn.Read(reply)
	if err != nil {
		return nil
	}
	return reply[:n]
}

func readFrame(conn io.Reader, max int) ([]byte, error) {
	var raw [2]byte
	if _, err := io.ReadFull(conn, raw[:]); err != nil {
		return nil, err
	}
	n := int(binary.BigEndian.Uint16(raw[:]))
	if n > max {
		return nil, io.ErrShortBuffer
	}
	buffer := make([]byte, n)
	_, err := io.ReadFull(conn, buffer)
	return buffer, err
}

func writeFrame(conn io.Writer, data []byte) error {
	if len(data) > 65535 {
		return io.ErrShortBuffer
	}
	frame := make([]byte, 2+len(data))
	binary.BigEndian.PutUint16(frame, uint16(len(data)))
	copy(frame[2:], data)
	n, err := conn.Write(frame)
	if n != len(frame) && err == nil {
		return io.ErrShortWrite
	}
	return err
}
