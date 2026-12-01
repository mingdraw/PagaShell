package main

import (
	"encoding/hex"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"unsafe"

	"golang.org/x/sys/windows"
)

const installationSecurity = "O:BAG:BAD:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)(A;OICI;GRGX;;;BU)"

func installationRoot() (string, error) {
	parent, err := windows.KnownFolderPath(windows.FOLDERID_ProgramFiles, 0)
	if err != nil {
		return "", err
	}
	return filepath.Join(parent, "PagaShell Virtual Adapter"), nil
}

func installedHelperName() string { return "pagashell-tun-helper.exe" }

func installationFiles() []string {
	return []string{installedHelperName(), "wintun.dll", "wintun.LICENSE.txt"}
}

func isInstallationAdministrator() bool { return windows.GetCurrentProcessToken().IsElevated() }

func installedDriverMatches(dir string) bool {
	digest, err := installationDigest(filepath.Join(dir, "wintun.dll"))
	return err == nil && hex.EncodeToString(digest[:]) == winTunDigest()
}

func installationEnvironment() []string {
	root, _ := windowsRoot()
	return []string{"SystemRoot=" + root, "PATH=" + filepath.Join(root, "System32")}
}

func ensureInstallationRoot(dir string) error {
	if err := verifyWindowsInstallationPath(filepath.Dir(dir), true); err != nil {
		return err
	}
	sd, err := windows.SecurityDescriptorFromString(installationSecurity)
	if err != nil {
		return err
	}
	target, err := windows.UTF16PtrFromString(dir)
	if err != nil {
		return err
	}
	attributes := &windows.SecurityAttributes{
		Length: uint32(unsafe.Sizeof(windows.SecurityAttributes{})), SecurityDescriptor: sd,
	}
	if err := windows.CreateDirectory(target, attributes); err != nil && !errors.Is(err, windows.ERROR_ALREADY_EXISTS) {
		return err
	}
	return verifyInstallationDirectory(dir)
}

func verifyInstallationRoot(dir string) error {
	if err := verifyWindowsInstallationPath(filepath.Dir(dir), true); err != nil {
		return err
	}
	return verifyInstallationDirectory(dir)
}

func verifyInstallationDirectory(path string) error { return verifyWindowsInstallationPath(path, true) }
func verifyInstallationFile(path string) error      { return verifyWindowsInstallationPath(path, false) }

func verifyWindowsInstallationPath(path string, directory bool) error {
	name, err := windows.UTF16PtrFromString(path)
	if err != nil {
		return err
	}
	attributes, err := windows.GetFileAttributes(name)
	if err != nil {
		return err
	}
	if attributes&windows.FILE_ATTRIBUTE_REPARSE_POINT != 0 ||
		(attributes&windows.FILE_ATTRIBUTE_DIRECTORY != 0) != directory {
		return fmt.Errorf("unsafe virtual adapter installation path %s", path)
	}
	sd, err := windows.GetNamedSecurityInfo(path, windows.SE_FILE_OBJECT,
		windows.OWNER_SECURITY_INFORMATION|windows.DACL_SECURITY_INFORMATION)
	if err != nil {
		return err
	}
	owner, _, err := sd.Owner()
	if err != nil || !trustedInstallationSID(owner) {
		return fmt.Errorf("untrusted virtual adapter installation owner at %s", path)
	}
	dacl, _, err := sd.DACL()
	if err != nil || dacl == nil {
		return fmt.Errorf("missing virtual adapter installation permissions at %s", path)
	}
	const writeMask = windows.GENERIC_ALL | windows.GENERIC_WRITE | windows.DELETE |
		windows.WRITE_DAC | windows.WRITE_OWNER | 0x116 | 0x40
	for i := range uint32(dacl.AceCount) {
		var ace *windows.ACCESS_ALLOWED_ACE
		if err := windows.GetAce(dacl, i, &ace); err != nil {
			return err
		}
		if ace.Header.AceFlags&windows.INHERIT_ONLY_ACE != 0 {
			continue
		}
		switch ace.Header.AceType {
		case windows.ACCESS_DENIED_ACE_TYPE:
			continue
		case windows.ACCESS_ALLOWED_ACE_TYPE:
			sid := (*windows.SID)(unsafe.Pointer(&ace.SidStart))
			if ace.Mask&writeMask != 0 && !trustedInstallationSID(sid) {
				return fmt.Errorf("ordinary users can modify %s", path)
			}
		default:
			return fmt.Errorf("unrecognized virtual adapter installation permission at %s", path)
		}
	}
	return nil
}

func trustedInstallationSID(sid *windows.SID) bool {
	if sid == nil || !sid.IsValid() {
		return false
	}
	return sid.IsWellKnown(windows.WinLocalSystemSid) || sid.IsWellKnown(windows.WinBuiltinAdministratorsSid) ||
		sid.String() == "S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464" // TrustedInstaller
}

func stageInstallation(root string) (string, error) {
	staged, err := os.MkdirTemp(root, "stage-")
	if err != nil {
		return "", err
	}
	if err := protectInstallationPath(staged); err != nil {
		_ = os.Remove(staged)
		return "", err
	}
	return staged, nil
}

func createInstallationFile(path string) (*os.File, error) {
	file, err := os.OpenFile(path, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0755)
	if err != nil {
		return nil, err
	}
	if err := protectInstallationPath(path); err != nil {
		_ = file.Close()
		return nil, err
	}
	return file, nil
}

func protectInstallationPath(path string) error {
	sd, err := windows.SecurityDescriptorFromString(installationSecurity)
	if err != nil {
		return err
	}
	owner, _, err := sd.Owner()
	if err != nil {
		return err
	}
	dacl, _, err := sd.DACL()
	if err != nil {
		return err
	}
	return windows.SetNamedSecurityInfo(path, windows.SE_FILE_OBJECT,
		windows.OWNER_SECURITY_INFORMATION|windows.DACL_SECURITY_INFORMATION|windows.PROTECTED_DACL_SECURITY_INFORMATION,
		owner, nil, dacl, nil)
}
