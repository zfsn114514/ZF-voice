//go:build !windows

package hostruntime

import (
	"context"

	"github.com/zfsn114514/ZF-voice/server/internal/config"
)

// Run starts the local management API. The self-hosted LiveKit host is Windows-only,
// so LiveKit is reported as unmanaged (managed=false) rather than failed.
func Run(ctx context.Context, cfg config.Config, version string) error {
	return runWithSupervisor(ctx, cfg, version, "console", nil)
}
