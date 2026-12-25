package hostruntime

import (
	"context"
	"errors"
	"log/slog"
	"net/http"
	"strings"
	"time"

	"github.com/zfsn114514/ZF-voice/server/internal/config"
	"github.com/zfsn114514/ZF-voice/server/internal/host"
	"github.com/zfsn114514/ZF-voice/server/internal/hoststatus"
	"github.com/zfsn114514/ZF-voice/server/internal/ipc"
	"github.com/zfsn114514/ZF-voice/server/internal/livekit"
)

// runWithSupervisor runs the protected management API alongside an optional
// LiveKit supervisor. LiveKit setup or supervision failures are recorded in the
// status tracker and never stop the management API; only a management API
// failure or parent context cancellation stops the whole process. If the
// management API fails to bind/serve, LiveKit is cancelled so the host never
// runs LiveKit without its protected management endpoint.
func runWithSupervisor(
	ctx context.Context,
	cfg config.Config,
	version string,
	serviceMode string,
	lkRun func(context.Context, *livekit.StatusTracker) error,
) error {
	if serviceMode == "" {
		serviceMode = "console"
	}
	runCtx, cancel := context.WithCancel(ctx)
	defer cancel()

	var lkSource hoststatus.LiveKitStatusSource
	var tracker *livekit.StatusTracker
	if lkRun != nil {
		tracker = livekit.NewStatusTracker()
		lkSource = tracker
	}

	agg := hoststatus.NewAggregator(hoststatus.AggregatorConfig{
		Version:         version,
		ServiceMode:     serviceMode,
		ProtocolVersion: ipc.ProtocolVersion,
		StartedAt:       time.Now(),
		LiveKit:         lkSource,
		PublicReachability: publicReachabilitySource(
			cfg.PublicURL,
		),
	})

	apiErr := make(chan error, 1)
	go func() {
		apiErr <- host.Run(
			runCtx, cfg, version,
			host.WithServiceMode(serviceMode),
			host.WithStatusProvider(agg),
		)
	}()

	var lkDone chan struct{}
	if lkRun != nil {
		lkDone = make(chan struct{})
		go func() {
			defer close(lkDone)
			err := lkRun(runCtx, tracker)
			if err != nil && runCtx.Err() == nil {
				tracker.MarkFailed(err)
				slog.Error("LiveKit 监管已退出，管理 API 继续提供状态查询", "error", err.Error())
			}
		}()
	}

	waitDone := func(ch <-chan struct{}, timeout time.Duration) {
		if ch == nil {
			return
		}
		timer := time.NewTimer(timeout)
		defer timer.Stop()
		select {
		case <-ch:
		case <-timer.C:
			slog.Warn("等待 LiveKit 监管退出超时")
		}
	}

	waitAPI := func() error {
		timer := time.NewTimer(12 * time.Second)
		defer timer.Stop()
		select {
		case err := <-apiErr:
			return err
		case <-timer.C:
			return errors.New("host management API shutdown timed out")
		}
	}

	select {
	case <-ctx.Done():
		cancel()
		_ = waitAPI()
		waitDone(lkDone, 15*time.Second)
		return nil
	case err := <-apiErr:
		cancel()
		waitDone(lkDone, 15*time.Second)
		if errors.Is(err, http.ErrServerClosed) {
			return nil
		}
		return err
	}
}

func publicReachabilitySource(rawURL string) hoststatus.PublicReachabilitySource {
	rawURL = strings.TrimSpace(rawURL)
	if rawURL == "" {
		return nil
	}
	checker, err := hoststatus.NewPublicChecker(hoststatus.ReachabilityConfig{URL: rawURL})
	if err != nil {
		slog.Warn("公网可达探测 URL 配置无效，保持 unverified 状态", "error", err.Error())
		return hoststatus.PublicReachabilitySourceFunc(func(context.Context) hoststatus.PublicReachabilityStatus {
			return hoststatus.UnverifiedPublicReachabilityStatus(
				"configured public endpoint URL is invalid or unsafe; public reachability has not been verified",
			)
		})
	}
	return hoststatus.NewCachedPublicReachability(checker, 15*time.Second)
}
