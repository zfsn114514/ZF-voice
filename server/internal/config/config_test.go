package config

import (
	"os"
	"strings"
	"testing"

	"github.com/zfsn114514/ZF-voice/server/internal/ipc"
)

func TestLoadDefaultsToLoopback(t *testing.T) {
	t.Setenv("ZFVOICE_LISTEN_ADDR", "")
	t.Setenv("ZFVOICE_PIPE_NAME", "")
	cfg, err := Load()
	if err != nil {
		t.Fatalf("Load() error = %v", err)
	}
	if cfg.ListenAddr != defaultListenAddr {
		t.Fatalf("ListenAddr = %q, want %q", cfg.ListenAddr, defaultListenAddr)
	}
	if cfg.PipeName != ipc.DefaultEndpoint() {
		t.Fatalf("PipeName = %q, want %q", cfg.PipeName, ipc.DefaultEndpoint())
	}
}

func TestLoadAcceptsCustomLoopbackPort(t *testing.T) {
	t.Setenv("ZFVOICE_LISTEN_ADDR", "127.0.0.1:17891")
	t.Setenv("ZFVOICE_PIPE_NAME", "")
	cfg, err := Load()
	if err != nil {
		t.Fatalf("Load() error = %v", err)
	}
	if cfg.ListenAddr != "127.0.0.1:17891" {
		t.Fatalf("ListenAddr = %q", cfg.ListenAddr)
	}
}

func TestLoadRejectsNonLoopbackAddress(t *testing.T) {
	t.Setenv("ZFVOICE_LISTEN_ADDR", "0.0.0.0:17890")
	t.Setenv("ZFVOICE_PIPE_NAME", "")
	if _, err := Load(); err == nil {
		t.Fatal("Load() accepted a non-loopback address")
	}
}

func TestValidateListenAddr(t *testing.T) {
	tests := []struct {
		address string
		wantErr bool
	}{
		{"127.0.0.1:17890", false},
		{"[::1]:17890", false},
		{"localhost:17890", true},
		{"0.0.0.0:17890", true},
		{"192.168.1.10:17890", true},
		{"127.0.0.1:0", true},
		{"127.0.0.1:70000", true},
		{"not-an-address", true},
	}
	for _, tt := range tests {
		t.Run(tt.address, func(t *testing.T) {
			err := ValidateListenAddr(tt.address)
			if (err != nil) != tt.wantErr {
				t.Fatalf("ValidateListenAddr(%q) error = %v, wantErr %v", tt.address, err, tt.wantErr)
			}
		})
	}
}

func TestEnvironmentOverrideIsRead(t *testing.T) {
	const address = "127.0.0.1:17892"
	t.Setenv("ZFVOICE_LISTEN_ADDR", address)
	t.Setenv("ZFVOICE_PIPE_NAME", "")

	cfg, err := Load()
	if err != nil {
		t.Fatalf("Load() error = %v", err)
	}
	if cfg.ListenAddr != address {
		t.Fatalf("ListenAddr = %q, want %q", cfg.ListenAddr, address)
	}
}

func TestPipeNameEnvironmentAndValidation(t *testing.T) {
	custom := `\\.\pipe\ZFVoiceHost.Custom.Dev_1`
	if os.PathSeparator != '\\' {
		custom = "/tmp/zfvoice-custom-dev.sock"
	}
	t.Setenv("ZFVOICE_LISTEN_ADDR", "")
	t.Setenv("ZFVOICE_PIPE_NAME", custom)
	cfg, err := Load()
	if err != nil {
		t.Fatalf("Load() rejected custom IPC endpoint: %v", err)
	}
	if cfg.PipeName != custom {
		t.Fatalf("PipeName = %q, want %q", cfg.PipeName, custom)
	}

	// Excessively long endpoint strings must be rejected on both platforms.
	t.Setenv("ZFVOICE_PIPE_NAME", strings.Repeat("a", 300))
	if _, err := Load(); err == nil {
		t.Fatal("Load() accepted an excessively long IPC endpoint")
	}
}

func TestValidateOptionalSectionsDefaultsAndDataPlane(t *testing.T) {
	// A default config (health + IPC only) has no optional sections.
	if err := (Config{}).ValidateOptionalSections(); err != nil {
		t.Fatalf("empty config rejected: %v", err)
	}
	// A request-level rate limit without the data plane is a partial
	// configuration and must be rejected just like bandwidth limits.
	for _, cfg := range []Config{
		{DataUploadServerRequestsPerMinute: 10},
		{DataUploadChannelRequestsPerMinute: 10},
		{DataUploadUserRequestsPerMinute: 10},
		{DataDownloadServerRequestsPerMinute: 10},
		{DataDownloadChannelRequestsPerMinute: 10},
		{DataDownloadUserRequestsPerMinute: 10},
	} {
		if err := cfg.ValidateOptionalSections(); err == nil {
			t.Fatalf("request rate limit without data-plane configuration was accepted: %+v", cfg)
		}
	}

	valid := Config{
		DataListenAddr:    "0.0.0.0:8443",
		DataRootDir:       `C:\ZFVoice\data`,
		UploadTokenSecret: "0123456789abcdef0123456789abcdef",
		DataTLSCertFile:   `C:\ZFVoice\tls\cert.pem`,
		DataTLSKeyFile:    `C:\ZFVoice\tls\key.pem`,
	}
	if err := valid.ValidateOptionalSections(); err != nil {
		t.Fatalf("valid data-plane config rejected: %v", err)
	}

	cases := []struct {
		name   string
		mutate func(*Config)
	}{
		{"missing listen addr", func(c *Config) { c.DataListenAddr = "" }},
		{"bad listen port", func(c *Config) { c.DataListenAddr = "0.0.0.0:0" }},
		{"missing data root", func(c *Config) { c.DataRootDir = "" }},
		{"short upload secret", func(c *Config) { c.UploadTokenSecret = "too-short" }},
		{"missing tls cert", func(c *Config) { c.DataTLSCertFile = "" }},
		{"missing tls key", func(c *Config) { c.DataTLSKeyFile = "" }},
		{"negative upload bps", func(c *Config) { c.DataUploadBytesPerSecond = -1 }},
		{"negative download bps", func(c *Config) { c.DataDownloadBytesPerSecond = -1 }},
		{"negative upload server requests per minute", func(c *Config) { c.DataUploadServerRequestsPerMinute = -1 }},
		{"negative upload channel requests per minute", func(c *Config) { c.DataUploadChannelRequestsPerMinute = -1 }},
		{"negative upload user requests per minute", func(c *Config) { c.DataUploadUserRequestsPerMinute = -1 }},
		{"negative download server requests per minute", func(c *Config) { c.DataDownloadServerRequestsPerMinute = -1 }},
		{"negative download channel requests per minute", func(c *Config) { c.DataDownloadChannelRequestsPerMinute = -1 }},
		{"negative download user requests per minute", func(c *Config) { c.DataDownloadUserRequestsPerMinute = -1 }},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			c := valid
			tc.mutate(&c)
			if err := c.ValidateOptionalSections(); err == nil {
				t.Fatalf("invalid data-plane config accepted: %+v", c)
			}
		})
	}
}

func TestValidateOptionalSectionsControlPlane(t *testing.T) {
	base := Config{
		ControlPlaneURL:  "https://control.example.com",
		EnrollmentToken:  "enroll-token",
		LiveKitPublicURL: "wss://voice.example.com",
	}
	if err := base.ValidateOptionalSections(); err != nil {
		t.Fatalf("valid control-plane config rejected: %v", err)
	}

	auth := Config{
		ControlPlaneURL:       "https://control.example.com",
		ControlPlaneServerID:  "0195f2a0-0000-7000-8000-000000000001",
		ControlPlaneHostToken: "host-token",
	}
	if err := auth.ValidateOptionalSections(); err != nil {
		t.Fatalf("valid pre-provisioned config rejected: %v", err)
	}

	cases := []struct {
		name string
		cfg  Config
	}{
		{"http control plane", Config{ControlPlaneURL: "http://control.example.com"}},
		{"control plane with path", Config{ControlPlaneURL: "https://control.example.com/api"}},
		{"control plane with query", Config{ControlPlaneURL: "https://control.example.com?x=1"}},
		{"credentials without control plane", Config{ControlPlaneServerID: "0195f2a0-0000-7000-8000-000000000001", ControlPlaneHostToken: "host-token"}},
		{"enrollment without control plane", Config{EnrollmentToken: "token"}},
		{"server id without host token", Config{ControlPlaneURL: "https://control.example.com", ControlPlaneServerID: "0195f2a0-0000-7000-8000-000000000001"}},
		{"host token without server id", Config{ControlPlaneURL: "https://control.example.com", ControlPlaneHostToken: "host-token"}},
		{"non-wss livekit url", Config{ControlPlaneURL: "https://control.example.com", EnrollmentToken: "token", LiveKitPublicURL: "https://voice.example.com"}},
		{"livekit url with query", Config{ControlPlaneURL: "https://control.example.com", EnrollmentToken: "token", LiveKitPublicURL: "wss://voice.example.com?secret=1"}},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			if err := tc.cfg.ValidateOptionalSections(); err == nil {
				t.Fatalf("invalid control-plane config accepted: %+v", tc.cfg)
			}
		})
	}
}

func TestValidateDataListenAddrAllowsPublicBind(t *testing.T) {
	for _, addr := range []string{"0.0.0.0:8443", "[::]:8443", "127.0.0.1:18443", "data.example.com:443"} {
		if err := ValidateDataListenAddr(addr); err != nil {
			t.Fatalf("ValidateDataListenAddr(%q) error = %v", addr, err)
		}
	}
	for _, addr := range []string{"", "8443", "0.0.0.0", "0.0.0.0:99999", "0.0.0.0:abc"} {
		if err := ValidateDataListenAddr(addr); err == nil {
			t.Fatalf("ValidateDataListenAddr(%q) accepted invalid address", addr)
		}
	}
}

// setValidDataPlaneEnv configures a complete, syntactically valid host data
// plane through environment variables and clears bandwidth limits.
func setValidDataPlaneEnv(t *testing.T) {
	t.Helper()
	t.Setenv("ZFVOICE_LISTEN_ADDR", "")
	t.Setenv("ZFVOICE_PIPE_NAME", "")
	t.Setenv("ZFVOICE_DATA_LISTEN_ADDR", "0.0.0.0:8443")
	t.Setenv("ZFVOICE_DATA_ROOT", t.TempDir())
	t.Setenv("ZFVOICE_UPLOAD_TOKEN_SECRET", strings.Repeat("s", 32))
	t.Setenv("ZFVOICE_DATA_TLS_CERT", `C://ZFVoice//tls//cert.pem`)
	t.Setenv("ZFVOICE_DATA_TLS_KEY", `C://ZFVoice//tls//key.pem`)
	t.Setenv("ZFVOICE_DATA_UPLOAD_BPS", "")
	t.Setenv("ZFVOICE_DATA_DOWNLOAD_BPS", "")
	for _, name := range rateLimitEnvNames {
		t.Setenv(name, "")
	}
}

var rateLimitEnvNames = []string{
	"ZFVOICE_DATA_UPLOAD_SERVER_REQUESTS_PER_MINUTE",
	"ZFVOICE_DATA_UPLOAD_CHANNEL_REQUESTS_PER_MINUTE",
	"ZFVOICE_DATA_UPLOAD_USER_REQUESTS_PER_MINUTE",
	"ZFVOICE_DATA_DOWNLOAD_SERVER_REQUESTS_PER_MINUTE",
	"ZFVOICE_DATA_DOWNLOAD_CHANNEL_REQUESTS_PER_MINUTE",
	"ZFVOICE_DATA_DOWNLOAD_USER_REQUESTS_PER_MINUTE",
}

func TestLoadParsesDataPlaneBandwidthLimits(t *testing.T) {
	setValidDataPlaneEnv(t)
	t.Setenv("ZFVOICE_DATA_UPLOAD_BPS", "1048576")
	t.Setenv("ZFVOICE_DATA_DOWNLOAD_BPS", " 524288 ")

	cfg, err := Load()
	if err != nil {
		t.Fatalf("Load() error = %v", err)
	}
	if cfg.DataUploadBytesPerSecond != 1048576 {
		t.Fatalf("DataUploadBytesPerSecond = %d, want 1048576", cfg.DataUploadBytesPerSecond)
	}
	if cfg.DataDownloadBytesPerSecond != 524288 {
		t.Fatalf("DataDownloadBytesPerSecond = %d, want 524288", cfg.DataDownloadBytesPerSecond)
	}

	// Explicit zero disables shaping and is a valid value.
	t.Setenv("ZFVOICE_DATA_UPLOAD_BPS", "0")
	t.Setenv("ZFVOICE_DATA_DOWNLOAD_BPS", "0")
	cfg, err = Load()
	if err != nil {
		t.Fatalf("Load() with zero bandwidth error = %v", err)
	}
	if cfg.DataUploadBytesPerSecond != 0 || cfg.DataDownloadBytesPerSecond != 0 {
		t.Fatalf("zero bandwidth parsed as upload=%d download=%d", cfg.DataUploadBytesPerSecond, cfg.DataDownloadBytesPerSecond)
	}

	for _, bad := range []string{"-1", "1.5", "abc", "9223372036854775808"} {
		t.Run("invalid "+bad, func(t *testing.T) {
			setValidDataPlaneEnv(t)
			t.Setenv("ZFVOICE_DATA_UPLOAD_BPS", bad)
			if _, err := Load(); err == nil {
				t.Fatalf("Load() accepted invalid ZFVOICE_DATA_UPLOAD_BPS=%q", bad)
			}
			setValidDataPlaneEnv(t)
			t.Setenv("ZFVOICE_DATA_DOWNLOAD_BPS", bad)
			if _, err := Load(); err == nil {
				t.Fatalf("Load() accepted invalid ZFVOICE_DATA_DOWNLOAD_BPS=%q", bad)
			}
		})
	}
}

func TestDataPlaneBandwidthRequiresDataPlane(t *testing.T) {
	setValidDataPlaneEnv(t)
	for _, name := range []string{"ZFVOICE_DATA_LISTEN_ADDR", "ZFVOICE_DATA_ROOT", "ZFVOICE_UPLOAD_TOKEN_SECRET", "ZFVOICE_DATA_TLS_CERT", "ZFVOICE_DATA_TLS_KEY"} {
		t.Setenv(name, "")
	}
	t.Setenv("ZFVOICE_DATA_UPLOAD_BPS", "1024")
	if _, err := Load(); err == nil {
		t.Fatal("Load() accepted ZFVOICE_DATA_UPLOAD_BPS without data-plane configuration")
	}
	t.Setenv("ZFVOICE_DATA_UPLOAD_BPS", "")
	t.Setenv("ZFVOICE_DATA_DOWNLOAD_BPS", "1024")
	if _, err := Load(); err == nil {
		t.Fatal("Load() accepted ZFVOICE_DATA_DOWNLOAD_BPS without data-plane configuration")
	}
}

func TestLoadAppliesDefaultRequestRateLimitsOnlyWithDataPlane(t *testing.T) {
	// Without a data plane, unset rate-limit variables stay zero so an
	// optional section that is not configured validates as empty.
	t.Setenv("ZFVOICE_LISTEN_ADDR", "")
	t.Setenv("ZFVOICE_PIPE_NAME", "")
	for _, name := range []string{"ZFVOICE_DATA_LISTEN_ADDR", "ZFVOICE_DATA_ROOT", "ZFVOICE_UPLOAD_TOKEN_SECRET", "ZFVOICE_DATA_TLS_CERT", "ZFVOICE_DATA_TLS_KEY"} {
		t.Setenv(name, "")
	}
	for _, name := range rateLimitEnvNames {
		t.Setenv(name, "")
	}
	cfg, err := Load()
	if err != nil {
		t.Fatalf("Load() without data plane error = %v", err)
	}
	if cfg.DataUploadServerRequestsPerMinute != 0 || cfg.DataUploadChannelRequestsPerMinute != 0 || cfg.DataUploadUserRequestsPerMinute != 0 ||
		cfg.DataDownloadServerRequestsPerMinute != 0 || cfg.DataDownloadChannelRequestsPerMinute != 0 || cfg.DataDownloadUserRequestsPerMinute != 0 {
		t.Fatalf("unconfigured data plane got rate limits %+v", cfg)
	}

	// With the data plane enabled, unset variables receive documented defaults.
	setValidDataPlaneEnv(t)
	cfg, err = Load()
	if err != nil {
		t.Fatalf("Load() with data plane error = %v", err)
	}
	if cfg.DataUploadServerRequestsPerMinute != defaultDataUploadServerRequestsPerMinute ||
		cfg.DataUploadChannelRequestsPerMinute != defaultDataUploadChannelRequestsPerMinute ||
		cfg.DataUploadUserRequestsPerMinute != defaultDataUploadUserRequestsPerMinute ||
		cfg.DataDownloadServerRequestsPerMinute != defaultDataDownloadServerRequestsPerMinute ||
		cfg.DataDownloadChannelRequestsPerMinute != defaultDataDownloadChannelRequestsPerMinute ||
		cfg.DataDownloadUserRequestsPerMinute != defaultDataDownloadUserRequestsPerMinute {
		t.Fatalf("default rate limits = upload %d/%d/%d download %d/%d/%d", cfg.DataUploadServerRequestsPerMinute, cfg.DataUploadChannelRequestsPerMinute, cfg.DataUploadUserRequestsPerMinute, cfg.DataDownloadServerRequestsPerMinute, cfg.DataDownloadChannelRequestsPerMinute, cfg.DataDownloadUserRequestsPerMinute)
	}
	// Defaults must keep the three dimensions distinct so the server bucket,
	// which sees every request, does not mask the per-channel/user buckets.
	if !(cfg.DataUploadServerRequestsPerMinute > cfg.DataUploadChannelRequestsPerMinute &&
		cfg.DataUploadChannelRequestsPerMinute > cfg.DataUploadUserRequestsPerMinute) {
		t.Fatalf("upload defaults are not ordered server > channel > user: %d/%d/%d", cfg.DataUploadServerRequestsPerMinute, cfg.DataUploadChannelRequestsPerMinute, cfg.DataUploadUserRequestsPerMinute)
	}
	if !(cfg.DataDownloadServerRequestsPerMinute > cfg.DataDownloadChannelRequestsPerMinute &&
		cfg.DataDownloadChannelRequestsPerMinute > cfg.DataDownloadUserRequestsPerMinute) {
		t.Fatalf("download defaults are not ordered server > channel > user: %d/%d/%d", cfg.DataDownloadServerRequestsPerMinute, cfg.DataDownloadChannelRequestsPerMinute, cfg.DataDownloadUserRequestsPerMinute)
	}
}

func TestLoadParsesDataPlaneRequestRateLimits(t *testing.T) {
	setValidDataPlaneEnv(t)
	t.Setenv("ZFVOICE_DATA_UPLOAD_SERVER_REQUESTS_PER_MINUTE", "3000")
	t.Setenv("ZFVOICE_DATA_UPLOAD_CHANNEL_REQUESTS_PER_MINUTE", " 900 ")
	t.Setenv("ZFVOICE_DATA_UPLOAD_USER_REQUESTS_PER_MINUTE", "120")
	t.Setenv("ZFVOICE_DATA_DOWNLOAD_SERVER_REQUESTS_PER_MINUTE", "1500")
	t.Setenv("ZFVOICE_DATA_DOWNLOAD_CHANNEL_REQUESTS_PER_MINUTE", " 450 ")
	t.Setenv("ZFVOICE_DATA_DOWNLOAD_USER_REQUESTS_PER_MINUTE", "45")

	cfg, err := Load()
	if err != nil {
		t.Fatalf("Load() error = %v", err)
	}
	if cfg.DataUploadServerRequestsPerMinute != 3000 || cfg.DataUploadChannelRequestsPerMinute != 900 || cfg.DataUploadUserRequestsPerMinute != 120 ||
		cfg.DataDownloadServerRequestsPerMinute != 1500 || cfg.DataDownloadChannelRequestsPerMinute != 450 || cfg.DataDownloadUserRequestsPerMinute != 45 {
		t.Fatalf("parsed request limits = upload %d/%d/%d download %d/%d/%d", cfg.DataUploadServerRequestsPerMinute, cfg.DataUploadChannelRequestsPerMinute, cfg.DataUploadUserRequestsPerMinute, cfg.DataDownloadServerRequestsPerMinute, cfg.DataDownloadChannelRequestsPerMinute, cfg.DataDownloadUserRequestsPerMinute)
	}

	// Explicit zero disables that dimension instead of falling back to a
	// default; other dimensions keep their defaults independently.
	setValidDataPlaneEnv(t)
	t.Setenv("ZFVOICE_DATA_UPLOAD_USER_REQUESTS_PER_MINUTE", "0")
	t.Setenv("ZFVOICE_DATA_DOWNLOAD_CHANNEL_REQUESTS_PER_MINUTE", "0")
	cfg, err = Load()
	if err != nil {
		t.Fatalf("Load() with zero request limits error = %v", err)
	}
	if cfg.DataUploadUserRequestsPerMinute != 0 || cfg.DataDownloadChannelRequestsPerMinute != 0 {
		t.Fatalf("explicit zero limits = upload user %d download channel %d, want 0/0", cfg.DataUploadUserRequestsPerMinute, cfg.DataDownloadChannelRequestsPerMinute)
	}
	if cfg.DataUploadServerRequestsPerMinute != defaultDataUploadServerRequestsPerMinute ||
		cfg.DataUploadChannelRequestsPerMinute != defaultDataUploadChannelRequestsPerMinute ||
		cfg.DataDownloadServerRequestsPerMinute != defaultDataDownloadServerRequestsPerMinute ||
		cfg.DataDownloadUserRequestsPerMinute != defaultDataDownloadUserRequestsPerMinute {
		t.Fatalf("one-sided zero limits disturbed other defaults: %+v", cfg)
	}

	for _, name := range rateLimitEnvNames {
		for _, bad := range []string{"-1", "1.5", "abc", "9223372036854775808", "999999999999999999999"} {
			t.Run(name+"/"+bad, func(t *testing.T) {
				setValidDataPlaneEnv(t)
				t.Setenv(name, bad)
				if _, err := Load(); err == nil {
					t.Fatalf("Load() accepted invalid %s=%q", name, bad)
				}
			})
		}
	}
}

func TestDataPlaneRequestRateLimitRequiresDataPlane(t *testing.T) {
	for _, name := range rateLimitEnvNames {
		t.Run(name, func(t *testing.T) {
			setValidDataPlaneEnv(t)
			for _, clearName := range []string{"ZFVOICE_DATA_LISTEN_ADDR", "ZFVOICE_DATA_ROOT", "ZFVOICE_UPLOAD_TOKEN_SECRET", "ZFVOICE_DATA_TLS_CERT", "ZFVOICE_DATA_TLS_KEY"} {
				t.Setenv(clearName, "")
			}
			t.Setenv(name, "60")
			if _, err := Load(); err == nil {
				t.Fatalf("Load() accepted %s without data-plane configuration", name)
			}
			// Explicit zero only disables that dimension and is not a partial
			// configuration.
			t.Setenv(name, "0")
			if _, err := Load(); err != nil {
				t.Fatalf("explicit zero %s without data plane should be accepted: %v", name, err)
			}
		})
	}
}
