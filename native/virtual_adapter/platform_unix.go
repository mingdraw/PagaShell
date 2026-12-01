//go:build darwin || linux

package main

import (
	"context"
	"errors"
	"os"
	"syscall"
)

func lockNetwork() (func(), error) {
	if os.Geteuid() != 0 {
		return nil, errors.New("TUN helper requires administrative privileges")
	}
	fd, err := syscall.Open("/var/run/pagashell-tun.lock", syscall.O_CREAT|syscall.O_RDWR|syscall.O_NOFOLLOW, 0600)
	if err != nil {
		return nil, err
	}
	if err := syscall.Flock(fd, syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
		_ = syscall.Close(fd)
		return nil, err
	}
	return func() { _ = syscall.Close(fd) }, nil
}

func exitSignals() []os.Signal { return []os.Signal{os.Interrupt, syscall.SIGTERM} }

func verifyDriver() (func(), error) { return func() {}, nil }

func routeInterfaces(ctx context.Context, addresses []string) (map[string]string, error) {
	result := make(map[string]string, len(addresses))
	for _, address := range addresses {
		if ctx.Err() != nil {
			return nil, ctx.Err()
		}
		if iface, err := routeInterface(ctx, address); err == nil {
			result[address] = iface
		}
	}
	return result, ctx.Err()
}
