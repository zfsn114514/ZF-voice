//go:build !windows

package servicecontrol

import (
	"context"
	"errors"
)

var ErrWindowsOnly = errors.New("Windows service management is available only on Windows")

func IsWindowsService() bool { return false }

func Run(_ string, _ func(context.Context) error) error {
	return ErrWindowsOnly
}

func Manage(_ string, _ string) error {
	return ErrWindowsOnly
}
