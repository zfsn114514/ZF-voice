package controlplane

import (
	"context"
	"fmt"
	"sync"
	"time"
)

// Credentials are the host credentials obtained from POST /v1/servers/register.
// HostToken is a secret: it must only be given to a CredentialStore and to the
// control plane, never logged or written into status reasons.
type Credentials struct {
	ServerID           string    `json:"serverId"`
	HostToken          string    `json:"hostToken"`
	HostTokenExpiresAt time.Time `json:"hostTokenExpiresAt"`
}

// Complete reports whether both non-empty credential parts are present.
func (c Credentials) Complete() bool {
	return c.ServerID != "" && c.HostToken != ""
}

// CredentialStore persists host credentials across Manager runs.
//
// Implementations must be safe for concurrent use. Production implementations
// are expected to protect HostToken at rest (for example a DPAPI-protected
// file); this package only ships MemoryCredentialStore. Load returns ok=false
// when no credentials have been saved yet. Errors returned by a store should
// not embed the credentials.
type CredentialStore interface {
	Load(ctx context.Context) (creds Credentials, ok bool, err error)
	Save(ctx context.Context, creds Credentials) error
}

// MemoryCredentialStore is a concurrency-safe in-memory CredentialStore for
// tests and for callers that do not need persistence yet.
type MemoryCredentialStore struct {
	mu    sync.RWMutex
	creds Credentials
	has   bool
}

// NewMemoryCredentialStore returns an empty in-memory credential store.
func NewMemoryCredentialStore() *MemoryCredentialStore {
	return &MemoryCredentialStore{}
}

// Load returns the stored credentials, or ok=false when nothing was saved.
func (s *MemoryCredentialStore) Load(ctx context.Context) (Credentials, bool, error) {
	if err := ctx.Err(); err != nil {
		return Credentials{}, false, err
	}
	s.mu.RLock()
	defer s.mu.RUnlock()
	if !s.has {
		return Credentials{}, false, nil
	}
	return s.creds, true, nil
}

// Save stores a complete credential set, replacing any previous value. It
// rejects incomplete credentials without echoing them in the error.
func (s *MemoryCredentialStore) Save(ctx context.Context, creds Credentials) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	if !creds.Complete() {
		return fmt.Errorf("controlplane: credentials require both serverId and hostToken: %w", ErrInvalidArgument)
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	s.creds = creds
	s.has = true
	return nil
}
