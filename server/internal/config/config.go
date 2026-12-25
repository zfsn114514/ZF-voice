package config

import "os"

const defaultListenAddr = "127.0.0.1:17890"

// Config contains non-secret host-service settings.
// Secrets and persistent server configuration will be added with the
// authenticated local IPC and Windows service design.
type Config struct {
	ListenAddr string
}

func Load() Config {
	addr := os.Getenv("ZFVOICE_LISTEN_ADDR")
	if addr == "" {
		addr = defaultListenAddr
	}
	return Config{ListenAddr: addr}
}
