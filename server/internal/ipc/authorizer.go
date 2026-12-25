package ipc

const (
	LocalSystemSID   = "S-1-5-18"
	BuiltinAdminsSID = "S-1-5-32-544"
)

// PeerIdentity is derived from the operating system on each accepted connection.
// Zero values for IsSystem, IsAdmin and Elevated must never be treated as trusted.
type PeerIdentity struct {
	UserSID    string `json:"user_sid"`
	PID        uint32 `json:"pid"`
	ImagePath  string `json:"image_path,omitempty"`
	IsSystem   bool   `json:"is_system"`
	IsAdmin    bool   `json:"is_admin"`
	Elevated   bool   `json:"elevated"`
	AuthMethod string `json:"auth_method,omitempty"`
}

// Authorizer decides whether a peer principal may open a management session.
type Authorizer func(peer PeerIdentity) error

// LocalAdminPolicy grants access only to LocalSystem or elevated members of
// Builtin Administrators. Non-elevated filtered administrator tokens are denied.
func LocalAdminPolicy() Authorizer {
	return func(peer PeerIdentity) error {
		if peer.IsSystem {
			return nil
		}
		if peer.IsAdmin && peer.Elevated {
			return nil
		}
		return newError(ErrForbidden, "principal is not LocalSystem or an elevated member of Administrators")
	}
}

func isAdminPrincipal(peer PeerIdentity) bool {
	return peer.IsSystem || (peer.IsAdmin && peer.Elevated)
}
