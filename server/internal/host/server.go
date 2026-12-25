package host

import (
	"context"
	"crypto/tls"
	"errors"
	"fmt"
	"log/slog"
	"net"
	"net/http"
	"path/filepath"
	"time"

	"github.com/zfsn114514/ZF-voice/server/internal/config"
	"github.com/zfsn114514/ZF-voice/server/internal/filetransfer"
	"github.com/zfsn114514/ZF-voice/server/internal/hostdata"
	"github.com/zfsn114514/ZF-voice/server/internal/hoststatus"
	"github.com/zfsn114514/ZF-voice/server/internal/httpapi"
	"github.com/zfsn114514/ZF-voice/server/internal/ipc"
	"github.com/zfsn114514/ZF-voice/server/internal/mgmtapi"
)

const defaultDataPlaneCleanupInterval = 10 * time.Minute

// Options configures non-security host lifecycle labels and status reporting.
type Options struct {
	ServiceMode    string
	StatusProvider hoststatus.SnapshotProvider
	// AttachmentPolicy authorizes data-plane attachment download/delete when
	// the optional HTTPS data plane is enabled. When nil host.Run installs the
	// built-in DownloadTokenPolicy, which verifies Worker-issued download
	// tokens (shared upload-token secret) for GET downloads and still denies
	// DELETE with 403.
	AttachmentPolicy hostdata.AttachmentPolicy
	// DataPlaneServerID is the enrolled server UUIDv7 bound to upload tokens.
	// When empty the data plane falls back to cfg.ControlPlaneServerID.
	DataPlaneServerID string
	// DataPlaneCleanupInterval overrides how often expired upload sessions and
	// their temporary chunks are swept while the data plane is running. Zero
	// uses 10 minutes.
	DataPlaneCleanupInterval time.Duration
}

type Option func(*Options)

// WithDataPlaneCleanupInterval overrides the expired upload-session cleanup
// cadence (must be positive; zero keeps the default).
func WithDataPlaneCleanupInterval(interval time.Duration) Option {
	return func(o *Options) {
		if interval > 0 {
			o.DataPlaneCleanupInterval = interval
		}
	}
}

// WithAttachmentPolicy injects the download/delete authorization policy used
// by the optional HTTPS host data plane. It never affects the management IPC
// or health endpoints.
func WithAttachmentPolicy(policy hostdata.AttachmentPolicy) Option {
	return func(o *Options) {
		o.AttachmentPolicy = policy
	}
}

// WithDataPlaneServerID provides the server UUIDv7 used to validate upload
// tokens when it was obtained from persisted enrollment credentials rather
// than from environment configuration.
func WithDataPlaneServerID(serverID string) Option {
	return func(o *Options) {
		if serverID != "" {
			o.DataPlaneServerID = serverID
		}
	}
}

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

// Run starts the read-only loopback HTTP health endpoints, the authenticated
// local management IPC server, and (when cfg.DataListenAddr is configured) the
// public HTTPS /v1/host/* file data plane, and shuts them down when ctx is
// cancelled. If any endpoint cannot be bound securely, Run fails without
// serving anything.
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

	// Prepare the optional HTTPS data plane before binding any listener so an
	// invalid storage root, token secret or TLS keypair never leaves a
	// half-started host behind.
	var dataHandler http.Handler
	var dataEngine *filetransfer.Engine
	var dataTLSConfig *tls.Config
	if cfg.DataListenAddr != "" {
		if err := cfg.ValidateDataPlane(); err != nil {
			return err
		}
		serverID := o.DataPlaneServerID
		if serverID == "" {
			serverID = cfg.ControlPlaneServerID
		}
		if serverID == "" {
			return errors.New("ZFVOICE_SERVER_ID or enrolled host credentials are required when the host data plane is enabled")
		}
		engine, err := filetransfer.NewEngine(filetransfer.Config{RootDir: cfg.DataRootDir})
		if err != nil {
			return fmt.Errorf("initialize host data plane storage: %w", err)
		}
		// Reconcile the data volume before serving any request: remove crash
		// leftovers (stray upload dirs, temp files, orphan objects/metadata)
		// and report inconsistencies without auto-modifying recorded chunks.
		// Failure to clean individual leftovers is logged, not hidden; the
		// data plane still starts so existing attachments remain reachable.
		reconcileReport, reconcileErr := engine.Reconcile(ctx)
		if reconcileErr != nil {
			slog.Warn("主机数据面存储对账存在错误", "error", reconcileErr.Error())
		}
		if !reconcileReport.Empty() {
			slog.Info("主机数据面存储对账完成",
				"strayUploadDirsRemoved", reconcileReport.StrayUploadDirsRemoved,
				"tempFilesRemoved", reconcileReport.TempFilesRemoved,
				"orphanObjectsRemoved", reconcileReport.OrphanObjectsRemoved,
				"deletedObjectsRemoved", reconcileReport.DeletedObjectsRemoved,
				"orphanAttachmentsRemoved", reconcileReport.OrphanAttachmentsRemoved,
				"metadataMarkedDeleted", reconcileReport.MetadataMarkedDeleted,
				"quotaBytesReleased", reconcileReport.QuotaBytesReleased,
				"inconsistentSessions", len(reconcileReport.InconsistentSessions),
				"inconsistentAttachments", len(reconcileReport.InconsistentAttachments))
		}
		// Without an injected policy, install the built-in download token
		// policy so Worker-issued download tokens (embedded in
		// Attachment.downloadUrl) authorize GET downloads. DELETE still fails
		// closed with 403 unless a custom policy is injected.
		attachmentPolicy := o.AttachmentPolicy
		if attachmentPolicy == nil {
			downloadPolicy, policyErr := hostdata.NewDownloadTokenPolicy(hostdata.DownloadTokenPolicyConfig{
				Secret:   cfg.UploadTokenSecret,
				ServerID: serverID,
			})
			if policyErr != nil {
				return fmt.Errorf("initialize host attachment download policy: %w", policyErr)
			}
			attachmentPolicy = downloadPolicy
		}
		// Persist completed create/complete idempotent responses under the
		// data volume so retries with the same Idempotency-Key replay across
		// host restarts; Reconcile ignores this directory.
		idempotencyDir := filepath.Join(cfg.DataRootDir, "idempotency")
		handler, err := hostdata.NewHandler(hostdata.Config{
			Engine:                           engine,
			ServerID:                         serverID,
			UploadTokenSecret:                cfg.UploadTokenSecret,
			AttachmentPolicy:                 attachmentPolicy,
			IdempotencyDir:                   idempotencyDir,
			UploadBytesPerSecond:             cfg.DataUploadBytesPerSecond,
			DownloadBytesPerSecond:           cfg.DataDownloadBytesPerSecond,
			UploadServerRequestsPerMinute:    cfg.DataUploadServerRequestsPerMinute,
			UploadChannelRequestsPerMinute:   cfg.DataUploadChannelRequestsPerMinute,
			UploadUserRequestsPerMinute:      cfg.DataUploadUserRequestsPerMinute,
			DownloadServerRequestsPerMinute:  cfg.DataDownloadServerRequestsPerMinute,
			DownloadChannelRequestsPerMinute: cfg.DataDownloadChannelRequestsPerMinute,
			DownloadUserRequestsPerMinute:    cfg.DataDownloadUserRequestsPerMinute,
		})
		if err != nil {
			return fmt.Errorf("initialize host data plane handler: %w", err)
		}
		cert, err := tls.LoadX509KeyPair(cfg.DataTLSCertFile, cfg.DataTLSKeyFile)
		if err != nil {
			return fmt.Errorf("load host data plane TLS keypair: %w", err)
		}
		dataHandler = handler
		dataEngine = engine
		dataTLSConfig = &tls.Config{
			Certificates: []tls.Certificate{cert},
			MinVersion:   tls.VersionTLS12,
		}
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
	var dataLn net.Listener
	if dataHandler != nil {
		rawDataLn, listenErr := net.Listen("tcp", cfg.DataListenAddr)
		if listenErr != nil {
			_ = tcpLn.Close()
			_ = ipcLn.Close()
			return fmt.Errorf("listen on host data-plane address: %w", listenErr)
		}
		dataLn = tls.NewListener(rawDataLn, dataTLSConfig)
	}

	runCtx, cancel := context.WithCancel(ctx)
	defer cancel()

	httpSrv := &http.Server{
		Addr:              cfg.ListenAddr,
		Handler:           httpapi.NewHandler(version),
		ReadHeaderTimeout: 5 * time.Second,
		IdleTimeout:       60 * time.Second,
	}
	var dataSrv *http.Server
	if dataHandler != nil {
		// No ReadTimeout/WriteTimeout: multi-gigabyte chunk uploads and
		// downloads may legitimately run for a long time on slow links.
		// ReadHeaderTimeout still bounds slow header attacks.
		dataSrv = &http.Server{
			Addr:              cfg.DataListenAddr,
			Handler:           dataHandler,
			ReadHeaderTimeout: 10 * time.Second,
			IdleTimeout:       60 * time.Second,
		}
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
		if dataLn != nil {
			_ = dataLn.Close()
		}
		_ = tcpLn.Close()
		_ = ipcLn.Close()
		return fmt.Errorf("register management status actions: %w", err)
	}

	errCh := make(chan error, 3)
	go func() { errCh <- ipcSrv.Serve(runCtx, ipcLn) }()
	go func() { errCh <- httpSrv.Serve(tcpLn) }()
	serving := 2
	if dataSrv != nil {
		serving++
		go func() { errCh <- dataSrv.Serve(dataLn) }()
	}

	// Periodically reclaim expired upload sessions and their temporary chunks
	// so abandoned multi-gigabyte uploads do not hold disk space forever.
	// Expiry semantics themselves are covered by filetransfer tests.
	cleanupDone := make(chan struct{})
	if dataEngine != nil {
		interval := o.DataPlaneCleanupInterval
		if interval <= 0 {
			interval = defaultDataPlaneCleanupInterval
		}
		go func() {
			defer close(cleanupDone)
			ticker := time.NewTicker(interval)
			defer ticker.Stop()
			for {
				select {
				case <-runCtx.Done():
					return
				case <-ticker.C:
					cleaned, err := dataEngine.CleanupExpired(runCtx)
					if err != nil {
						if runCtx.Err() == nil {
							slog.Warn("主机数据面过期上传会话清理失败", "error", err.Error())
						}
						continue
					}
					if cleaned > 0 {
						slog.Info("主机数据面已清理过期上传会话", "count", cleaned)
					}
				}
			}
		}()
	} else {
		close(cleanupDone)
	}

	var runErr error
	stoppedEarly := false
	select {
	case <-ctx.Done():
	case err := <-errCh:
		stoppedEarly = true
		if err != nil && !errors.Is(err, http.ErrServerClosed) && !errors.Is(err, net.ErrClosed) {
			runErr = err
		}
	}

	cancel()
	_ = ipcLn.Close()
	_ = tcpLn.Close()
	if dataLn != nil {
		_ = dataLn.Close()
	}
	shutdownCtx, shutdownCancel := context.WithTimeout(context.Background(), 5*time.Second)
	_ = httpSrv.Shutdown(shutdownCtx)
	if dataSrv != nil {
		_ = dataSrv.Shutdown(shutdownCtx)
	}
	shutdownCancel()
	// Force-close anything still active after the graceful window so Run
	// never returns while a listener or connection is still being served.
	_ = httpSrv.Close()
	if dataSrv != nil {
		_ = dataSrv.Close()
	}
	select {
	case <-cleanupDone:
	case <-time.After(8 * time.Second):
		if runErr == nil {
			runErr = errors.New("host shutdown timed out")
		}
	}

	remaining := serving
	if stoppedEarly {
		remaining--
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
