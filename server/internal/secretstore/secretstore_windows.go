//go:build windows

package secretstore

import (
	"errors"
	"fmt"
	"runtime"
	"unsafe"

	"golang.org/x/sys/windows"
)

// Protect encrypts data with Windows DPAPI in the current service account's
// user scope. The encrypted result can be persisted, but the file still needs
// restrictive ACLs to prevent replacement and denial-of-service attacks.
func Protect(plaintext []byte) ([]byte, error) {
	if len(plaintext) == 0 {
		return nil, errors.New("cannot protect an empty secret")
	}
	input := windows.DataBlob{
		Size: uint32(len(plaintext)),
		Data: &plaintext[0],
	}
	var output windows.DataBlob
	if err := windows.CryptProtectData(
		&input, nil, nil, 0, nil,
		windows.CRYPTPROTECT_UI_FORBIDDEN,
		&output,
	); err != nil {
		return nil, fmt.Errorf("DPAPI protect failed: %w", err)
	}
	defer windows.LocalFree(windows.Handle(uintptr(unsafe.Pointer(output.Data))))
	runtime.KeepAlive(plaintext)
	return append([]byte(nil), unsafe.Slice(output.Data, output.Size)...), nil
}

// Unprotect decrypts a blob created by Protect under the same Windows account.
func Unprotect(ciphertext []byte) ([]byte, error) {
	if len(ciphertext) == 0 {
		return nil, errors.New("cannot unprotect an empty blob")
	}
	input := windows.DataBlob{
		Size: uint32(len(ciphertext)),
		Data: &ciphertext[0],
	}
	var output windows.DataBlob
	if err := windows.CryptUnprotectData(
		&input, nil, nil, 0, nil,
		windows.CRYPTPROTECT_UI_FORBIDDEN,
		&output,
	); err != nil {
		return nil, fmt.Errorf("DPAPI unprotect failed: %w", err)
	}
	defer windows.LocalFree(windows.Handle(uintptr(unsafe.Pointer(output.Data))))
	runtime.KeepAlive(ciphertext)
	return append([]byte(nil), unsafe.Slice(output.Data, output.Size)...), nil
}
