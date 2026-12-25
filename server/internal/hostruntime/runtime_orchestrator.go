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
	"github.com/zfsn114514/ZF-voice/server/internal/servicecontrol"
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
	return runWithShutdown(ctx, cfg, version, serviceMode, lkRun, DefaultShutdownPolicy())
}

// runWithShutdown is the ordered-shutdown variant of runWithSupervisor. On
// stop it closes the management API (including active IPC sessions) first,
// then stops LiveKit, force-terminates the process tree if needed, and only
// then returns. Any shutdown failure is returned instead of being masked.
func runWithShutdown(
	ctx context.Context,
	cfg config.Config,
	version string,
	serviceMode string,
	lkRun func(context.Context, *livekit.StatusTracker) error,
	policy ShutdownPolicy,
) error {
	if serviceMode == "" {
		serviceMode = "console"
	}
	apiCtx, apiCancel := context.WithCancel(ctx)
	defer apiCancel()
	lkCtx, lkCancel := context.WithCancel(ctx)
	defer lkCancel()

	var lkSource hoststatus.LiveKitStatusSource
	var tracker *livekit.StatusTracker
	if lkRun != nil {
		tracker = livekit.NewStatusTracker()
		lkSource = tracker
	}
	registrationStore := hoststatus.NewMemoryRegistrationStore()

	agg := hoststatus.NewAggregator(hoststatus.AggregatorConfig{
		Version:         version,
		ServiceMode:     serviceMode,
		ProtocolVersion: ipc.ProtocolVersion,
		StartedAt:       time.Now(),
		LiveKit:         lkSource,
		Registration:    registrationStore,
		PublicReachability: publicReachabilitySource(
			cfg.PublicURL,
		),
	})
	phases := &phaseTracker{}
	statusProvider := stoppingStatusProvider{base: agg, phase: phases.get}

	regDone := make(chan struct{})
	regManager, regErr := newRegistrationManager(cfg, registrationStore, tracker, serviceMode)
	if regErr != nil {
		slog.Warn("控制平面注册配置无效，保持未注册状态", "error", regErr.Error())
		registrationStore.Set(hoststatus.RegistrationStatus{
			State:      hoststatus.RegistrationStateFailed,
			Registered: false,
			Reason:     "control-plane registration configuration is invalid",
		})
		close(regDone)
	} else if regManager == nil {
		close(regDone)
	} else {
		go func() {
			defer close(regDone)
			if err := regManager.Run(apiCtx); err != nil && apiCtx.Err() == nil {
				slog.Error("控制平面注册/心跳已停止", "error", err.Error())
			}
		}()
	}

	apiDone := make(chan error, 1)
	apiFinished := make(chan struct{})
	go func() {
		defer close(apiFinished)
		hostOpts := []host.Option{
			host.WithServiceMode(serviceMode),
			host.WithStatusProvider(statusProvider),
		}
		if cfg.DataListenAddr != "" {
			if serverID := resolvedHostServerID(cfg, serviceMode); serverID != "" {
				hostOpts = append(hostOpts, host.WithDataPlaneServerID(serverID))
			}
		}
		apiDone <- host.Run(
			apiCtx, cfg, version,
			hostOpts...,
		)
		// Registration shares apiCtx and must stop before shutdown is reported
		// complete; it exits promptly on context cancellation.
		<-regDone
	}()

	lkDone := make(chan struct{})
	if lkRun != nil {
		go func() {
			defer close(lkDone)
			err := lkRun(lkCtx, tracker)
			if err != nil && lkCtx.Err() == nil {
				tracker.MarkFailed(err)
				slog.Error("LiveKit 监管已退出，管理 API 继续提供状态查询", "error", err.Error())
				_ = servicecontrol.WriteEvent(servicecontrol.EventError, servicecontrol.EventLiveKitFailed,
					servicecontrol.EventField{Key: "component", Value: "livekit"},
					servicecontrol.SafeReasonField(err),
				)
			}
		}()
	} else {
		close(lkDone)
	}

	stop := func() ShutdownReport {
		return RunShutdown(context.Background(), ShutdownDeps{
			CancelAPI:        apiCancel,
			APIFinished:      apiFinished,
			CancelLiveKit:    lkCancel,
			LiveKitDone:      lkDone,
			ForceStopLiveKit: activeLiveKitForceStop(),
		}, policy, phases.set)
	}

	var apiRunErr error
	select {
	case <-ctx.Done():
		report := stop()
		if report.Err() != nil {
			_ = servicecontrol.WriteEvent(servicecontrol.EventWarning, servicecontrol.EventShutdownDegraded,
				servicecontrol.EventField{Key: "stage", Value: summarizeReportErrors(report)},
				servicecontrol.EventField{Key: "reason", Value: "shutdown-degraded"},
			)
			return report.Err()
		}
		return nil
	case apiRunErr = <-apiDone:
		if errors.Is(apiRunErr, http.ErrServerClosed) {
			apiRunErr = nil
		}
		report := stop()
		if report.Err() != nil {
			_ = servicecontrol.WriteEvent(servicecontrol.EventWarning, servicecontrol.EventShutdownDegraded,
				servicecontrol.EventField{Key: "stage", Value: summarizeReportErrors(report)},
				servicecontrol.EventField{Key: "reason", Value: "shutdown-degraded"},
			)
		}
		return errors.Join(apiRunErr, report.Err())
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
