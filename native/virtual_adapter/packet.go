package main

import (
	"bufio"
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/netip"
	"strconv"
	"sync"
	"time"

	"github.com/xjasonlyu/tun2socks/v2/core"
	"github.com/xjasonlyu/tun2socks/v2/core/adapter"
	"github.com/xjasonlyu/tun2socks/v2/core/device"
	"gvisor.dev/gvisor/pkg/tcpip/stack"
)

type protectedDial func(context.Context, string, netip.AddrPort) (net.Conn, error)

const (
	adapterRouteHeader = "X-PagaShell-Adapter-Route"
	maxUDP             = 65507
)

var errUseOriginalNetwork = errors.New("use the original network")

type leaseDevice struct {
	device.Device
	once sync.Once
}

func (d *leaseDevice) Close() { d.once.Do(d.Device.Close) }

type packetPlane struct {
	ctx    context.Context
	cancel context.CancelFunc
	plan   plan
	dns    *splitDNS
	direct protectedDial
	rules  []netip.Prefix
	slots  chan struct{}
}

func newPacketPlane(p plan, a addressSet, direct protectedDial) *packetPlane {
	ctx, cancel := context.WithCancel(context.Background())
	return &packetPlane{
		ctx: ctx, cancel: cancel, plan: p, dns: newSplitDNS(p, a), direct: direct,
		rules: prefixes(p.Routes), slots: make(chan struct{}, 512),
	}
}

// Never answer echo requests pretending to be a remote host.
func (*packetPlane) HandlePacket(p adapter.Packet) bool {
	p.Buffer().DecRef()
	return true
}

func (p *packetPlane) attach(link device.Device) (*stack.Stack, error) {
	return core.CreateStack(&core.Config{LinkEndpoint: link, TransportHandler: p, ICMPHandler: p})
}

func (p *packetPlane) HandleTCP(c adapter.TCPConn) {
	p.enqueue(c, c.ID(), true)
}

func (p *packetPlane) HandleUDP(c adapter.UDPConn) {
	p.enqueue(c, c.ID(), false)
}

func (p *packetPlane) enqueue(c net.Conn, id stack.TransportEndpointID, tcp bool) {
	select {
	case <-p.ctx.Done():
		_ = c.Close()
	case p.slots <- struct{}{}:
		go func() {
			defer func() { <-p.slots }()
			defer c.Close()
			cancel := context.AfterFunc(p.ctx, func() { _ = c.Close() })
			defer cancel()
			ip, ok := netip.AddrFromSlice(id.LocalAddress.AsSlice())
			if !ok {
				return
			}
			p.serve(c, netip.AddrPortFrom(ip.Unmap(), id.LocalPort), tcp)
		}()
	default:
		_ = c.Close()
	}
}

func (p *packetPlane) serve(c net.Conn, target netip.AddrPort, tcp bool) {
	if target.Port() == 53 && !p.dns.inFakeRange(target.Addr()) {
		p.serveDNS(c, target, tcp)
		return
	}
	name, fake := p.dns.nameFor(target.Addr())
	if fake && name == "" {
		return
	} // expired or unowned synthetic address
	match := p.plan.Global || fake
	for _, rule := range p.rules {
		match = match || rule.Contains(target.Addr())
	}
	ctx, cancel := context.WithTimeout(p.ctx, 9*time.Second)
	defer cancel()
	var out net.Conn
	var err error
	authority := target.String()
	if name != "" {
		authority = net.JoinHostPort(name, strconv.Itoa(int(target.Port())))
	}
	switch {
	case tcp:
		out, err = openCONNECT(ctx, p.plan.Port, authority, !match)
		if errors.Is(err, errUseOriginalNetwork) {
			out, err = p.direct(ctx, "tcp", target)
		}
	case match:
		return
	default:
		out, err = p.direct(ctx, "udp", target)
	}
	if err != nil {
		return
	}
	defer out.Close()
	stop := context.AfterFunc(p.ctx, func() { _ = out.Close() })
	defer stop()
	if tcp {
		bridgeTCP(c, out)
	} else {
		bridgeDatagrams(c, out)
	}
}

type bufferedConn struct {
	net.Conn
	reader *bufio.Reader
}

func (c *bufferedConn) Read(dst []byte) (int, error) { return c.reader.Read(dst) }
func (c *bufferedConn) CloseWrite() error {
	if socket, ok := c.Conn.(interface{ CloseWrite() error }); ok {
		return socket.CloseWrite()
	}
	return c.Close()
}

func openCONNECT(ctx context.Context, port int, authority string, selectRoute bool) (net.Conn, error) {
	dial := net.Dialer{}
	conn, err := dial.DialContext(ctx, "tcp4", "127.0.0.1:"+strconv.Itoa(port))
	if err != nil {
		return nil, err
	}
	ok := false
	defer func() {
		if !ok {
			_ = conn.Close()
		}
	}()
	if deadline, set := ctx.Deadline(); set {
		_ = conn.SetDeadline(deadline)
	}
	extra := ""
	if selectRoute {
		extra = adapterRouteHeader + ": select\r\n"
	}
	if _, err := fmt.Fprintf(conn, "CONNECT %s HTTP/1.1\r\nHost: %s\r\n%s\r\n", authority, authority, extra); err != nil {
		return nil, err
	}
	reader := bufio.NewReader(conn)
	reply, err := http.ReadResponse(reader, &http.Request{Method: http.MethodConnect})
	if err != nil {
		return nil, err
	}
	if selectRoute && reply.StatusCode == http.StatusConflict && reply.Header.Get(adapterRouteHeader) == "direct" {
		return nil, errUseOriginalNetwork
	}
	if reply.StatusCode != http.StatusOK {
		return nil, errors.New("gateway rejected CONNECT")
	}
	_ = conn.SetDeadline(time.Time{})
	ok = true
	return &bufferedConn{conn, reader}, nil
}

func bridgeTCP(left, right net.Conn) {
	var done sync.WaitGroup
	copyTo := func(dst, src net.Conn) {
		defer done.Done()
		_, err := io.Copy(dst, src)
		if half, ok := dst.(interface{ CloseWrite() error }); ok && err == nil {
			_ = half.CloseWrite()
		} else {
			_ = dst.Close()
			_ = src.Close()
		}
	}
	done.Add(2)
	go copyTo(left, right)
	copyTo(right, left)
	done.Wait()
}

func bridgeDatagrams(left, right net.Conn) {
	var done sync.WaitGroup
	copyTo := func(dst, src net.Conn) {
		defer done.Done()
		defer dst.Close()
		defer src.Close()
		buf := make([]byte, maxUDP)
		for {
			_ = src.SetReadDeadline(time.Now().Add(90 * time.Second))
			n, err := src.Read(buf)
			if err != nil {
				return
			}
			_ = dst.SetWriteDeadline(time.Now().Add(10 * time.Second))
			if _, err := dst.Write(buf[:n]); err != nil {
				return
			}
		}
	}
	done.Add(2)
	go copyTo(left, right)
	copyTo(right, left)
	done.Wait()
}
