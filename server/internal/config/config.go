package config

import (
	"fmt"
	"net"
	"net/url"
	"os"
	"strconv"
	"strings"

	"github.com/zfsn114514/ZF-voice/server/internal/ipc"
)

const defaultListenAddr = "127.0.0.1:17890"

// Config contains host-service settings. Secrets (upload token secret, host
// token) are provided through the process environment or the protected DPAPI
// store; they are never written to logs or status output.
type Config struct {
	ListenAddr string
	// PipeName is the protected local management IPC endpoint (Windows named
	// pipe path, or a Unix domain socket path for non-Windows development).
	PipeName string
	// PublicURL is an optional HTTPS endpoint used to probe public reachability
	// from the host itself. Empty means public reachability is unverified.
	PublicURL string

	// --- Host file data plane (E-02/E-03) ---
	// DataListenAddr enables the direct-to-host HTTPS data plane when non-empty
	// (for example "0.0.0.0:8443"). It serves only /v1/host/* upload/download
	// endpoints, never management operations. Empty disables the listener.
	DataListenAddr string
	// DataRootDir is the host-side attachment data volume. Required when the
	// data plane is enabled.
	DataRootDir string
	// UploadTokenSecret is the HMAC-SHA256 key shared with the control-plane
	// Worker (UPLOAD_TOKEN_SECRET). Required (>= 32 bytes) when the data plane
	// is enabled; never logged.
	UploadTokenSecret string
	// DataTLSCertFile/DataTLSKeyFile are the PEM certificate chain and private
	// key for the direct HTTPS data plane. Both are required so bearer upload
	// tokens are never accepted over cleartext TCP.
	DataTLSCertFile string
	DataTLSKeyFile  string
	// DataUploadBytesPerSecond and DataDownloadBytesPerSecond cap the
	// aggregate host data-plane throughput per direction in bytes per second
	// (ZFVOICE_DATA_UPLOAD_BPS / ZFVOICE_DATA_DOWNLOAD_BPS). Zero disables
	// shaping; negative values are rejected. Shaping only applies to chunk
	// upload and attachment download bodies, not to JSON control requests.
	DataUploadBytesPerSecond   int64
	DataDownloadBytesPerSecond int64

	// --- Control-plane registration/heartbeat (C-01) ---
	// ControlPlaneURL enables host registration and heartbeat when non-empty.
	// It must be an https:// origin; plain http is rejected.
	ControlPlaneURL string
	// EnrollmentToken is an optional one-time enrollment token. It is consumed
	// once and the returned host credentials are persisted to the credential
	// store; restarting the host reuses the stored credentials.
	EnrollmentToken string
	// ControlPlaneServerID/ControlPlaneHostToken are optional pre-provisioned
	// host credentials (both or neither). Never log ControlPlaneHostToken.
	ControlPlaneServerID  string
	ControlPlaneHostToken string
	// LiveKitPublicURL is the public wss:// LiveKit signaling URL announced
	// during enrollment. Required when enrolling with EnrollmentToken.
	LiveKitPublicURL string
	// PublicHost is the optional public hostname announced during enrollment.
	PublicHost string
}

// Load returns validated host settings from the environment. Management
// operations run over PipeName, never over plain loopback HTTP.
func Load() (Config, error) {
	addr := strings.TrimSpace(os.Getenv("ZFVOICE_LISTEN_ADDR"))
	if addr == "" {
		addr = defaultListenAddr
	}
	if err := ValidateListenAddr(addr); err != nil {
		return Config{}, err
	}
	pipeName := strings.TrimSpace(os.Getenv("ZFVOICE_PIPE_NAME"))
	if pipeName == "" {
		pipeName = ipc.DefaultEndpoint()
	}
	if err := ValidatePipeName(pipeName); err != nil {
		return Config{}, err
	}
	uploadBPS, err := envNonNegativeInt64("ZFVOICE_DATA_UPLOAD_BPS")
	if err != nil {
		return Config{}, err
	}
	downloadBPS, err := envNonNegativeInt64("ZFVOICE_DATA_DOWNLOAD_BPS")
	if err != nil {
		return Config{}, err
	}
	cfg := Config{
		ListenAddr:                 addr,
		PipeName:                   pipeName,
		PublicURL:                  strings.TrimSpace(os.Getenv("ZFVOICE_PUBLIC_URL")),
		DataListenAddr:             strings.TrimSpace(os.Getenv("ZFVOICE_DATA_LISTEN_ADDR")),
		DataRootDir:                strings.TrimSpace(os.Getenv("ZFVOICE_DATA_ROOT")),
		UploadTokenSecret:          os.Getenv("ZFVOICE_UPLOAD_TOKEN_SECRET"),
		DataTLSCertFile:            strings.TrimSpace(os.Getenv("ZFVOICE_DATA_TLS_CERT")),
		DataTLSKeyFile:             strings.TrimSpace(os.Getenv("ZFVOICE_DATA_TLS_KEY")),
		DataUploadBytesPerSecond:   uploadBPS,
		DataDownloadBytesPerSecond: downloadBPS,
		ControlPlaneURL:            strings.TrimSpace(os.Getenv("ZFVOICE_CONTROL_PLANE_URL")),
		EnrollmentToken:            strings.TrimSpace(os.Getenv("ZFVOICE_ENROLLMENT_TOKEN")),
		ControlPlaneServerID:       strings.TrimSpace(os.Getenv("ZFVOICE_SERVER_ID")),
		ControlPlaneHostToken:      strings.TrimSpace(os.Getenv("ZFVOICE_HOST_TOKEN")),
		LiveKitPublicURL:           strings.TrimSpace(os.Getenv("ZFVOICE_LIVEKIT_URL")),
		PublicHost:                 strings.TrimSpace(os.Getenv("ZFVOICE_PUBLIC_HOST")),
	}
	if err := cfg.ValidateOptionalSections(); err != nil {
		return Config{}, err
	}
	return cfg, nil
}

// envNonNegativeInt64 parses an optional non-negative integer environment
// variable. An empty value yields zero; malformed or negative values are
// rejected instead of being silently coerced to zero.
func envNonNegativeInt64(name string) (int64, error) {
	raw := strings.TrimSpace(os.Getenv(name))
	if raw == "" {
		return 0, nil
	}
	value, err := strconv.ParseInt(raw, 10, 64)
	if err != nil || value < 0 {
		return 0, fmt.Errorf("%s must be a non-negative integer byte rate", name)
	}
	return value, nil
}

// ValidateOptionalSections validates the optional data-plane and control-plane
// sections. Each feature is all-or-nothing: partial configuration is rejected
// at startup instead of producing a half-working security boundary.
func (c Config) ValidateOptionalSections() error {
	if err := c.ValidateDataPlane(); err != nil {
		return err
	}
	return c.ValidateControlPlane()
}

// ValidateDataPlane validates only the direct-to-host HTTPS data-plane
// settings. It is used by the host runtime independently from control-plane
// registration so a host whose server id comes from persisted enrollment
// credentials does not need the env-level registration settings to be present.
func (c Config) ValidateDataPlane() error {
	if c.DataUploadBytesPerSecond < 0 || c.DataDownloadBytesPerSecond < 0 {
		return fmt.Errorf("ZFVOICE_DATA_UPLOAD_BPS and ZFVOICE_DATA_DOWNLOAD_BPS must be non-negative byte rates")
	}
	if c.DataListenAddr == "" && c.DataRootDir == "" && c.UploadTokenSecret == "" && c.DataTLSCertFile == "" && c.DataTLSKeyFile == "" &&
		c.DataUploadBytesPerSecond == 0 && c.DataDownloadBytesPerSecond == 0 {
		return nil
	}
	if c.DataListenAddr == "" {
		return fmt.Errorf("ZFVOICE_DATA_LISTEN_ADDR is required when the host data plane is configured")
	}
	if err := ValidateDataListenAddr(c.DataListenAddr); err != nil {
		return err
	}
	if c.DataRootDir == "" {
		return fmt.Errorf("ZFVOICE_DATA_ROOT is required when the host data plane is configured")
	}
	if len(c.UploadTokenSecret) < 32 {
		return fmt.Errorf("ZFVOICE_UPLOAD_TOKEN_SECRET must be at least 32 bytes when the host data plane is configured")
	}
	if c.DataTLSCertFile == "" || c.DataTLSKeyFile == "" {
		return fmt.Errorf("ZFVOICE_DATA_TLS_CERT and ZFVOICE_DATA_TLS_KEY are required for the HTTPS host data plane")
	}
	return nil
}

// ValidateControlPlane validates the registration/heartbeat settings.
func (c Config) ValidateControlPlane() error {
	if (c.ControlPlaneServerID == "") != (c.ControlPlaneHostToken == "") {
		return fmt.Errorf("ZFVOICE_SERVER_ID and ZFVOICE_HOST_TOKEN must be configured together")
	}
	if c.ControlPlaneURL == "" && (c.EnrollmentToken != "" || c.ControlPlaneServerID != "" || c.ControlPlaneHostToken != "" || c.LiveKitPublicURL != "" || c.PublicHost != "") {
		return fmt.Errorf("ZFVOICE_CONTROL_PLANE_URL is required when control-plane registration settings are present")
	}
	if c.ControlPlaneURL != "" {
		if err := ValidateControlPlaneURL(c.ControlPlaneURL); err != nil {
			return err
		}
		if c.LiveKitPublicURL != "" && !isWSSURL(c.LiveKitPublicURL) {
			return fmt.Errorf("ZFVOICE_LIVEKIT_URL must be a wss:// URL")
		}
	}
	return nil
}

// ValidateDataListenAddr validates a TCP listen address for the public host
// data plane. It intentionally does not require loopback: this listener is
// expected to face the internet directly over TLS.
func ValidateDataListenAddr(addr string) error {
	_, portText, err := net.SplitHostPort(addr)
	if err != nil {
		return fmt.Errorf("invalid host data-plane listen address %q: %w", addr, err)
	}
	port, err := strconv.Atoi(portText)
	if err != nil || port < 1 || port > 65535 {
		return fmt.Errorf("invalid TCP port in host data-plane listen address %q", addr)
	}
	return nil
}

// ValidateControlPlaneURL accepts only an https origin (no userinfo, query or
// fragment) so enrollment and host credentials are never sent in cleartext.
func ValidateControlPlaneURL(raw string) error {
	parsed, err := url.Parse(raw)
	if err != nil || parsed.Scheme != "https" || parsed.Host == "" {
		return fmt.Errorf("control-plane URL must be an https:// origin")
	}
	if parsed.User != nil || parsed.RawQuery != "" || parsed.Fragment != "" {
		return fmt.Errorf("control-plane URL must not contain credentials, query or fragment")
	}
	if parsed.Path != "" && parsed.Path != "/" {
		return fmt.Errorf("control-plane URL must be an origin without a path")
	}
	return nil
}

func isWSSURL(raw string) bool {
	parsed, err := url.Parse(raw)
	return err == nil && parsed.Scheme == "wss" && parsed.Host != "" && parsed.User == nil && parsed.RawQuery == "" && parsed.Fragment == ""
}

// ValidatePipeName validates the local IPC endpoint (Windows named pipe name or
// non-Windows development Unix socket path).
func ValidatePipeName(name string) error {
	if err := ipc.ValidateEndpoint(name); err != nil {
		return fmt.Errorf("invalid IPC pipe endpoint %q: %w", name, err)
	}
	return nil
}

// ValidateListenAddr rejects non-loopback binds to prevent accidental exposure
// of the local management API on a LAN or public interface.
func ValidateListenAddr(addr string) error {
	host, portText, err := net.SplitHostPort(addr)
	if err != nil {
		return fmt.Errorf("invalid listen address %q: %w", addr, err)
	}
	port, err := strconv.Atoi(portText)
	if err != nil || port < 1 || port > 65535 {
		return fmt.Errorf("invalid TCP port in listen address %q", addr)
	}
	ip := net.ParseIP(host)
	if ip == nil || !ip.IsLoopback() {
		return fmt.Errorf("listen address %q is not loopback; public/LAN binding is disabled", addr)
	}
	return nil
}
