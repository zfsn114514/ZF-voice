# ZFVoice — Target Architecture

**Status:** Proposed target architecture based on confirmed product decisions. Items requiring validation must be proven before production rollout.

## 1. System overview

ZFVoice has three cooperating planes:

1. **Client plane:** Flutter Windows and Android applications plus the interoperable web client.
2. **Control plane:** Cloudflare Workers + D1 for identity, authorization, discovery, and directory metadata.
3. **Media and hosting plane:** Each owner-operated Windows server runs a Go management service and a LiveKit SFU.

Logical topology:

    Web client ───────────────┐
    Flutter Windows client ──┼── HTTPS control API ── Cloudflare Workers ── D1
    Flutter Android client ──┘

    Web / Windows / Android clients
             │
             └──── Direct WSS + media connection ──── LiveKit SFU
                                                       │
                                               Owner's Windows PC
                                                       │
                                               Go Windows Service
                                                       │
                                               Local config/state

The diagram describes logical boundaries. Exact endpoints and authentication handshakes remain subject to validation.

## 2. Control plane versus media plane

### Control plane

Cloudflare Workers + D1 are responsible for account identity and OAuth, server registration and discovery, channel directory and access metadata, server heartbeat and online state, authorization and short-lived LiveKit credentials, cross-server live-stream directory metadata, and user profile synchronization.

Cloudflare does not carry real-time media.

### Media plane

Each self-hosted server runs one LiveKit SFU instance. Web, Windows, and Android clients obtain the server endpoint and short-lived credentials from the control plane, then connect directly to that SFU.

The old Cloudflare SFU and mesh media paths are not part of the target production architecture.

## 3. Windows host processes

The Windows installation contains:

- Flutter desktop management/client application.
- Go control/management service installed as a Windows Service.
- LiveKit server executable and managed configuration.
- Required local state/configuration directories.

The Go service owns process lifecycle, health checks, configuration validation, registration, heartbeat, and resource reporting. LiveKit remains a separately supervised process.

The management UI communicates with the local Go service through a restricted local interface. This interface must not be exposed publicly by default.

Required service behavior:

- Starts automatically with Windows.
- Runs without an interactive user session.
- Continues after the UI closes.
- Supports controlled start/stop/restart/uninstall.
- Restarts a failed child process according to a bounded recovery policy.
- Preserves configuration and user data during upgrades.

The exact Windows service wrapper, IPC authentication, privilege boundary, installer, and upgrade/rollback mechanism require a prototype.

## 4. Direct connectivity policy

The current policy is UDP preferred, ICE/STUN candidate discovery and connectivity checks, TCP fallback, and no TURN.

This cannot guarantee connectivity for all NAT and firewall configurations. Symmetric NAT, some CGNAT paths, and restrictive enterprise networks may prevent direct connection. The client must distinguish discovery, signaling, and media connectivity failures where possible.

Do not assume Cloudflare Tunnel can forward ordinary UDP media. Do not enable Cloudflare proxying for a hostname expected to carry direct LiveKit media unless the specific transport is explicitly supported.

## 5. LiveKit deployment topology

Each owner-operated server has an independent LiveKit deployment and credentials. The control plane issues short-lived client credentials scoped to the appropriate server/room and permissions.

Production configuration must validate:

- WSS/API endpoint and TLS termination.
- UDP media port configuration.
- ICE/TCP fallback configuration.
- DNS/public DNS behavior where direct media requires it.
- IPv4 and IPv6 reachability.
- Router/firewall port forwarding.
- Credential rotation and server identity.

Historical port proposals are not authoritative. Use the chosen LiveKit version's deployment documentation and integration tests to freeze the actual port map.

## 6. Authorization boundaries

Authorization must be enforced server-side.

- A user can own at most one server.
- Server owners administer only their own server.
- Server administrators receive only explicitly granted server-scoped permissions.
- Channel permissions are scoped to their parent server.
- Guests may join public channels but cannot administer them.
- LiveKit tokens must be short-lived and least-privilege.

Control-plane directory data is not itself proof of authorization. Sensitive operations must validate identity and permissions.

## 7. Data ownership

The final storage split is not frozen.

Expected categories:

- **D1:** global account identity, OAuth links, server directory, public metadata, heartbeat state, and cross-server live directory.
- **Server-local storage:** server configuration, local operational state, and data that must remain under owner control.
- **File/object storage:** uploaded attachments and other large binary objects, subject to audited existing behavior and the selected storage design.

Before implementation, define retention, backup, deletion, migration, and offline behavior for each data class. Do not assume existing in-memory message buffers are durable chat history.

## 8. Client interoperability

All clients must agree on account and identity model, server discovery response, channel identifiers and authorization semantics, LiveKit room naming and token grants, chat and file metadata formats, live-directory schema, and version/capability negotiation.

Flutter and web clients may use different UI implementations, but they must share documented protocol contracts. The existing web client must be migrated deliberately rather than silently left on a legacy media path.

## 9. Observability and operations

The Go service should expose authenticated local health/metrics data for process state, connected users and active rooms, CPU and memory, network throughput, LiveKit process health, and registration/heartbeat state.

The control plane should mark stale heartbeats offline and allow a server to reappear after recovery. Monitoring must not expose private host metrics or local management APIs to unauthenticated users.

## 10. Architecture decision records

Record future material decisions under docs/architecture/decisions/, including Windows service wrapper and IPC, LiveKit ports and TLS topology, D1/server-local data ownership, OAuth account linking and migration, chat history and attachment persistence, and Android background media behavior.
