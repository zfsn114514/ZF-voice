//go:build !windows

package hostruntime

import (
	"context"

	"github.com/zfsn114514/ZF-voice/server/internal/config"
	"github.com/zfsn114514/ZF-voice/server/internal/host"
)

// Run starts the local management API. The self-hosted LiveKit host is Windows-only.
func Run(ctx context.Context, cfg config.Config, version string) error {
	return host.Run(ctx, cfg, version)
}
