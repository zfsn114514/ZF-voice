# ZFVoice — Development Specification

**Version:** 1.0 (baseline)  
**Status:** Requirements baseline; technical validation and source audit remain open.

## 1. Product definition

ZFVoice is a new, independently published software project that turns the existing ZFVoice web application in [zfsn114514/ZFSN](https://github.com/zfsn114514/ZFSN) into a cross-platform product.

This is not a greenfield Discord clone and not merely a webview wrapper. The existing implementation is the functional and behavioral baseline. The new product must retain its established capabilities while adding native Windows and Android experiences and a self-hosted server model.

The original ZFSN website remains separate. This repository owns the new application's source, documentation, release history, and distribution artifacts.

## 2. Platforms

- **Windows:** Flutter desktop client and optional self-hosted server installation on the same PC.
- **Android:** Flutter client only; Android does not host a server.
- **Web:** Existing web experience remains interoperable with the new clients. Its media path must converge on the shared LiveKit architecture.

All three clients must be able to discover and join the same server/channel and communicate with one another.

## 3. Confirmed technology decisions

- Flutter for Windows and Android clients.
- Go for the self-hosted server control service.
- LiveKit SFU as the single media architecture across platforms.
- Cloudflare Workers + D1 for the control plane.
- GitHub Releases for application distribution and update artifacts.
- No TURN in the current version.
- No Cloudflare media relay and no Cloudflare Tunnel for ordinary UDP media traffic.

Do not reintroduce the legacy Cloudflare SFU or mesh media paths as alternate production architectures.

## 4. Accounts and identity

Retain compatibility with the existing account system and support Google, GitHub, and Steam sign-in.

Preserve existing registration/login and profile behavior, including profile synchronization across supported devices.

Guest users may join public channels and use permitted channel features, but cannot administer channels or servers.

Identity migration and account-linking rules must be designed before changing production authentication. Do not silently create duplicate accounts when OAuth identities overlap.

## 5. Server ownership and administration

- A user may create at most one server.
- A server owner administers only their own server and its channels.
- Server-scoped roles and authorization must prevent cross-server privilege escalation.
- Owners can configure maximum concurrent users, channel count, live-stream count, and per-user upload/download limits.
- The management panel shows online state, users, channels, streams, CPU, memory, and network throughput.
- Offline servers are marked offline and monitored for recovery.

### Windows service lifecycle

The Windows server installation must provide a user-friendly lifecycle without requiring command-line operation:

- Install and remove the service.
- Start, stop, and restart it from the application.
- Start automatically with Windows.
- Continue running after the management window closes.
- Run independently of an interactive desktop login.
- Recover from unexpected process termination.
- Manage the bundled Go control service and LiveKit process with explicit health checks.

The exact Windows service wrapper, privilege model, installer, signing, and upgrade strategy require implementation validation.

## 6. Channels and moderation

Preserve channel creation, editing and deletion; public and private channels; optional channel passwords (off by default); member allowlists; owner, administrator, and ordinary-member roles; and kick, ban, and mute operations.

Permissions must be scoped to the owning server. Guests may join public channels but cannot perform management actions.

## 7. Voice and audio

Preserve the existing feature set:

- Multi-user real-time voice.
- Noise suppression.
- Echo cancellation.
- Automatic gain control.
- Push-to-talk.
- Microphone and speaker device selection.
- Per-user volume and mute controls.
- Voice activity detection and speaking indicators.

Platform-specific audio behavior must be documented and tested. A feature is not preserved merely because a UI control exists; it must work.

## 8. Chat and file transfer

Preserve existing real-time text chat and file transfer, including validation and channel authorization behavior.

**New-project attachment limit: 5 GB (5,000,000,000 bytes) per file.** This supersedes the legacy 8 MiB limit. Large attachments must use resumable chunked uploads, server-side streaming to disk/object storage, integrity verification, and resumable/range-capable downloads. Do not buffer an entire multi-gigabyte file in Worker memory or proxy the full file through Cloudflare Workers, Cloudflare Tunnel, or KV.

The source audit must establish exact legacy supported file types, storage backends, retention behavior, and message persistence. The existing file-type allowlist is a migration baseline, not permission to silently narrow supported formats. Distinguish transient in-memory message buffers from durable chat history.

## 9. Screen sharing and live streaming

Preserve existing screen/window sharing, quality controls, system-audio capture where supported, and independent viewing windows.

### Cross-server live directory

The first release scope includes a directory of live streams across registered servers. Each listing shows its title, cover image, viewer count, and server/channel association.

Members request permission to stream; the server owner approves the request.

### Multi-stream viewing

Support two or more simultaneous streams, with independent volume, independent movable/resizable windows, full-screen mode, and picture-in-picture where supported.

Windows should support separate stream windows. Android should support in-app floating playback and native picture-in-picture where platform constraints permit.

## 10. Networking and media

All platforms use LiveKit. Each self-hosted server runs its own LiveKit SFU.

The control plane supplies server discovery data and short-lived connection credentials. Clients then connect directly to that server's LiveKit endpoint.

Current connectivity policy:

1. UDP preferred.
2. ICE/STUN candidate discovery and connectivity checks.
3. TCP fallback where supported.
4. TURN is not used in this version.

This is a deliberate reachability trade-off. Some symmetric NAT, CGNAT, and restrictive firewall combinations will fail. The application must report connection failure clearly and must not imply that STUN guarantees traversal.

Exact LiveKit ports, DNS records, TLS termination, IPv4/IPv6 support, and reverse-proxy configuration are engineering decisions to validate. Historical port suggestions are not final LiveKit settings.

## 11. Control plane

Cloudflare Workers + D1 provide account and identity operations, OAuth callbacks and account linking, server registration and discovery, channel directory metadata, server heartbeat and online status, authorization and short-lived LiveKit credentials, cross-server live directory metadata, and user profile synchronization.

The control plane does not relay voice, video, screen-share, or other real-time media.

Data ownership and persistence boundaries between D1, server-local storage, and file storage must be specified before implementation.

## 12. Appearance and help

Develop a new consistent theme and personalization system; the existing web appearance is not assumed to provide the required native theme system.

Planned capabilities include multiple themes, custom backgrounds, GIF and video backgrounds, animation effects, and a GPU acceleration setting enabled by default.

A help/tutorial entry point is opened by the user through a “?” button. Tutorials must not automatically pop up or be pushed.

## 13. Updates and distribution

- Publish independently through this repository's GitHub Releases.
- Automatically check for and download updates.
- Ask the user to confirm installation.
- Do not require Cloudflare R2 for release distribution.
- Keep client and server component compatibility explicit.
- Protect server data and configuration during upgrades.
- Android distribution/update behavior must respect Android platform rules.

## 14. Security

Use encrypted transport for control-plane and media connections. End-to-end encryption is not a requirement for the current scope.

Enforce server-scoped authorization on the server side; never trust client-side role flags. Use short-lived media credentials and protect server secrets. Do not commit secrets or production credentials. Preserve account ownership during migration.

## 15. Migration and audit requirements

Before replacing a legacy subsystem, audit its implementation and record its behavior, API/data dependencies, authorization rules, storage and retention behavior, platform assumptions, compatibility requirements, and tests proving feature parity.

The migration checklist belongs in MIGRATION_AUDIT.md. The initial audit must inspect the actual source tree, not rely solely on old README claims or previous summaries.

## 16. Acceptance criteria

A release candidate must demonstrate:

1. One account can sign in on Windows, Android, and Web.
2. All three platforms can join the same server and channel.
3. Cross-platform voice communication works.
4. Existing audio processing and device controls work.
5. Text chat and file transfer work with correct permissions.
6. Screen sharing works on supported platforms.
7. UDP-first connection and TCP fallback are exercised.
8. No-TURN limitations are surfaced honestly.
9. Server owners can administer only their own servers.
10. Windows server service runs independently of the UI and recovers after restart.
11. Server monitoring reports accurate state and resource use.
12. The live directory discovers streams across servers.
13. Multi-stream viewing works within platform limits.
14. Existing account identity and data survive migration.
15. Updates preserve server data and configuration.
16. Every audited legacy feature has a documented parity result.

## 17. Explicit exclusions and safeguards

- Do not remove existing ZFVoice functionality without explicit approval.
- Do not turn this repository into a subdirectory or release channel of ZFSN.
- Do not overwrite or disrupt the original website as part of this project.
- Do not add TURN to the current network design.
- Do not route media through Cloudflare Workers or Cloudflare Tunnel.
- Do not give a server owner authority over another owner's server.
- Do not add a friends system.
- Do not make Android a hosting platform.
- Do not delete or migrate production data before a tested migration plan exists.

## 18. Open technical validation items

- Exact LiveKit deployment ports and TLS/WSS topology.
- Direct connectivity across IPv4, IPv6, DDNS, NAT, and CGNAT environments without TURN.
- D1 versus server-local persistence boundaries.
- Existing account/OAuth identity linking, especially Steam.
- Windows service installation, elevation, signing, rollback, and recovery.
- Flutter LiveKit SDK parity and web interoperability.
- Android background audio and picture-in-picture limits.
- Existing chat persistence and file storage semantics.
- Cross-server stream discovery freshness and authorization.

These are engineering investigations, not reversals of confirmed product requirements.
