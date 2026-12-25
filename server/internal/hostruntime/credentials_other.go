//go:build !windows

package hostruntime

import "github.com/zfsn114514/ZF-voice/server/internal/controlplane"

// newHostCredentialStore uses in-memory storage on non-Windows platforms,
// which are development-only. After enrollment the returned host credentials
// are therefore not persisted across restarts; production is the Windows
// service with DPAPI-protected storage.
func newHostCredentialStore(string) controlplane.CredentialStore {
	return controlplane.NewMemoryCredentialStore()
}
