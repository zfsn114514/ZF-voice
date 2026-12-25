package hoststatus

import (
	"context"
	"crypto/tls"
	"errors"
	"net"
	"net/http"
	"net/http/httptest"
	"strconv"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

func testTLSConfig(server *httptest.Server) *tls.Config {
	transport, ok := server.Client().Transport.(*http.Transport)
	if !ok {
		panic("httptest client transport is not *http.Transport")
	}
	return &tls.Config{RootCAs: transport.TLSClientConfig.RootCAs}
}

// fixtureChecker builds a PublicChecker whose DNS result is a fixed public IP
// (so SSRF checks pass) and whose DialContext redirects to a local TLS fixture.
// This keeps the original hostname for TLS ServerName verification while
// allowing tests to assert the pinned IP:port passed to DialContext.
func fixtureChecker(t *testing.T, server *httptest.Server, rawURL string, timeout time.Duration, dialed *atomic.Value) *PublicChecker {
	t.Helper()
	host, portStr, err := net.SplitHostPort(strings.TrimPrefix(server.URL, "https://"))
	if err != nil {
		t.Fatal(err)
	}
	port, err := strconv.Atoi(portStr)
	if err != nil {
		t.Fatal(err)
	}
	if rawURL == "" {
		rawURL = "https://example.com:" + portStr + "/secret?key=1"
	}
	checker, err := NewPublicChecker(ReachabilityConfig{
		URL:     rawURL,
		Timeout: timeout,
		LookupIPAddr: func(context.Context, string) ([]net.IPAddr, error) {
			return []net.IPAddr{{IP: net.ParseIP("93.184.216.34")}}, nil
		},
		DialContext: func(ctx context.Context, network, addr string) (net.Conn, error) {
			if dialed != nil {
				dialed.Store(addr)
			}
			return (&net.Dialer{Timeout: time.Second}).DialContext(ctx, network, net.JoinHostPort(host, strconv.Itoa(port)))
		},
		TLSClientConfig: testTLSConfig(server),
	})
	if err != nil {
		t.Fatal(err)
	}
	return checker
}

func TestNewPublicCheckerRejectsUnsafeURLs(t *testing.T) {
	bad := []string{
		"",
		"http://voice.example.com/",
		"ftp://voice.example.com/",
		"https://user:pass@voice.example.com/",
		"https://localhost:8443/",
		"https://app.localhost/",
		"https://voice.example.com:99999/",
		"https://voice.example.com:abc/",
		"https://127.0.0.1/",
		"https://10.0.0.5/",
		"https://169.254.169.254/latest/meta-data/",
		"https://100.64.0.1/",
		"https://[::1]/",
		"https://[fc00::1]/",
		"https://[fe80::1]/",
		"https://[::ffff:127.0.0.1]/",
	}
	for _, raw := range bad {
		if _, err := NewPublicChecker(ReachabilityConfig{URL: raw}); err == nil {
			t.Errorf("NewPublicChecker(%q) succeeded, want rejection", raw)
		}
	}
}

func TestPublicCheckerRejectsAnyForbiddenResolvedIPWithoutDialing(t *testing.T) {
	cases := []struct {
		name string
		ips  []string
	}{
		{"loopback", []string{"93.184.216.34", "127.0.0.1"}},
		{"rfc1918", []string{"10.1.2.3"}},
		{"link-local", []string{"169.254.1.1"}},
		{"cgnat", []string{"100.64.0.1"}},
		{"ipv6-ula", []string{"fd00::1"}},
		{"ipv4-mapped-loopback", []string{"::ffff:127.0.0.1"}},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			var dials atomic.Int32
			checker, err := NewPublicChecker(ReachabilityConfig{
				URL: "https://voice.example.com:8443/path?token=secret",
				LookupIPAddr: func(context.Context, string) ([]net.IPAddr, error) {
					out := make([]net.IPAddr, 0, len(tc.ips))
					for _, s := range tc.ips {
						out = append(out, net.IPAddr{IP: net.ParseIP(s)})
					}
					return out, nil
				},
				DialContext: func(ctx context.Context, network, addr string) (net.Conn, error) {
					dials.Add(1)
					return nil, errors.New("unexpected dial")
				},
			})
			if err != nil {
				t.Fatalf("NewPublicChecker: %v", err)
			}
			got := checker.Check(context.Background())
			if got.Reachable || got.State != ReachabilityStateUnreachable {
				t.Fatalf("unexpected reachable result: %+v", got)
			}
			if dials.Load() != 0 {
				t.Fatalf("forbidden DNS result triggered %d dials", dials.Load())
			}
			if got.Target != "https://voice.example.com:8443" {
				t.Fatalf("Target = %q, want credential/query-free https://voice.example.com:8443", got.Target)
			}
			if strings.Contains(got.Reason, "token=secret") {
				t.Fatalf("reason leaked query string: %q", got.Reason)
			}
		})
	}
}

func TestPublicCheckerPinsResolvedIPAndValidatesTLSHostname(t *testing.T) {
	var gotServerName string
	server := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.TLS != nil {
			gotServerName = r.TLS.ServerName
		}
		w.WriteHeader(http.StatusOK)
	}))
	defer server.Close()
	_, portStr, err := net.SplitHostPort(strings.TrimPrefix(server.URL, "https://"))
	if err != nil {
		t.Fatal(err)
	}
	port, err := strconv.Atoi(portStr)
	if err != nil {
		t.Fatal(err)
	}

	var dialed atomic.Value
	checker := fixtureChecker(t, server, "", 0, &dialed)
	got := checker.Check(context.Background())
	if dialed.Load() != "93.184.216.34:"+portStr {
		t.Fatalf("dialed addr = %v, want pinned 93.184.216.34:%s", dialed.Load(), portStr)
	}
	if !got.Reachable || got.State != ReachabilityStateReachable {
		t.Fatalf("expected reachable result: %+v", got)
	}
	if gotServerName != "example.com" {
		t.Fatalf("TLS ServerName = %q, want example.com", gotServerName)
	}
	if got.Target != "https://example.com:"+portStr {
		t.Fatalf("Target = %q, want credential-free https://example.com:%d", got.Target, port)
	}
	if !strings.Contains(got.Reason, "does not prove UDP media ports") {
		t.Fatalf("reason must state UDP reachability limitation: %q", got.Reason)
	}
}

func TestPublicCheckerNeverFollowsRedirects(t *testing.T) {
	server := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		http.Redirect(w, r, "http://127.0.0.1:17890/secret", http.StatusFound)
	}))
	defer server.Close()
	checker := fixtureChecker(t, server, "", 0, nil)
	got := checker.Check(context.Background())
	if got.Reachable || !strings.Contains(got.Reason, "HTTP 302") || !strings.Contains(got.Reason, "not followed") {
		t.Fatalf("redirect must not be followed: %+v", got)
	}
}

func TestPublicCheckerHTTPStatusAndTimeout(t *testing.T) {
	cases := []struct {
		name string
		h    http.HandlerFunc
		want string
	}{
		{"service-unavailable", func(w http.ResponseWriter, _ *http.Request) {
			w.WriteHeader(http.StatusServiceUnavailable)
		}, "HTTP 503"},
		{"timeout", func(w http.ResponseWriter, _ *http.Request) {
			time.Sleep(300 * time.Millisecond)
			w.WriteHeader(http.StatusOK)
		}, "timed out"},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			server := httptest.NewTLSServer(tc.h)
			defer server.Close()
			checker := fixtureChecker(t, server, "", 60*time.Millisecond, nil)
			got := checker.Check(context.Background())
			if got.Reachable || got.State != ReachabilityStateUnreachable || !strings.Contains(got.Reason, tc.want) {
				t.Fatalf("got %+v, want unreachable with %q", got, tc.want)
			}
		})
	}
}
