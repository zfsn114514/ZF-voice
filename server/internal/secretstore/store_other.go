//go:build !windows

package secretstore

func DefaultPath() (string, error)            { return "", ErrWindowsOnly }
func NamedPath(string) (string, error)       { return "", ErrWindowsOnly }
func SaveDefault([]byte) error               { return ErrWindowsOnly }
func LoadDefault() ([]byte, error)           { return nil, ErrWindowsOnly }
func SaveNamed(string, []byte) error         { return ErrWindowsOnly }
func LoadNamed(string) ([]byte, error)       { return nil, ErrWindowsOnly }
