//go:build windows

package secretstore

import (
	"bytes"
	"path/filepath"
	"testing"

	"golang.org/x/sys/windows"
)

func TestDPAPIProtectRoundTrip(t *testing.T) {
	plaintext := []byte("ZFVoice test secret - never log")
	protected, err := Protect(plaintext)
	if err != nil {
		t.Fatalf("Protect() error = %v", err)
	}
	if bytes.Equal(protected, plaintext) {
		t.Fatal("DPAPI output unexpectedly equals plaintext")
	}
	recovered, err := Unprotect(protected)
	if err != nil {
		t.Fatalf("Unprotect() error = %v", err)
	}
	if !bytes.Equal(recovered, plaintext) {
		t.Fatalf("Unprotect() = %q, want original plaintext", recovered)
	}
}

func TestDPAPIRejectsEmptyInput(t *testing.T) {
	if _, err := Protect(nil); err == nil {
		t.Fatal("Protect() accepted empty input")
	}
	if _, err := Unprotect(nil); err == nil {
		t.Fatal("Unprotect() accepted empty input")
	}
}

func TestNamedSecretPathValidation(t *testing.T) {
	for _, name := range []string{"livekit", "host-credentials", "a1"} {
		if !validSecretName(name) {
			t.Fatalf("validSecretName(%q) = false, want true", name)
		}
		path, err := NamedPath(name)
		if err != nil {
			t.Fatalf("NamedPath(%q) error = %v", name, err)
		}
		if filepath.Base(path) != name+".dpapi" {
			t.Fatalf("NamedPath(%q) = %q, want %s.dpapi", name, path, name)
		}
	}
	for _, name := range []string{"", "..", "../livekit", `a\b`, "/abs", "UPPER", "has space", "x/y", ".hidden", "a234567890123456789012345678901234"} {
		if validSecretName(name) {
			t.Fatalf("validSecretName(%q) = true, want false", name)
		}
		if _, err := NamedPath(name); err == nil {
			t.Fatalf("NamedPath(%q) accepted an invalid name", name)
		}
	}
}

func TestPrivateDirectorySecurityDescriptor(t *testing.T) {
	sd, err := windows.SecurityDescriptorFromString(privateDirectorySDDL)
	if err != nil {
		t.Fatalf("parse private directory SDDL: %v", err)
	}
	if err := validatePrivateSecurityDescriptor("test", sd); err != nil {
		t.Fatalf("valid private directory descriptor rejected: %v", err)
	}

	untrusted, err := windows.SecurityDescriptorFromString("O:SYD:P(A;OICI;FA;;;WD)")
	if err != nil {
		t.Fatalf("parse untrusted SDDL: %v", err)
	}
	if err := validatePrivateSecurityDescriptor("test", untrusted); err == nil {
		t.Fatal("descriptor granting Everyone access was accepted")
	}
}
