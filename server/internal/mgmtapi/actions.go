// Package mgmtapi registers the host/LiveKit status actions on the protected
// local management IPC server and provides typed client helpers for them.
package mgmtapi

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"

	"github.com/zfsn114514/ZF-voice/server/internal/hoststatus"
	"github.com/zfsn114514/ZF-voice/server/internal/ipc"
)

// RegisterActions registers host.status and livekit.status on srv. Both actions
// require administrator privileges and accept no business parameters.
func RegisterActions(srv *ipc.Server, provider hoststatus.SnapshotProvider) error {
	if srv == nil {
		return errors.New("management IPC server is nil")
	}
	if provider == nil {
		return errors.New("status snapshot provider is nil")
	}

	hostHandler := func(ctx context.Context, _ ipc.PeerIdentity, params json.RawMessage) (any, error) {
		if err := validateEmptyParams(params); err != nil {
			return nil, err
		}
		snap := provider.Snapshot(ctx)
		hoststatus.NormalizeSnapshot(&snap)
		return snap, nil
	}
	liveKitHandler := func(ctx context.Context, _ ipc.PeerIdentity, params json.RawMessage) (any, error) {
		if err := validateEmptyParams(params); err != nil {
			return nil, err
		}
		snap := provider.Snapshot(ctx)
		hoststatus.NormalizeSnapshot(&snap)
		return snap.LiveKit, nil
	}

	if err := srv.RegisterAction(hoststatus.ActionHostStatus, ipc.ActionSpec{
		Handler:      hostHandler,
		RequireAdmin: true,
		Description:  "Five-dimension host and LiveKit status snapshot (no secrets)",
	}); err != nil {
		return err
	}
	return srv.RegisterAction(hoststatus.ActionLiveKitStatus, ipc.ActionSpec{
		Handler:      liveKitHandler,
		RequireAdmin: true,
		Description:  "LiveKit process and health status only (no secrets)",
	})
}

// GetHostStatus calls host.status over an authenticated IPC client.
func GetHostStatus(ctx context.Context, cli *ipc.Client) (hoststatus.StatusSnapshot, error) {
	var snap hoststatus.StatusSnapshot
	if cli == nil {
		return snap, errors.New("management IPC client is nil")
	}
	err := cli.Call(ctx, hoststatus.ActionHostStatus, map[string]any{}, &snap)
	return snap, err
}

// GetLiveKitStatus calls livekit.status over an authenticated IPC client.
func GetLiveKitStatus(ctx context.Context, cli *ipc.Client) (hoststatus.LiveKitStatus, error) {
	var lk hoststatus.LiveKitStatus
	if cli == nil {
		return lk, errors.New("management IPC client is nil")
	}
	err := cli.Call(ctx, hoststatus.ActionLiveKitStatus, map[string]any{}, &lk)
	return lk, err
}

func validateEmptyParams(params json.RawMessage) error {
	trimmed := bytes.TrimSpace(params)
	if len(trimmed) == 0 || bytes.Equal(trimmed, []byte("null")) {
		return nil
	}
	var fields map[string]json.RawMessage
	if err := json.Unmarshal(trimmed, &fields); err != nil || len(fields) != 0 {
		return &ipc.Error{Code: ipc.ErrBadRequest, Message: "status actions accept no parameters"}
	}
	return nil
}
