//go:build windows

package secretstore

import (
	"bytes"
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
