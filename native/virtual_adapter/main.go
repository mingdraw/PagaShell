package main

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"net/netip"
	"os"
	"os/exec"
	"os/signal"
	"runtime"
	"strconv"
	"strings"
	"time"

	"github.com/xjasonlyu/tun2socks/v2/core/device/tun"
)

type cleanup func(context.Context) error

func main() {
	switch {
	case len(os.Args) == 2 && os.Args[1] == "installation-status":
		status, err := inspectInstallation()
		if err != nil {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(1)
		}
		if err := json.NewEncoder(os.Stdout).Encode(status); err != nil {
			os.Exit(1)
		}
		return
	case len(os.Args) == 2 && (os.Args[1] == "install" || os.Args[1] == "uninstall"):
		if err := changeInstallation(os.Args[1]); err != nil {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(1)
		}
		return
	case len(os.Args) == 2 && os.Args[1] == "probe-installation":
		if err := probeInstallation(); err != nil {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(1)
		}
		return
	}
	if err := run(os.Args[1:]); err != nil {
		os.Exit(1)
	}
}

func run(args []string) error {
	if len(args) != 3 || !tokenPattern.MatchString(args[1]) || !tokenPattern.MatchString(args[2]) {
		return errors.New("invalid launch parameters")
	}
	port, err := strconv.Atoi(args[0])
	if err != nil || port < 1 || port > 65535 {
		return errors.New("invalid control port")
	}
	conn, err := net.DialTimeout("tcp4", "127.0.0.1:"+args[0], 5*time.Second)
	if err != nil {
		return err
	}
	defer conn.Close()
	send := func(line string) {
		_ = conn.SetWriteDeadline(time.Now().Add(2 * time.Second))
		_, _ = fmt.Fprintln(conn, line)
	}
	send(args[1])
	_ = conn.SetReadDeadline(time.Now().Add(8 * time.Second))
	reader := bufio.NewScanner(conn)
	reader.Buffer(make([]byte, 4096), 1<<20)
	var p plan
	if !reader.Scan() || json.Unmarshal(reader.Bytes(), &p) != nil ||
		p.Token != args[2] || p.validate(runtime.GOOS == "windows") != nil {
		send("rejected")
		return errors.New("invalid control request")
	}
	_ = conn.SetReadDeadline(time.Time{})
	signalCtx, stopSignals := signal.NotifyContext(context.Background(), exitSignals()...)
	defer stopSignals()
	ctx, cancel := context.WithCancel(signalCtx)
	defer cancel()
	disconnected := make(chan struct{})
	stop := make(chan struct{}, 1)
	go func() {
		defer close(disconnected)
		defer cancel()
		for reader.Scan() {
			if reader.Text() == "stop" {
				select {
				case stop <- struct{}{}:
				default:
				}
				cancel()
			}
		}
	}()

	var undoDNS cleanup
	var undoRoutes cleanup
	var closeDevice func()
	var unlock func()
	var darwinOwnerFile string
	rollback := func() error {
		ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		defer cancel()
		if undoDNS != nil {
			if err := undoDNS(ctx); err != nil {
				return err
			}
			undoDNS = nil
		}
		if undoRoutes != nil {
			if err := undoRoutes(ctx); err != nil {
				return err
			}
			undoRoutes = nil
		}
		if closeDevice != nil {
			closeDevice()
			closeDevice = nil
		}
		if darwinOwnerFile != "" {
			if err := os.Remove(darwinOwnerFile); err != nil && !os.IsNotExist(err) {
				return err
			}
			darwinOwnerFile = ""
		}
		return nil
	}
	defer func() {
		if unlock != nil {
			unlock()
		}
	}()
	finish := func() {
		// Consume the stop command that triggered this attempt. A later
		// command explicitly retries if the platform could not undo DNS.
		select {
		case <-stop:
		default:
		}
		for {
			if rollback() == nil {
				send("stopped")
				return
			}
			send("restore-failed")
			select {
			case <-stop:
			case <-disconnected:
				_ = rollback()
				return
			case <-signalCtx.Done():
				_ = rollback()
				return
			}
		}
	}
	startup, bound := context.WithTimeout(ctx, 55*time.Second)
	defer bound()
	start := func() string {
		if startup.Err() != nil {
			return "failed"
		}
		var err error
		unlock, err = lockForPlan(startup, p.Restore)
		if err != nil {
			return "conflict"
		}
		if p.Restore {
			if err := recoverNetwork(startup, p); err != nil {
				return "restore-failed"
			}
			return "stopped"
		}
		current, err := readRoutes(startup)
		if err != nil {
			return "failed"
		}
		addresses, ok := chooseAddresses(p, current)
		if !ok {
			return "conflict"
		}
		routes, err := captureRoutes(p, addresses, current)
		if err != nil {
			return "conflict"
		}
		direct, err := originalDialer(startup, current)
		if err != nil {
			return "conflict"
		}
		controlRoutes, err := originalControlRoutes(startup, p.ControlIPs)
		if err != nil {
			return "conflict"
		}
		iface, err := chooseInterface(p.interfaceID())
		if err != nil {
			return "failed"
		}
		probe := p.probeDomain()
		if p.hasDNS() {
			if err := checkDNS(startup, p, probe); err != nil {
				return "conflict"
			}
		}
		if runtime.GOOS == "darwin" {
			darwinOwnerFile, err = writeDarwinOwner(p, addresses, iface)
			if err != nil {
				return "failed"
			}
		}
		unlockDriver, err := verifyDriver()
		if err != nil {
			return "driver"
		}
		opened, err := tun.Open(iface, 1500)
		unlockDriver()
		if err != nil {
			return "driver"
		}
		link := &leaseDevice{Device: opened}
		closeDevice = link.Close
		if !strings.EqualFold(link.Name(), iface) ||
			configureInterface(startup, iface, addresses) != nil ||
			waitForInterface(startup, addresses, iface) != nil {
			return "failed"
		}
		plane := newPacketPlane(p, addresses, direct)
		stack, err := plane.attach(link)
		if err != nil {
			plane.cancel()
			return "failed"
		}
		closeDevice = func() {
			plane.cancel()
			stack.Close()
			link.Close()
			stack.Wait()
		}
		undoRoutes, err = configureRoutes(startup, iface, routes)
		if err != nil {
			return "conflict"
		}
		if err := waitForRoutes(startup, iface, routes, p, addresses, current, controlRoutes); err != nil {
			return "failed"
		}
		if p.hasDNS() {
			undoDNS, err = configureDNS(startup, p, probe, iface, addresses.dns)
			if err != nil || !waitForDNS(startup, probe, netip.MustParsePrefix(addresses.fake4)) {
				return "dns"
			}
		}
		return "ready"
	}
	result := start()
	bound()
	send(result)
	if p.Restore {
		return nil
	}
	if result == "ready" {
		<-ctx.Done()
	}
	finish()
	return nil
}

func writeDarwinOwner(p plan, addresses addressSet, iface string) (string, error) {
	target := p.darwinOwnerFile()
	draft := target + ".pending"
	owner, err := os.OpenFile(draft, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0600)
	if err != nil {
		return "", err
	}
	defer os.Remove(draft)
	link4, _, _ := strings.Cut(addresses.link4, "/")
	link6, _, _ := strings.Cut(addresses.link6, "/")
	_, err = fmt.Fprintf(owner, "%s\n%s %s", iface, link4, link6)
	if err := errors.Join(err, owner.Close()); err != nil {
		return "", err
	}
	if err := os.Rename(draft, target); err != nil {
		return "", err
	}
	return target, nil
}

func lockForPlan(ctx context.Context, recovery bool) (func(), error) {
	if !recovery {
		return lockNetwork()
	}
	// The previous helper may still be rolling back after its socket closed.
	ctx, cancel := context.WithTimeout(ctx, 12*time.Second)
	defer cancel()
	for {
		unlock, err := lockNetwork()
		if err == nil {
			return unlock, nil
		}
		select {
		case <-ctx.Done():
			return nil, err
		case <-time.After(150 * time.Millisecond):
		}
	}
}

func waitForInterface(ctx context.Context, a addressSet, iface string) error {
	for {
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(150 * time.Millisecond):
		}
		device, err := net.InterfaceByName(iface)
		if err != nil || device.Flags&net.FlagUp == 0 {
			continue
		}
		assigned, err := device.Addrs()
		if err != nil {
			continue
		}
		seen := map[string]bool{}
		for _, address := range assigned {
			ip, _, _ := strings.Cut(address.String(), "/")
			seen[ip] = true
		}
		ok := true
		for _, address := range []string{a.link4, a.link6} {
			ip, _, _ := strings.Cut(address, "/")
			ok = ok && seen[ip]
		}
		if ok {
			return nil
		}
	}
}

func waitForDNS(ctx context.Context, probe string, fake netip.Prefix) bool {
	for {
		if verifyDNS(ctx, probe, fake) {
			return true
		}
		select {
		case <-ctx.Done():
			return false
		case <-time.After(350 * time.Millisecond):
		}
	}
}

func waitForRoutes(ctx context.Context, iface string, routes []string, p plan, a addressSet, original []hostRoute, controlRoutes map[string]string) error {
	want := prefixes(routes)
	for {
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(250 * time.Millisecond):
		}
		records, err := readRoutes(ctx)
		if err != nil {
			continue
		}
		matches := map[netip.Prefix]bool{}
		for _, record := range records {
			if strings.EqualFold(record.iface, iface) {
				if record.block.Bits() == 0 {
					return errors.New("unexpected default route")
				}
				matches[record.block] = true
			}
		}
		ok := true
		for _, target := range want {
			ok = ok && matches[target]
		}
		if ok {
			capture := routeSamples(append(append([]string{}, p.Routes...), a.dns+"/32", a.fake4, a.fake6))
			for _, sample := range []string{sample4, sample6} {
				ip := netip.MustParseAddr(sample)
				owned := false
				for _, route := range want {
					owned = owned || route.Contains(ip)
				}
				for _, route := range original {
					if route.block.Bits() > 1 && route.block.Contains(ip) {
						owned = false
					}
				}
				if owned {
					capture = append(capture, sample)
				}
			}
			return verifyRouteSelection(ctx, iface, capture, p.ControlIPs, controlRoutes)
		}
	}
}

func command(ctx context.Context, name string, args ...string) ([]byte, error) {
	cmd := exec.CommandContext(ctx, name, args...)
	cmd.Env = []string{"PATH=/usr/sbin:/usr/bin:/sbin:/bin", "LC_ALL=C"}
	return cmd.Output()
}

func containsAddress(s string, block netip.Prefix) bool {
	for _, field := range strings.Fields(s) {
		if ip, err := netip.ParseAddr(field); err == nil && block.Contains(ip) {
			return true
		}
	}
	return false
}
