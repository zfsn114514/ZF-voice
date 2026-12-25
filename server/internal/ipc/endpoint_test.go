package ipc_test

import (
	"context"
	"encoding/json"
	"testing"
	"time"

	"github.com/zfsn114514/ZF-voice/server/internal/ipc"
)

func TestDefaultEndpointIsValid(t *testing.T) {
	if err := ipc.ValidateEndpoint(ipc.DefaultEndpoint()); err != nil {
		t.Fatalf("DefaultEndpoint %q is invalid: %v", ipc.DefaultEndpoint(), err)
	}
	if err := ipc.ValidateEndpoint(""); err == nil {
		t.Fatal("empty endpoint should be rejected")
	}
}

func TestRequireAdminActionDefenseInDepth(t *testing.T) {
	// Custom Authorizer that admits a non-admin local peer at handshake so we can
	// verify action-level RequireAdmin enforcement independently.
	l := newTCPPeerListener(t)
	cfg := ipc.ServerConfig{
		Authorizer: func(peer ipc.PeerIdentity) error {
			if peer.UserSID == "" {
				return &ipc.Error{Code: ipc.ErrForbidden, Message: "empty sid"}
			}
			return nil
		},
	}
	s := startServer(t, cfg, l)
	handlerCalled := false
	if err := s.RegisterAction("test.write", ipc.ActionSpec{
		RequireAdmin: true,
		Handler: func(ctx context.Context, peer ipc.PeerIdentity, params json.RawMessage) (any, error) {
			handlerCalled = true
			return map[string]bool{"written": true}, nil
		},
	}); err != nil {
		t.Fatal(err)
	}

	// Non-admin peer admitted by custom Authorizer: ping succeeds, test.write denied.
	c, hr := helloRaw(t, l, ipc.PeerIdentity{UserSID: "S-1-5-21-123", IsAdmin: false, Elevated: false}, ipc.ProtocolVersion)
	if !hr.OK || hr.Session == "" {
		t.Fatalf("expected handshake OK for custom policy, got %+v", hr)
	}
	writeMsg(t, c, newRequest("req-1", 1, hr.Session))
	r1 := readResp(t, c)
	if !r1.OK {
		t.Fatalf("built-in ping should be allowed: %+v", r1)
	}

	writeMsg(t, c, apiRequestForTest("req-2", 2, hr.Session, "test.write"))
	r2 := readResp(t, c)
	if r2.OK || r2.Error == nil || r2.Error.Code != ipc.ErrForbidden {
		t.Fatalf("RequireAdmin action was not forbidden for non-admin peer: %+v", r2)
	}
	if handlerCalled {
		t.Fatal("RequireAdmin handler executed for non-admin principal")
	}

	// A non-elevated administrator flag must also fail RequireAdmin.
	c2, hr2 := helloRaw(t, l, ipc.PeerIdentity{UserSID: "S-1-5-21-124", IsAdmin: true, Elevated: false}, ipc.ProtocolVersion)
	if !hr2.OK {
		t.Fatalf("custom policy handshake failed: %+v", hr2)
	}
	writeMsg(t, c2, apiRequestForTest("req-filtered", 1, hr2.Session, "test.write"))
	r3 := readResp(t, c2)
	if r3.OK || r3.Error == nil || r3.Error.Code != ipc.ErrForbidden || handlerCalled {
		t.Fatalf("non-elevated admin passed RequireAdmin: %+v", r3)
	}
}

func TestRegisterActionValidation(t *testing.T) {
	s := ipc.NewServer(ipc.ServerConfig{})
	h := func(ctx context.Context, peer ipc.PeerIdentity, params json.RawMessage) (any, error) { return nil, nil }
	cases := []struct {
		name string
		spec ipc.ActionSpec
	}{
		{"", ipc.ActionSpec{Handler: h}},
		{"Has Space", ipc.ActionSpec{Handler: h}},
		{"Bad;Name", ipc.ActionSpec{Handler: h}},
		{"UPPER.case", ipc.ActionSpec{Handler: h}},
		{"valid.name", ipc.ActionSpec{}},
	}
	for _, tc := range cases {
		if err := s.RegisterAction(tc.name, tc.spec); err == nil {
			t.Fatalf("expected RegisterAction(%q) to fail", tc.name)
		}
	}
	if err := s.RegisterAction("valid.name", ipc.ActionSpec{Handler: h}); err != nil {
		t.Fatalf("valid action registration failed: %v", err)
	}
	if err := s.RegisterAction("valid.name", ipc.ActionSpec{Handler: h}); err == nil {
		t.Fatal("duplicate action name should be rejected")
	}
	if err := s.RegisterAction("ping", ipc.ActionSpec{Handler: h}); err == nil {
		t.Fatal("overriding built-in ping must be rejected")
	}
}

func apiRequestForTest(id string, seq uint64, session, action string) map[string]any {
	return map[string]any{
		"version":   ipc.ProtocolVersion,
		"type":      "request",
		"id":        id,
		"session":   session,
		"seq":       seq,
		"timestamp": time.Now().UTC().Format(time.RFC3339Nano),
		"action":    action,
	}
}

func readResp(t *testing.T, c interface{ Read([]byte) (int, error) }) rawResp {
	t.Helper()
	var r rawResp
	readMsg(t, c, &r)
	return r
}
