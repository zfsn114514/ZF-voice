package hoststatus

import (
	"context"
	"crypto/tls"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"strconv"
	"strings"
	"time"
)

const (
	// DefaultPublicProbeTimeout bounds one outbound HTTPS probe.
	DefaultPublicProbeTimeout = 3 * time.Second
	// MaxPublicProbeTimeout is the hard upper bound for a probe timeout.
	MaxPublicProbeTimeout = 5 * time.Second
	// MaxPublicProbeBody caps response body consumption for a probe.
	MaxPublicProbeBody = 4 * 1024
)

var (
	// CGNAT (RFC 6598) is not covered by netip.Addr.IsPrivate.
	cgnatPrefix = netip.MustParsePrefix("100.64.0.0/10")
	// Additional non-public IPv4 ranges excluded from outbound probes.
	thisNetworkPrefix = netip.MustParsePrefix("0.0.0.0/8")
	docNet1Prefix     = netip.MustParsePrefix("192.0.0.0/24")
	docNet2Prefix     = netip.MustParsePrefix("192.0.2.0/24")
	docNet3Prefix     = netip.MustParsePrefix("198.51.100.0/24")
	docNet4Prefix     = netip.MustParsePrefix("203.0.113.0/24")
	benchmarkPrefix   = netip.MustParsePrefix("198.18.0.0/15")
)

// ReachabilityConfig configures an SSRF-safe public HTTPS reachability probe.
type ReachabilityConfig struct {
	// URL is the host's advertised public HTTPS endpoint.
	URL string
	// Timeout defaults to 3s and is capped at 5s.
	Timeout time.Duration
	// LookupIPAddr overrides DNS resolution (primarily for tests).
	LookupIPAddr func(ctx context.Context, host string) ([]net.IPAddr, error)
	// DialContext overrides the final TCP dial and receives the pinned IP:port.
	// It is intended for tests that verify DNS rebinding protection.
	DialContext func(ctx context.Context, network, addr string) (net.Conn, error)
	// TLSClientConfig is an optional test hook for trusting local TLS fixtures.
	// ServerName is always enforced as the endpoint hostname.
	TLSClientConfig *tls.Config
}

// PublicChecker probes the host's public HTTPS endpoint without following
// redirects, without leaking credentials or query strings, and with pinned IP
// dialing to prevent DNS rebinding.
type PublicChecker struct {
	target  string // https://host:port only
	host    string
	port    string
	timeout time.Duration
	lookup  func(ctx context.Context, host string) ([]net.IPAddr, error)
	dialFn  func(ctx context.Context, network, addr string) (net.Conn, error)
	tlsCfg  *tls.Config
}

// NewPublicChecker validates the configured endpoint and returns a checker.
// DNS resolution and IP-range enforcement happen on each Check as well as for
// literal IP addresses at construction time.
func NewPublicChecker(cfg ReachabilityConfig) (*PublicChecker, error) {
	raw := strings.TrimSpace(cfg.URL)
	if raw == "" {
		return nil, errors.New("public endpoint URL is empty")
	}
	u, err := url.Parse(raw)
	if err != nil {
		return nil, fmt.Errorf("invalid public endpoint URL: %w", err)
	}
	if !strings.EqualFold(u.Scheme, "https") {
		return nil, errors.New("public endpoint URL must use https")
	}
	if u.User != nil {
		return nil, errors.New("public endpoint URL must not contain credentials")
	}
	host := u.Hostname()
	if host == "" {
		return nil, errors.New("public endpoint URL is missing a host")
	}
	normalizedHost := strings.ToLower(strings.TrimSuffix(host, "."))
	if normalizedHost == "localhost" || strings.HasSuffix(normalizedHost, ".localhost") {
		return nil, errors.New("public endpoint URL must not target localhost")
	}
	port := u.Port()
	if port == "" {
		port = "443"
	}
	portNum, err := strconv.Atoi(port)
	if err != nil || portNum < 1 || portNum > 65535 {
		return nil, errors.New("public endpoint URL has an invalid port")
	}
	if addr, err := netip.ParseAddr(host); err == nil {
		if isForbiddenPublicAddr(addr) {
			return nil, errors.New("public endpoint resolves to a disallowed network address")
		}
	}
	timeout := cfg.Timeout
	if timeout <= 0 {
		timeout = DefaultPublicProbeTimeout
	}
	if timeout > MaxPublicProbeTimeout {
		timeout = MaxPublicProbeTimeout
	}
	dialFn := cfg.DialContext
	if dialFn == nil {
		dialFn = (&net.Dialer{Timeout: timeout}).DialContext
	}
	lookup := cfg.LookupIPAddr
	if lookup == nil {
		lookup = (&net.Resolver{}).LookupIPAddr
	}
	return &PublicChecker{
		target:  "https://" + host + ":" + port,
		host:    host,
		port:    port,
		timeout: timeout,
		lookup:  lookup,
		dialFn:  dialFn,
		tlsCfg:  cfg.TLSClientConfig,
	}, nil
}

// Target returns a credential-free, query-free https://host:port label.
func (p *PublicChecker) Target() string { return p.target }

// PublicReachabilityStatus implements PublicReachabilitySource.
func (p *PublicChecker) PublicReachabilityStatus(ctx context.Context) PublicReachabilityStatus {
	return p.Check(ctx)
}

// Check performs one HTTPS probe against a pinned resolved IP while preserving
// the original hostname for TLS ServerName verification.
func (p *PublicChecker) Check(ctx context.Context) PublicReachabilityStatus {
	now := time.Now().UTC().Format(time.RFC3339Nano)
	result := PublicReachabilityStatus{
		State:     ReachabilityStateUnreachable,
		Reachable: false,
		CheckedAt: now,
		Target:    p.target,
	}

	pinned, err := p.resolvePinned(ctx)
	if err != nil {
		result.Reason = sanitizeReason(err.Error())
		return result
	}

	checkCtx, cancel := context.WithTimeout(ctx, p.timeout)
	defer cancel()

	tlsCfg := &tls.Config{MinVersion: tls.VersionTLS12}
	if p.tlsCfg != nil {
		tlsCfg = p.tlsCfg.Clone()
	}
	// Always validate the certificate against the original hostname, not the IP.
	tlsCfg.ServerName = p.host

	transport := &http.Transport{
		DialContext: func(dialCtx context.Context, network, _ string) (net.Conn, error) {
			// Ignore transport-supplied addr and dial the validated, pinned IP.
			addr := net.JoinHostPort(pinned[0].String(), p.port)
			return p.dialFn(dialCtx, network, addr)
		},
		TLSClientConfig:     tlsCfg,
		TLSHandshakeTimeout: p.timeout,
		DisableKeepAlives:   true,
	}
	client := &http.Client{
		Timeout:   p.timeout,
		Transport: transport,
		CheckRedirect: func(*http.Request, []*http.Request) error {
			return http.ErrUseLastResponse
		},
	}
	defer transport.CloseIdleConnections()

	req, err := http.NewRequestWithContext(checkCtx, http.MethodGet, p.target+"/", nil)
	if err != nil {
		result.Reason = sanitizeReason(err.Error())
		return result
	}
	resp, err := client.Do(req)
	if err != nil {
		if errors.Is(checkCtx.Err(), context.DeadlineExceeded) || isTimeoutError(err) {
			result.Reason = "public endpoint probe timed out"
			return result
		}
		if ctx.Err() != nil {
			result.Reason = "public endpoint probe was cancelled"
			return result
		}
		result.Reason = "public endpoint probe failed: " + sanitizeReason(err.Error())
		return result
	}
	defer resp.Body.Close()
	_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, MaxPublicProbeBody))

	if resp.StatusCode < 200 || resp.StatusCode > 299 {
		if resp.StatusCode >= 300 && resp.StatusCode <= 399 {
			result.Reason = fmt.Sprintf("public endpoint returned HTTP %d redirect; redirects are not followed", resp.StatusCode)
		} else {
			result.Reason = fmt.Sprintf("public endpoint returned HTTP %d", resp.StatusCode)
		}
		return result
	}
	result.State = ReachabilityStateReachable
	result.Reachable = true
	result.Reason = "HTTPS/TCP probe succeeded; this does not prove UDP media ports are reachable behind NAT/firewall (TURN is not enabled)"
	return result
}

func (p *PublicChecker) resolvePinned(ctx context.Context) ([]netip.Addr, error) {
	var candidates []string
	if addr, err := netip.ParseAddr(p.host); err == nil {
		candidates = []string{addr.String()}
	} else {
		records, err := p.lookup(ctx, p.host)
		if err != nil {
			return nil, errors.New("public endpoint hostname could not be resolved")
		}
		if len(records) == 0 {
			return nil, errors.New("public endpoint hostname resolved to no addresses")
		}
		for _, rec := range records {
			candidates = append(candidates, rec.IP.String())
		}
	}

	seen := make(map[netip.Addr]struct{}, len(candidates))
	pinned := make([]netip.Addr, 0, len(candidates))
	for _, candidate := range candidates {
		ip, err := netip.ParseAddr(candidate)
		if err != nil {
			return nil, errors.New("public endpoint resolved to an invalid IP address")
		}
		ip = ip.Unmap()
		if isForbiddenPublicAddr(ip) {
			return nil, errors.New("public endpoint resolved to a disallowed network address")
		}
		if _, dup := seen[ip]; !dup {
			seen[ip] = struct{}{}
			pinned = append(pinned, ip)
		}
	}
	if len(pinned) == 0 {
		return nil, errors.New("public endpoint resolved to no usable addresses")
	}
	return pinned, nil
}

// isForbiddenPublicAddr rejects any destination that could reach local,
// private, link-local, CGNAT, multicast, unspecified or reserved networks.
// IPv4-mapped IPv6 addresses are normalized before classification.
func isForbiddenPublicAddr(addr netip.Addr) bool {
	addr = addr.Unmap()
	if !addr.IsValid() || addr.Zone() != "" {
		return true
	}
	if addr.IsLoopback() || addr.IsPrivate() || addr.IsLinkLocalUnicast() ||
		addr.IsLinkLocalMulticast() || addr.IsUnspecified() || addr.IsMulticast() ||
		addr.IsInterfaceLocalMulticast() || cgnatPrefix.Contains(addr) ||
		thisNetworkPrefix.Contains(addr) || docNet1Prefix.Contains(addr) ||
		docNet2Prefix.Contains(addr) || docNet3Prefix.Contains(addr) ||
		docNet4Prefix.Contains(addr) || benchmarkPrefix.Contains(addr) {
		return true
	}
	return false
}

func isTimeoutError(err error) bool {
	var netErr net.Error
	return errors.As(err, &netErr) && netErr.Timeout()
}
