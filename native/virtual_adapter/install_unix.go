//go:build darwin || linux

package main

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"syscall"
)

func installationRoot() (string, error) {
	if runtime.GOOS == "darwin" {
		return "/Library/Application Support/PagaShell Virtual Adapter", nil
	}
	return "/usr/local/lib/pagashell-virtual-adapter", nil
}

func installedHelperName() string       { return "pagashell-tun-helper" }
func installationFiles() []string       { return []string{installedHelperName()} }
func isInstallationAdministrator() bool { return os.Geteuid() == 0 }

func ensureInstallationRoot(dir string) error {
	if err := verifyInstallationRoot(filepath.Dir(dir)); err != nil {
		return err
	}
	if err := os.Mkdir(dir, 0755); err != nil && !errors.Is(err, os.ErrExist) {
		return err
	}
	return verifyInstallationRoot(dir)
}

func verifyInstallationRoot(dir string) error {
	for {
		if err := verifyInstallationDirectory(dir); err != nil {
			return err
		}
		parent := filepath.Dir(dir)
		if parent == dir {
			return nil
		}
		dir = parent
	}
}

func verifyInstallationDirectory(path string) error { return verifyUnixInstallationPath(path, true) }
func verifyInstallationFile(path string) error      { return verifyUnixInstallationPath(path, false) }

func verifyUnixInstallationPath(path string, directory bool) error {
	info, err := os.Lstat(path)
	if err != nil {
		return err
	}
	if info.Sys().(*syscall.Stat_t).Uid != 0 || info.Mode().Perm()&0022 != 0 ||
		(directory && !info.IsDir()) || (!directory && !info.Mode().IsRegular()) {
		return fmt.Errorf("unsafe virtual adapter installation path %s", path)
	}
	return nil
}

func stageInstallation(root string) (string, error) {
	return os.MkdirTemp(root, "stage-")
}

func createInstallationFile(path string) (*os.File, error) {
	return os.OpenFile(path, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0755)
}

func installedDriverMatches(_ string) bool { return true }

func installationEnvironment() []string {
	return []string{"PATH=/usr/sbin:/usr/bin:/sbin:/bin", "LC_ALL=C"}
}
