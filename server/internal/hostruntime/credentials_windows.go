//go:build windows

package hostruntime

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"

	"github.com/zfsn114514/ZF-voice/server/internal/controlplane"
	"github.com/zfsn114514/ZF-voice/server/internal/secretstore"
)

// hostCredentialSecretName is the named DPAPI-protected file that stores the
// enrollment result ({serverId, hostToken, hostTokenExpiresAt}). It lives next
// to livekit.dpapi inside the SYSTEM/Administrators-only Secrets directory.
const hostCredentialSecretName = "host-credentials"

type dpapiHostCredentialStore struct{}

// newHostCredentialStore returns the production DPAPI-backed credential store
// for the Windows service. Console/dev runs and non-service modes use memory
// storage: DPAPI user-scope blobs are only readable by the LocalSystem service
// account that created them.
func newHostCredentialStore(serviceMode string) controlplane.CredentialStore {
	if serviceMode == "windows-service" {
		return dpapiHostCredentialStore{}
	}
	return controlplane.NewMemoryCredentialStore()
}

func (dpapiHostCredentialStore) Load(ctx context.Context) (controlplane.Credentials, bool, error) {
	if err := ctx.Err(); err != nil {
		return controlplane.Credentials{}, false, err
	}
	data, err := secretstore.LoadNamed(hostCredentialSecretName)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return controlplane.Credentials{}, false, nil
		}
		return controlplane.Credentials{}, false, fmt.Errorf("load protected host credentials: %w", err)
	}
	var creds controlplane.Credentials
	if err := json.Unmarshal(data, &creds); err != nil {
		return controlplane.Credentials{}, false, errors.New("decode protected host credentials: invalid encoding")
	}
	if !creds.Complete() {
		return controlplane.Credentials{}, false, errors.New("protected host credentials are incomplete")
	}
	return creds, true, nil
}

func (dpapiHostCredentialStore) Save(ctx context.Context, creds controlplane.Credentials) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	if !creds.Complete() {
		return errors.New("host credentials require both serverId and hostToken")
	}
	data, err := json.Marshal(creds)
	if err != nil {
		return errors.New("encode host credentials")
	}
	if err := secretstore.SaveNamed(hostCredentialSecretName, data); err != nil {
		return fmt.Errorf("persist protected host credentials: %w", err)
	}
	return nil
}
