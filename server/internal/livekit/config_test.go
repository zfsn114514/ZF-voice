package livekit

import (
	"bytes"
	"strings"
	"testing"
)

func TestGenerateCredentialsProducesUniqueStrongValues(t *testing.T) {
	first, err := GenerateCredentials()
	if err != nil {
		t.Fatal(err)
	}
	second, err := GenerateCredentials()
	if err != nil {
		t.Fatal(err)
	}
	if len(first.APIKey) < 20 || len(first.APISecret) < 40 {
		t.Fatalf("generated credentials are too short: key=%d secret=%d", len(first.APIKey), len(first.APISecret))
	}
	if first == second {
		t.Fatal("two generated credential sets unexpectedly match")
	}
}

func TestDefaultServerConfigRender(t *testing.T) {
	credentials := Credentials{
		APIKey:    "ZFVOICE_TEST_KEY_123456",
		APISecret: "01234567890123456789012345678901",
	}
	rendered, err := DefaultServerConfig(credentials).Render()
	if err != nil {
		t.Fatal(err)
	}
	for _, expected := range []string{
		"port: 7880",
		"tcp_port: 7881",
		"port_range_start: 50000",
		"port_range_end: 60000",
		"use_external_ip: true",
		"turn:",
		"enabled: false",
		credentials.APIKey,
		credentials.APISecret,
	} {
		if !bytes.Contains(rendered, []byte(expected)) {
			t.Errorf("rendered config does not contain %q", expected)
		}
	}
}

func TestServerConfigRejectsUnsafeCredentials(t *testing.T) {
	cfg := DefaultServerConfig(Credentials{
		APIKey:    "ZFVOICE_TEST_KEY_123456",
		APISecret: "01234567890123456789012345678901\nturn:\n  enabled: true",
	})
	if _, err := cfg.Render(); err == nil {
		t.Fatal("Render() accepted line breaks in credentials")
	}
}

func TestServerConfigRejectsInvalidPortRange(t *testing.T) {
	cfg := DefaultServerConfig(Credentials{
		APIKey:    "ZFVOICE_TEST_KEY_123456",
		APISecret: strings.Repeat("s", 40),
	})
	cfg.UDPPortRangeStart = 60000
	cfg.UDPPortRangeEnd = 50000
	if _, err := cfg.Render(); err == nil {
		t.Fatal("Render() accepted invalid UDP range")
	}
}


func TestServerConfigRejectsTCPUDPPortCollision(t *testing.T) {
	cfg := DefaultServerConfig(Credentials{
		APIKey:    "ZFVOICE_TEST_KEY_123456",
		APISecret: strings.Repeat("s", 40),
	})
	cfg.TCPFallbackPort = 50001
	if _, err := cfg.Render(); err == nil {
		t.Fatal("Render() accepted TCP fallback port inside UDP media range")
	}
}
