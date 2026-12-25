//go:build !windows

package secretstore

import "testing"

func TestProtectUnavailableOutsideWindows(t *testing.T) {
	if _, err := Protect([]byte("test secret")); err != ErrWindowsOnly {
		t.Fatalf("Protect() error = %v, want ErrWindowsOnly", err)
	}
	if _, err := Unprotect([]byte("encrypted")); err != ErrWindowsOnly {
		t.Fatalf("Unprotect() error = %v, want ErrWindowsOnly", err)
	}
}
