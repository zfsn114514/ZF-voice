package host

import (
	"context"
	"errors"
	"fmt"
	"net"
	"net/http"
	"time"

	"github.com/zfsn114514/ZF-voice/server/internal/config"
	"github.com/zfsn114514/ZF-voice/server/internal/hoststatus"
	"github.com/zfsn114514/ZF-voice/server/internal/httpapi"
	"github.com/zfsn114514/ZF-voice/server/internal/ipc"
	"github.com/zfsn114514/ZF-voice/server/internal/mgmtapi"
)

// Options configures non-security host lifecycle labels and status reporting.
type Options struct {
	ServiceMode    string
	StatusProvider hoststatus.SnapshotProvider
}

type Option func(*Options)

// WithServiceMode labels host.info responses with how the process was launched
// (for example "console" or "windows-service"). It never affects authorization.
func WithServiceMode(mode string) Option {
	return func(o *Options) {
		if mode != "" {
			o.ServiceMode = mode
		}
	}
}

// WithStatusProvider overrides the default five-dimension status provider used
// by the host.status and livekit.status IPC actions. It never affects HTTP
// health endpoints or IPC authorization.
func WithStatusProvider(provider hoststatus.SnapshotProvider) Option {
	return func(o *Options) {
		if provider != nil {
			o.StatusProvider = provider
		}
	}
}

// Run starts the read-only loopback HTTP health endpoints and the authenticated
// local management IPC server, and shuts both down when ctx is cancelled.
// If either endpoint cannot be bound securely, Run fails without serving.
func Run(ctx context.Context, cfg config.Config, version string, opts ...Option) error {
	o := Options{ServiceMode: "console"}
	for _, apply := range opts {
		apply(&o)
	}
	if err := config.ValidateListenAddr(cfg.ListenAddr); err != nil {
		return err
	}
	if err := config.ValidatePipeName(cfg.PipeName); err != nil {
		return err
	}

	// Bind IPC with exclusive first-instance ownership. Never fall back to
	// serving management over unauthenticated loopback HTTP.
	ipcLn, err := ipc.Listen(cfg.PipeName)
	if err != nil {
		return fmt.Errorf("listen on protected management IPC endpoint: %w", err)
	}
	tcpLn, err := net.Listen("tcp", cfg.ListenAddr)
	if err != nil {
		_ = ipcLn.Close()
		return fmt.Errorf("listen on loopback health address: %w", err)
	}

	runCtx, cancel := context.WithCancel(ctx)
	defer cancel()

	httpSrv := &http.Server{
		Addr:              cfg.ListenAddr,
		Handler:           httpapi.NewHandler(version),
		ReadHeaderTimeout: 5 * time.Second,
		IdleTimeout:       60 * time.Second,
	}
	ipcSrv := ipc.NewServer(ipc.ServerConfig{Version: version, ServiceMode: o.ServiceMode})
	provider := o.StatusProvider
	if provider == nil {
		provider = hoststatus.NewAggregator(hoststatus.AggregatorConfig{
			Version:         version,
			ServiceMode:     o.ServiceMode,
			ProtocolVersion: ipc.ProtocolVersion,
			StartedAt:       time.Now(),
		})
	}
	if err := mgmtapi.RegisterActions(ipcSrv, provider); err != nil {
		_ = tcpLn.Close()
		_ = ipcLn.Close()
		return fmt.Errorf("register management status actions: %w", err)
	}

	errCh := make(chan error, 2)
	go func() { errCh <- ipcSrv.Serve(runCtx, ipcLn) }()
	go func() { errCh <- httpSrv.Serve(tcpLn) }()

	var runErr error
	stoppedEarly := false
	select {
	case <-ctx.Done():
	case err := <-errCh:
		stoppedEarly = true
		if err != nil && !errors.Is(err, http.ErrServerClosed) {
			runErr = err
		}
	}

	cancel()
	_ = ipcLn.Close()
	_ = tcpLn.Close()
	shutdownCtx, shutdownCancel := context.WithTimeout(context.Background(), 5*time.Second)
	_ = httpSrv.Shutdown(shutdownCtx)
	shutdownCancel()

	remaining := 2
	if stoppedEarly {
		remaining = 1
	}
	for i := 0; i < remaining; i++ {
		select {
		case err := <-errCh:
			if runErr == nil && err != nil && !errors.Is(err, http.ErrServerClosed) && !errors.Is(err, net.ErrClosed) {
				runErr = err
			}
		case <-time.After(8 * time.Second):
			if runErr == nil {
				runErr = errors.New("host shutdown timed out")
			}
		}
	}
	return runErr
}
