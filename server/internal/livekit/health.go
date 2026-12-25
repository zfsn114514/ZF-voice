package livekit

import (
	"context"
	"errors"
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

// ProbeResult carries latency and a timeout classification so status reporting
// can distinguish a timed-out probe from an unhealthy HTTP response.
type ProbeResult struct {
	Latency  time.Duration
	TimedOut bool
	Err      error
}

// Probe performs one health check and reports its latency and timeout state.
func (p HealthProbe) Probe(ctx context.Context) ProbeResult {
	start := time.Now()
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
		return ProbeResult{Latency: time.Since(start), Err: fmt.Errorf("create LiveKit health request: %w", err)}
	}
	resp, err := client.Do(req)
	if err != nil {
		timedOut := errors.Is(ctx.Err(), context.DeadlineExceeded) || isHealthTimeout(err)
		return ProbeResult{
			Latency:  time.Since(start),
			TimedOut: timedOut,
			Err:      fmt.Errorf("LiveKit health endpoint unavailable: %w", err),
		}
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return ProbeResult{
			Latency: time.Since(start),
			Err:     fmt.Errorf("LiveKit health endpoint returned HTTP %d", resp.StatusCode),
		}
	}
	return ProbeResult{Latency: time.Since(start)}
}

// Check returns nil only when LiveKit reports HTTP 200 (node stats are fresh).
func (p HealthProbe) Check(ctx context.Context) error {
	return p.Probe(ctx).Err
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

func isHealthTimeout(err error) bool {
	var netErr net.Error
	return errors.As(err, &netErr) && netErr.Timeout()
}
