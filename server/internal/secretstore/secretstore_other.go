//go:build !windows

package secretstore

func Protect([]byte) ([]byte, error) {
	return nil, ErrWindowsOnly
}

func Unprotect([]byte) ([]byte, error) {
	return nil, ErrWindowsOnly
}
