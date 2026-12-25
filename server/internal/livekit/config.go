package livekit

import (
	"crypto/rand"
	"encoding/base32"
	"encoding/base64"
	"errors"
	"fmt"
	"strconv"
	"strings"
)

// Credentials contains the API key and secret used to sign LiveKit access tokens.
// Treat both values as secrets; never log or return them to an untrusted client.
type Credentials struct {
	APIKey    string
	APISecret string
}

// GenerateCredentials creates a cryptographically random LiveKit key pair.
func GenerateCredentials() (Credentials, error) {
	keyBytes := make([]byte, 16)
	secretBytes := make([]byte, 32)
	if _, err := rand.Read(keyBytes); err != nil {
		return Credentials{}, fmt.Errorf("generate LiveKit API key: %w", err)
	}
	if _, err := rand.Read(secretBytes); err != nil {
		return Credentials{}, fmt.Errorf("generate LiveKit API secret: %w", err)
	}
	return Credentials{
		APIKey:    strings.TrimRight(base32.StdEncoding.EncodeToString(keyBytes), "="),
		APISecret: base64.RawURLEncoding.EncodeToString(secretBytes),
	}, nil
}

// ServerConfig describes the single-node ZFVoice LiveKit configuration.
// TURN is deliberately disabled in the current product network design.
type ServerConfig struct {
	Credentials       Credentials
	UseExternalIP     bool
	UDPPortRangeStart uint16
	UDPPortRangeEnd   uint16
	TCPFallbackPort   uint16
}

// DefaultServerConfig creates the approved first-release network configuration.
func DefaultServerConfig(credentials Credentials) ServerConfig {
	return ServerConfig{
		Credentials:       credentials,
		UseExternalIP:     true,
		UDPPortRangeStart: 50000,
		UDPPortRangeEnd:   60000,
		TCPFallbackPort:   7881,
	}
}

// Render returns a LiveKit YAML configuration. It does not write the secret to
// disk; the caller must persist it only after applying platform-specific ACLs.
func (c ServerConfig) Render() ([]byte, error) {
	if len(c.Credentials.APIKey) < 16 || len(c.Credentials.APISecret) < 32 {
		return nil, errors.New("LiveKit API key or secret is too short")
	}
	if strings.ContainsAny(c.Credentials.APIKey+c.Credentials.APISecret, "\r\n") {
		return nil, errors.New("LiveKit credentials must not contain line breaks")
	}
	if c.UDPPortRangeStart == 0 || c.UDPPortRangeEnd < c.UDPPortRangeStart {
		return nil, errors.New("invalid LiveKit UDP port range")
	}
	if c.TCPFallbackPort == 0 || c.TCPFallbackPort == 7880 {
		return nil, errors.New("LiveKit TCP fallback port must be non-zero and distinct from the API port")
	}
	if c.TCPFallbackPort >= c.UDPPortRangeStart && c.TCPFallbackPort <= c.UDPPortRangeEnd {
		return nil, errors.New("LiveKit TCP fallback port must not overlap the UDP media range")
	}

	var b strings.Builder
	b.WriteString("port: 7880\n")
	b.WriteString("log_level: info\n")
	b.WriteString("rtc:\n")
	fmt.Fprintf(&b, "  tcp_port: %d\n", c.TCPFallbackPort)
	fmt.Fprintf(&b, "  port_range_start: %d\n", c.UDPPortRangeStart)
	fmt.Fprintf(&b, "  port_range_end: %d\n", c.UDPPortRangeEnd)
	fmt.Fprintf(&b, "  use_external_ip: %t\n", c.UseExternalIP)
	b.WriteString("keys:\n")
	fmt.Fprintf(&b, "  %s: %s\n", strconv.Quote(c.Credentials.APIKey), strconv.Quote(c.Credentials.APISecret))
	b.WriteString("turn:\n")
	b.WriteString("  enabled: false\n")
	return []byte(b.String()), nil
}
