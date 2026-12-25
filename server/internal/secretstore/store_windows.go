//go:build windows

package secretstore

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"unsafe"

	"golang.org/x/sys/windows"
)

const (
	secretDirectoryName  = "ZFVoice"
	secretSubdirName     = "Secrets"
	maxSecretFileBytes   = 1 << 20
	privateDirectorySDDL = "O:SYD:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)"
)

// validSecretName restricts named secret files to a short, fixed alphabet so a
// name can never traverse directories or create hidden files.
func validSecretName(name string) bool {
	if len(name) < 1 || len(name) > 32 {
		return false
	}
	for i := 0; i < len(name); i++ {
		c := name[i]
		if (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || (i > 0 && (c == '_' || c == '-')) {
			continue
		}
		return false
	}
	return true
}

func secretsDir() (string, error) {
	programData := os.Getenv("ProgramData")
	if programData == "" {
		programData = `C:\ProgramData`
	}
	return filepath.Join(programData, secretDirectoryName, secretSubdirName), nil
}

func DefaultPath() (string, error) {
	return NamedPath("livekit")
}

// NamedPath returns the protected DPAPI file path for a validated secret name
// (for example "livekit" or "host-credentials").
func NamedPath(name string) (string, error) {
	if !validSecretName(name) {
		return "", fmt.Errorf("invalid secret name %q", name)
	}
	dir, err := secretsDir()
	if err != nil {
		return "", err
	}
	return filepath.Join(dir, name+".dpapi"), nil
}

// SaveDefault protects a secret with the LocalSystem service account's DPAPI
// profile and atomically replaces the encrypted file inside a SYSTEM/Admin-only
// directory. It must be called by the Windows service, not the interactive UI.
func SaveDefault(plaintext []byte) error {
	return SaveNamed("livekit", plaintext)
}

// LoadDefault verifies the protected directory ACL before reading and
// decrypting the service secret.
func LoadDefault() ([]byte, error) {
	return LoadNamed("livekit")
}

// SaveNamed is the named-secret variant of SaveDefault. Each name maps to its
// own ACL-protected .dpapi file inside the same private directory.
func SaveNamed(name string, plaintext []byte) error {
	path, err := NamedPath(name)
	if err != nil {
		return err
	}
	root := filepath.Dir(filepath.Dir(path))
	dir := filepath.Dir(path)
	if err := ensurePrivateDirectory(root); err != nil {
		return err
	}
	if err := ensurePrivateDirectory(dir); err != nil {
		return err
	}
	protected, err := Protect(plaintext)
	if err != nil {
		return err
	}
	return atomicWrite(path, protected)
}

// LoadNamed is the named-secret variant of LoadDefault.
func LoadNamed(name string) ([]byte, error) {
	path, err := NamedPath(name)
	if err != nil {
		return nil, err
	}
	if err := verifyPrivateDirectory(filepath.Dir(filepath.Dir(path))); err != nil {
		return nil, err
	}
	if err := verifyPrivateDirectory(filepath.Dir(path)); err != nil {
		return nil, err
	}
	info, err := os.Lstat(path)
	if err != nil {
		return nil, fmt.Errorf("inspect protected secret file: %w", err)
	}
	if !info.Mode().IsRegular() || info.Size() <= 0 || info.Size() > maxSecretFileBytes {
		return nil, errors.New("protected secret file has an invalid type or size")
	}
	blob, err := os.ReadFile(path)
	if err != nil {
		return nil, fmt.Errorf("read protected secret file: %w", err)
	}
	return Unprotect(blob)
}

func ensurePrivateDirectory(path string) error {
	sd, err := windows.SecurityDescriptorFromString(privateDirectorySDDL)
	if err != nil {
		return fmt.Errorf("build private directory security descriptor: %w", err)
	}
	sa := &windows.SecurityAttributes{
		Length:             uint32(unsafe.Sizeof(windows.SecurityAttributes{})),
		SecurityDescriptor: sd,
	}
	name, err := windows.UTF16PtrFromString(path)
	if err != nil {
		return err
	}
	err = windows.CreateDirectory(name, sa)
	runtime.KeepAlive(sd)
	if err == nil {
		return nil
	}
	if !errors.Is(err, windows.ERROR_ALREADY_EXISTS) {
		return fmt.Errorf("create protected directory %q: %w", path, err)
	}
	return verifyPrivateDirectory(path)
}

func verifyPrivateDirectory(path string) error {
	info, err := os.Lstat(path)
	if err != nil {
		return fmt.Errorf("inspect protected directory %q: %w", path, err)
	}
	if !info.IsDir() || info.Mode()&os.ModeSymlink != 0 {
		return fmt.Errorf("protected path %q is not a normal directory", path)
	}
	sd, err := windows.GetNamedSecurityInfo(path, windows.SE_FILE_OBJECT, windows.OWNER_SECURITY_INFORMATION|windows.DACL_SECURITY_INFORMATION)
	if err != nil {
		return fmt.Errorf("read protected directory ACL %q: %w", path, err)
	}
	return validatePrivateSecurityDescriptor(path, sd)
}

func validatePrivateSecurityDescriptor(path string, sd *windows.SECURITY_DESCRIPTOR) error {
	if sd == nil {
		return errors.New("protected directory security descriptor is missing")
	}
	owner, _, err := sd.Owner()
	if err != nil || owner == nil || owner.String() != "S-1-5-18" {
		return fmt.Errorf("protected directory %q is not owned by LocalSystem", path)
	}
	control, _, err := sd.Control()
	if err != nil || control&windows.SE_DACL_PROTECTED == 0 {
		return fmt.Errorf("protected directory %q does not have a protected DACL", path)
	}
	dacl, _, err := sd.DACL()
	if err != nil || dacl == nil || dacl.AceCount != 2 {
		return fmt.Errorf("protected directory %q has an unexpected DACL", path)
	}
	seenSystem, seenAdmins := false, false
	for index := uint32(0); index < uint32(dacl.AceCount); index++ {
		var ace *windows.ACCESS_ALLOWED_ACE
		if err := windows.GetAce(dacl, index, &ace); err != nil {
			return fmt.Errorf("read protected directory ACE: %w", err)
		}
		if ace == nil || ace.Header.AceSize < 20 {
			return errors.New("protected directory contains a truncated access rule")
		}
		requiredFlags := uint8(windows.OBJECT_INHERIT_ACE | windows.CONTAINER_INHERIT_ACE)
		if ace.Header.AceType != windows.ACCESS_ALLOWED_ACE_TYPE ||
			ace.Header.AceFlags != requiredFlags ||
			ace.Mask != 0x001F01FF {
			return fmt.Errorf("protected directory %q has an unexpected access rule", path)
		}
		sid := (*windows.SID)(unsafe.Pointer(&ace.SidStart))
		if !sid.IsValid() || sid.Len() > int(ace.Header.AceSize)-8 {
			return errors.New("protected directory contains an invalid access-rule SID")
		}
		switch sid.String() {
		case "S-1-5-18":
			seenSystem = true
		case "S-1-5-32-544":
			seenAdmins = true
		default:
			return fmt.Errorf("protected directory %q grants access to an unexpected principal", path)
		}
	}
	if !seenSystem || !seenAdmins {
		return fmt.Errorf("protected directory %q is missing required access rules", path)
	}
	return nil
}

func atomicWrite(path string, data []byte) error {
	temp, err := os.CreateTemp(filepath.Dir(path), ".secret-*.tmp")
	if err != nil {
		return fmt.Errorf("create protected secret staging file: %w", err)
	}
	tempPath := temp.Name()
	defer os.Remove(tempPath)
	if _, err := temp.Write(data); err != nil {
		_ = temp.Close()
		return fmt.Errorf("write protected secret: %w", err)
	}
	if err := temp.Sync(); err != nil {
		_ = temp.Close()
		return fmt.Errorf("flush protected secret: %w", err)
	}
	if err := temp.Close(); err != nil {
		return fmt.Errorf("close protected secret: %w", err)
	}
	from, err := windows.UTF16PtrFromString(tempPath)
	if err != nil {
		return err
	}
	to, err := windows.UTF16PtrFromString(path)
	if err != nil {
		return err
	}
	if err := windows.MoveFileEx(from, to, windows.MOVEFILE_REPLACE_EXISTING|windows.MOVEFILE_WRITE_THROUGH); err != nil {
		return fmt.Errorf("commit protected secret: %w", err)
	}
	return nil
}
