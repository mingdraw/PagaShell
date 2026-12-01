package main

import (
	"context"
	"crypto/sha256"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"time"

	"github.com/xjasonlyu/tun2socks/v2/core/device/tun"
)

type installationStatus struct {
	State string `json:"state"`
	Path  string `json:"path,omitempty"`
}

func inspectInstallation() (installationStatus, error) {
	root, err := installationRoot()
	if err != nil {
		return installationStatus{}, err
	}
	active := filepath.Join(root, "current")
	if _, err := os.Lstat(active); errors.Is(err, os.ErrNotExist) {
		return installationStatus{State: "notInstalled"}, nil
	} else if err != nil {
		return installationStatus{}, err
	}
	if err := verifyInstallationRoot(root); err != nil {
		return installationStatus{}, err
	}
	if err := verifyInstallationDirectory(active); err != nil {
		return installationStatus{}, err
	}
	exe, err := os.Executable()
	if err != nil {
		return installationStatus{}, err
	}
	installed := filepath.Join(active, installedHelperName())
	for _, file := range installationFiles() {
		info, err := os.Lstat(filepath.Join(active, file))
		if errors.Is(err, os.ErrNotExist) || (err == nil && !info.Mode().IsRegular()) {
			return installationStatus{State: "updateRequired"}, nil
		}
		if err != nil {
			return installationStatus{}, err
		}
		if err := verifyInstallationFile(filepath.Join(active, file)); err != nil {
			return installationStatus{}, err
		}
	}
	if !installedDriverMatches(active) {
		return installationStatus{State: "updateRequired"}, nil
	}
	bundledHash, err := installationDigest(exe)
	if err != nil {
		return installationStatus{}, err
	}
	installedHash, err := installationDigest(installed)
	if err != nil {
		return installationStatus{}, err
	}
	if bundledHash != installedHash {
		return installationStatus{State: "updateRequired"}, nil
	}
	return installationStatus{State: "installed", Path: installed}, nil
}

func installationDigest(path string) ([sha256.Size]byte, error) {
	file, err := os.Open(path)
	if err != nil {
		return [sha256.Size]byte{}, err
	}
	defer file.Close()
	sum := sha256.New()
	if _, err := io.Copy(sum, file); err != nil {
		return [sha256.Size]byte{}, err
	}
	var digest [sha256.Size]byte
	copy(digest[:], sum.Sum(nil))
	return digest, nil
}

func changeInstallation(action string) error {
	if !isInstallationAdministrator() {
		return errors.New("administrator authorization required")
	}
	unlock, err := lockNetwork()
	if err != nil {
		return err
	}
	defer unlock()
	root, err := installationRoot()
	if err != nil {
		return err
	}
	active := filepath.Join(root, "current")
	if action == "uninstall" {
		if _, err := os.Lstat(root); errors.Is(err, os.ErrNotExist) {
			return nil
		}
		if err := verifyInstallationRoot(root); err != nil {
			return err
		}
		if _, err := os.Lstat(active); err == nil {
			if err := verifyInstallationDirectory(active); err != nil {
				return err
			}
		} else if !errors.Is(err, os.ErrNotExist) {
			return err
		}
		// Only remove this application's copy. The OS driver can be shared.
		return os.RemoveAll(active)
	}

	if err := ensureInstallationRoot(root); err != nil {
		return err
	}
	exe, err := os.Executable()
	if err != nil {
		return err
	}
	staged, err := stageInstallation(root)
	if err != nil {
		return err
	}
	defer os.RemoveAll(staged)
	for _, asset := range installationFiles() {
		if err := copyInstallationFile(filepath.Join(staged, asset), filepath.Join(filepath.Dir(exe), asset)); err != nil {
			return err
		}
	}
	// Probe from the protected copy so Windows resolves its adjacent driver.
	ctx, cancel := context.WithTimeout(context.Background(), 25*time.Second)
	defer cancel()
	probe := exec.CommandContext(ctx, filepath.Join(staged, installedHelperName()), "probe-installation")
	probe.Dir = staged
	probe.Env = installationEnvironment()
	if output, err := probe.CombinedOutput(); err != nil {
		return fmt.Errorf("virtual adapter probe failed: %w: %s", err, output)
	}
	if err := os.Chmod(staged, 0755); err != nil {
		return err
	}
	return activateInstallation(staged, active)
}

func probeInstallation() error {
	if !isInstallationAdministrator() {
		return errors.New("administrator authorization required")
	}
	unlockDriver, err := verifyDriver()
	if err != nil {
		return err
	}
	defer unlockDriver()
	iface, err := chooseInterface("install")
	if err != nil {
		return err
	}
	device, err := tun.Open(iface, 1500)
	if err != nil {
		return err
	}
	device.Close()
	return nil
}

func copyInstallationFile(destination, source string) error {
	info, err := os.Lstat(source)
	if err != nil || !info.Mode().IsRegular() {
		return fmt.Errorf("missing or invalid adapter component %s", filepath.Base(source))
	}
	in, err := os.Open(source)
	if err != nil {
		return err
	}
	defer in.Close()
	out, err := createInstallationFile(destination)
	if err != nil {
		return err
	}
	_, copyErr := io.Copy(out, in)
	return errors.Join(copyErr, out.Close())
}

func activateInstallation(staged, active string) error {
	if _, err := os.Lstat(active); errors.Is(err, os.ErrNotExist) {
		return os.Rename(staged, active)
	} else if err != nil {
		return err
	}
	if err := verifyInstallationDirectory(active); err != nil {
		return err
	}
	backup := staged + "-previous"
	if err := os.Rename(active, backup); err != nil {
		return err
	}
	if err := os.Rename(staged, active); err != nil {
		return errors.Join(err, os.Rename(backup, active))
	}
	_ = os.RemoveAll(backup)
	return nil
}
