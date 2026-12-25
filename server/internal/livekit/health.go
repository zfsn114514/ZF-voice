package livekit

import (
	"context"
	"fmt"
	"net"
	"net/http"
	"time"
)

const DefaultHealthURL = "http://127.0.0.1:7880/"

// HealthProbe checks the LiveKit server's built-in root health endpoint.
type HealthProbe struct {
	Client *http.Client
	URL    string
}

// Check returns nil only when LiveKit reports HTTP 200 (node stats are fresh).
func (p HealthProbe) Check(ctx context.Context) error {
	url := p.URL
	if url == "" {
		url = DefaultHealthURL
	}
	client := p.Client
	if client == nil {
		client = &http.Client{
			Timeout: 2 * time.Second,
			Transport: &http.Transport{
				DialContext: (&net.Dialer{Timeout: time.Second}).DialContext,
			},
		}
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, url, nil)
	if err != nil {
		return fmt.Errorf("create LiveKit health request: %w", err)
	}
	resp, err := client.Do(req)
	if err != nil {
		return fmt.Errorf("LiveKit health endpoint unavailable: %w", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return fmt.Errorf("LiveKit health endpoint returned HTTP %d", resp.StatusCode)
	}
	return nil
}

// WaitReady polls the LiveKit health endpoint until it becomes ready or the
// caller's context expires.
func (p HealthProbe) WaitReady(ctx context.Context, interval time.Duration) error {
	if interval <= 0 {
		interval = time.Second
	}
	ticker := time.NewTicker(interval)
	defer ticker.Stop()

	var lastErr error
	for {
		checkCtx, cancel := context.WithTimeout(ctx, 2*time.Second)
		lastErr = p.Check(checkCtx)
		cancel()
		if lastErr == nil {
			return nil
		}
		select {
		case <-ctx.Done():
			return fmt.Errorf("LiveKit did not become ready: %w (last check: %v)", ctx.Err(), lastErr)
		case <-ticker.C:
		}
	}
}
