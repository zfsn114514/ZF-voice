package secretstore

import "errors"

var ErrWindowsOnly = errors.New("DPAPI secret protection is available only on Windows")
