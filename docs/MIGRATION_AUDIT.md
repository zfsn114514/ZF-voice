# Legacy ZFVoice Migration Audit

**Source:** https://github.com/zfsn114514/ZFSN  
**Target:** https://github.com/zfsn114514/ZF-voice  
**Status:** Checklist created; source-by-source audit not yet completed.

This document tracks legacy behavior that must be inspected and preserved. A feature is not marked complete based only on a README, an old deployment guide, or the presence of a UI element.

## Status legend

- [ ] Not inspected.
- [x] Inspected and documented.
- **Parity pending** means the target implementation still needs tests.

## 1. Authentication and identity

- [ ] Registration and login flows.
- [ ] Password hashing and password-change behavior.
- [ ] Cookie/session/token lifecycle.
- [ ] Verification and invitation flows.
- [ ] Guest identity and guest permissions.
- [ ] Google OAuth.
- [ ] GitHub OAuth.
- [ ] Steam sign-in and identity mapping.
- [ ] Avatar, nickname, and profile update behavior.
- [ ] Existing account migration and duplicate-identity handling.

## 2. Voice and audio

- [x] Room signaling and participant lifecycle — inspected in `src/voice-room.js`; see Section 16.
- [ ] Microphone and output-device selection.
- [ ] Noise suppression.
- [ ] Echo cancellation.
- [ ] Automatic gain control.
- [ ] Push-to-talk.
- [ ] Per-user volume and mute.
- [ ] Voice activity detection and speaking indicators.
- [ ] Reconnection and device-loss behavior.

## 3. Chat and attachments

- [x] Message schema and delivery behavior — transient room messages and broadcast flow inspected; see Sections 14 and 16.
- [x] Message retention and persistence — transient 100-message in-memory buffer verified; see Section 14.
- [x] Attachment upload/download paths — Worker and local service routes inspected; see Sections 12 and 19.
- [x] Supported file MIME types and extensions — legacy allowlist and frontend picker inspected; see Sections 12 and 18.
- [x] File size limits — legacy 8 MiB cap and new 5 GB target recorded; see Sections 12 and 18.
- [x] Magic-byte/content validation — legacy server-side signature checks inspected; see Section 12.
- [x] Channel visibility and role authorization — legacy visibility/role checks and gaps documented; see Section 16.
- [x] Storage backend and retention/deletion semantics — legacy KV/local storage behavior and missing cleanup lifecycle documented; see Sections 12 and 19.

## 4. Channels and moderation

- [x] Create/edit/delete channel — legacy owner/admin routes inspected; see Section 16.
- [x] Public/private channel behavior — legacy visibility and allowlist checks inspected; see Sections 16 and 17.
- [x] Password behavior and default state — optional channel password and join verification inspected; see Section 16.
- [x] Member allowlist behavior — legacy JSON allowlist checks inspected; see Section 16.
- [x] Owner/admin/member role model — legacy global-role implementation inspected; server-scoped migration required.
- [x] Kick, ban, and mute authorization — legacy global-role checks and mute-enforcement gap documented in Section 16.
- [x] Existing global-admin assumptions that must become server-scoped — see Section 16.
- [x] Audit log and moderation history — legacy audit endpoint inspected; persistent moderation state is absent; see Sections 16 and 20.

## 5. Screen sharing and live streaming

- [x] Screen/window capture — legacy getDisplayMedia path inspected; see Section 18.
- [x] Resolution, frame rate, and bitrate controls — UI and transport clamping inspected; see Section 18.
- [x] System audio capture — optional display audio path inspected; see Section 18.
- [x] Viewer windows and independent playback — one detachable popup and per-member volume inspected; multi-stream limitation documented in Section 18.
- [ ] Live stream creation and lifecycle.
- [ ] Live-stream metadata and viewer count.
- [ ] Cross-server live directory requirements.
- [ ] Multi-stream layout, independent volume, full-screen, and picture-in-picture.

## 6. Admin and operations

- [x] Existing admin pages and controls — `assets/js/admin-voice.js` and its API bindings inspected; see Section 21.
- [x] User and invitation management — legacy admin API routes inspected; see Section 20.
- [x] Server/channel settings — legacy Worker admin routes inspected; server-scoped redesign still required.
- [x] Audit events — legacy audit writer and read endpoint inspected; see Section 20.
- [x] File service deployment and authentication — Worker secret and Tunnel route inspected; see Section 19.
- [x] Existing LiveKit scripts and configuration — launcher, YAML, Windows firewall, tunnel and process lifecycle inspected; see Section 22.
- [x] Existing Worker/D1/KV bindings and core voice schema inspected; remaining deployment binding/script review is pending.
- [x] Existing deployment documentation versus actual deployed behavior — legacy guide and launcher reviewed; they describe an optional Cloudflare Tunnel + LiveKit mode, not the new target; see Section 22.

## 7. Required audit outputs

For every inspected feature, record source files and functions, current user-visible behavior, data/API dependencies, permission checks, storage and retention behavior, target implementation mapping, compatibility/migration risks, and test cases with parity results.

## 8. Known caution areas

- Historical deployment documentation may describe Cloudflare Realtime or TURN paths that are not part of the intended target.
- The target media architecture is LiveKit across web, Windows, and Android.
- TURN is excluded from the current target.
- Existing role checks may rely on a global administrator role; the new model must enforce server-scoped ownership.
- Existing message buffers must not be described as permanent chat history without verifying persistence.
- Existing file limits and formats must be confirmed from source code before they are carried forward or changed.

## 9. Completion gate

Do not declare migration complete until every applicable checklist item has a source reference, target mapping, and passing acceptance test or a clearly documented platform limitation approved by the project owner.


## 10. First-pass source findings (verified)

The following findings were checked directly against the current source files. They are documented as migration facts, not as completed target implementation.

### Authentication and identity — partial source audit

Sources: `src/voice-auth.js`, `src/voice-core.js`, `src/voice-social.js`.

- [x] Session identity is stored in a D1-backed `voice_sessions` table; the database stores a SHA-256 hash of the session token rather than the raw token.
- [x] The primary session cookie is HttpOnly. Cookie configuration uses SameSite=Lax and HTTPS-aware Secure behavior.
- [x] Remembered sessions are configured for 30 days; short sessions use a browser-session cookie with a 12-hour server-side expiry. The core module also defines legacy 7-day session handling and a 90-day absolute sliding-renewal ceiling.
- [x] Password records use PBKDF2-SHA512 through the shared library implementation. The source comments identify a 100,000-iteration Workers WebCrypto constraint; this must be re-evaluated for the new authentication service rather than blindly copied.
- [x] Google, GitHub, and Steam providers exist. Google uses OIDC authorization code + PKCE; GitHub uses OAuth App authorization code; Steam uses OpenID 2.0 `check_authentication` and does not require a Steam Web API key for sign-in.
- [x] First-time social sign-in can create a ZFVoice account and link the provider identity. Identity records use provider + provider subject as a composite key.
- [ ] Full account-linking, collision, recovery, and production migration paths still require end-to-end review and tests.

### Chat attachments — partial source audit

Source: `src/voice-auth.js`; room message handling in `src/voice-room.js`.

- [x] The upload size limit is 8 MiB.
- [x] The declared MIME allowlist includes JPEG, PNG, WebP, GIF, PDF, plain text, ZIP, legacy Word/Excel/PowerPoint, DOCX/XLSX/PPTX, MP3, and MP4.
- [x] The upload path performs server-side content-signature checks for the listed binary formats; plain text is accepted by MIME path.
- [x] The default storage path uses the existing Worker MEDIA KV binding. An optional local file service can be used when `VOICE_FILE_BASE` and `VOICE_FILE_SECRET` are configured.
- [x] Downloads are routed through Worker session and channel visibility checks; the source describes channelId-based isolation.
- [ ] The full file-service implementation, object key lifecycle, cleanup/retention, and maximum KV object/chunk behavior still need inspection.
- [ ] The client-side upload UX, progress, retry, preview, and download behavior still need a separate UI audit.

### Room signaling and message retention — partial source audit

Source: `src/voice-room.js`.

- [x] The legacy room runtime is a Cloudflare Durable Object using WebSocket Hibernation and serialized WebSocket attachments for member state.
- [x] The join response returns the latest 50 in-memory chat messages.
- [x] The room class initializes `chatMessages` as an in-memory array. This alone does not establish durable message history; persistence and eviction behavior require further inspection.
- [x] The legacy room signaling path includes a `signal` message for relaying peer SDP/ICE data, so the old mesh path must be removed from the new production media architecture.
- [ ] Complete message event handling, moderation broadcasts, member cleanup, and DO persistence behavior still need review.

### Legacy deployment documentation — verified architecture mismatch

Source: `docs/voice-deploy.md`.

- [x] The legacy deployment guide describes Cloudflare Worker + Durable Object + D1 + KV + Cloudflare Realtime SFU as the default production architecture.
- [x] It describes Cloudflare TURN as an optional media connectivity service.
- [x] It describes self-hosted LiveKit as an optional advanced mode, not the default.
- [x] This legacy deployment guide is not an authoritative deployment plan for the new project. The new project requirements supersede it: LiveKit is the unified media layer, each owner's Windows host runs its own LiveKit SFU, and TURN is excluded from the current version.
- [ ] Existing deployment scripts and configuration files still need a file-by-file review before deciding what can be reused.

### Security observations to preserve or improve

- [x] The source uses parameterized D1 queries in the inspected authentication paths.
- [x] The source comments specify Origin checks on write operations.
- [x] Room tickets are HMAC-signed, expire after five minutes, and are bound to a channel identifier in `voice-core.js`.
- [ ] The new design must replace global-admin assumptions with explicit server-scoped ownership and role checks. Every mutation endpoint must be audited for authorization at the service boundary.

## 11. Next audit targets

1. [x] Inspect the complete `voice-realtime.js` route handlers for channel ownership, global-admin checks, and LiveKit token issuance — see Section 16.
2. [x] Inspect `voice-room.js` in full for chat persistence, kick/mute enforcement, and legacy mesh signaling — see Sections 14 and 16.
3. Inspect frontend modules under `voice/` for the complete user-facing feature inventory and current UI/interaction behavior.
4. Inspect schema migrations and file-service scripts for data ownership, indexes, storage semantics, and cleanup behavior.
5. Convert each verified behavior into migration tests before replacing the legacy endpoint or media path.


## 12. Attachment audit — additional verified findings

Sources: `src/voice-auth.js`, `src/media.js`, `tools/voice-files/server.mjs`, and `wrangler.toml`.

- [x] The legacy chat upload route currently rejects files larger than 8 MiB and calls `file.arrayBuffer()`, loading the complete attachment into Worker memory before storage.
- [x] The optional local Node file service also has an 8 MiB cap and accumulates the complete request in an in-memory chunk array before writing it to disk.
- [x] The legacy local file service supports HTTP Range downloads, but its upload path is not resumable and is not designed for multi-gigabyte streams.
- [x] The legacy Worker MEDIA KV path uses 8 MiB object chunks for its generic media subsystem; this does not make KV an appropriate store for 5 GB chat attachments.
- [x] The generic media subsystem declares a 2 GiB object-size ceiling, separate from the chat route's 8 MiB limit. Its KV-backed chunking model and free-tier storage/write quotas are not a viable 5 GB chat attachment architecture.
- [x] The legacy local file service is reached through a Cloudflare Tunnel route. The new large-file design must not send multi-gigabyte request bodies through that path.
- [ ] Inspect the complete frontend attachment flow: accepted extensions, upload progress, retry behavior, preview, and download UX.
- [ ] Inspect all file-service routes and metadata lifecycle, including deletion, orphan cleanup, quotas, and access revocation.

### New-project decision: 5 GB attachments

- [x] Product requirement updated: maximum **5,000,000,000 bytes per attachment**.
- [x] The legacy 8 MiB cap is historical only and must not be copied into the new client/server.
- [ ] Implement direct HTTPS upload to the owning server with short-lived scoped upload authorization.
- [ ] Implement resumable chunk sessions, bounded memory streaming, SHA-256 integrity verification, temporary-file cleanup, atomic finalization, and Range downloads.
- [ ] Add per-server storage quotas and upload/download bandwidth enforcement.
- [ ] Test large uploads with interruption/resume, disk-full conditions, corrupted chunks, expired tokens, permission changes, and unauthorized cross-channel access.


## 13. First-pass web UI inventory (verified)

Sources: `voice/index.html` and `voice/voice.js`. This is a markup/code inventory; behavior-level parity testing is still pending.

- [x] The room UI contains channel navigation, member list, room status/quality, chat panel, unread indicators, and mobile chat controls.
- [x] The chat attachment picker currently advertises images, PDF, plain text and common text extensions, ZIP, legacy and OOXML Office formats, MP3, and MP4.
- [x] The share dialog exposes 480p through 4K resolution choices, frame-rate choices, bitrate, motion/detail content presets, and optional system/tab audio sharing. Effective values are capped by channel settings.
- [x] The screen-share viewer has a main video stage, a separate volume control, quality/status display, full-screen control, and a Picture-in-Picture action where the browser supports it.
- [x] Settings UI exposes input/output device selection, input volume, noise suppression, echo cancellation, automatic gain control, microphone activation threshold, voice-activation/PTT modes, configurable PTT shortcut, join/leave sounds, profile name/avatar, password change, and logout.
- [x] Per-member volume supports 0–300%; moderation UI exposes mute and kick actions.
- [x] The UI includes light/dark theme switching and a responsive mobile layout.
- [ ] Trace each control through its complete event handler and transport implementation; markup alone does not prove functional support on Windows/Android.
- [ ] Inventory all backend admin pages, server controls, live-stream lifecycle, and multi-window behavior. The current inspected page primarily exposes one screen-share stage and one Picture-in-Picture video element; this is not evidence of the requested multi-stream experience.

## 14. Message persistence — verified

Source: `src/voice-room.js`.

- [x] Chat messages are appended to the in-memory `chatMessages` array in the Durable Object instance.
- [x] The array is capped at 100 messages by removing the oldest item.
- [x] The inspected chat handler broadcasts new messages to currently connected room members; no durable chat-message table/write is present in that handler.
- [x] Therefore the legacy behavior must be treated as a transient recent-message buffer, not permanent chat history. The new project must explicitly define durable history, retention, export, and deletion behavior rather than silently claiming history compatibility.

## 15. Permission model — verified risk

Sources: `src/voice-room.js`, `src/voice-realtime.js`, and `schema/0003_voice.sql`.

- [x] The legacy room's WebSocket `kick` and `mute` message handlers authorize based on the global `me.role === "admin"` check.
- [x] The legacy schema has a global `voice_users.role` and channel-level `owner_id`; the inspected schema does not define the new server-scoped role model.
- [x] The legacy schema comments and fields describe Cloudflare-hosted channels as the default and LiveKit as optional self-hosted SFU configuration.
- [ ] Audit every HTTP route and Durable Object internal route for authorization before mapping it to the new server-owner/admin/member hierarchy.
- [ ] Replace global-role authorization with server- and channel-scoped policy checks in the new service. Never rely on hidden UI controls as authorization.


## 16. Realtime API and room runtime — deeper audit

Sources: `src/voice-realtime.js`, `src/voice-room.js`, and `src/voice-core.js`.

### Realtime API routes and authorization

- [x] The realtime module owns bootstrap, channel list/create/edit/delete, member snapshot, channel join, ICE configuration, SFU session/track operations, LiveKit token issuance, server connectivity test, and global-admin channel/server/kick/mute routes.
- [x] The legacy `requireAdmin` helper delegates to `adminContext`, which is a global administrator check. It is not a server-owner or server-scoped administrator policy.
- [x] The ordinary channel edit/delete route checks channel ownership or global admin. Channel deletion refuses while the room reports online members, then removes channel settings and SFU session records and closes the room.
- [x] The channel join route checks active login, Origin, rate limit, channel visibility/role scope, optional channel password, and current room capacity before returning a room ticket. It also creates a short-lived LiveKit token for self-hosted channels.
- [x] The join route currently invokes the same per-user rate limiter once before its parallel work and again inside the parallel Promise set. This double-counts a single join attempt and must be corrected in the replacement.
- [x] The `/api/voice/rtc/session` route checks login, Origin, rate limit, channel existence, and `canJoin`, but does not perform the channel-password check or the room-capacity check used by the regular join route. New session creation must use one shared authorization path.
- [x] The `/api/voice/rtc/livekit-token` route looks up a server by the supplied server ID and signs a token for the supplied channel ID, but does not verify that the user may join that channel or that the channel belongs to that server. This is a high-priority authorization flaw; do not reproduce this endpoint as written.
- [x] The `/api/voice/rtc/tracks` route verifies that the SFU session record belongs to the caller, but does not re-check current channel membership/permissions or whether the channel is still valid before forwarding track operations. The new design must define revocation and session expiry behavior.
- [x] The legacy LiveKit token grants room join, publish, subscribe, data publishing, and own-metadata update for one hour. The new service must issue narrowly scoped, short-lived tokens based on server/channel permissions and the intended publisher/subscriber role.
- [x] The legacy ICE helper can issue Cloudflare TURN credentials when configured. This is legacy behavior only; the new project's current no-TURN decision supersedes it.

### Server connectivity test and input validation

- [x] The authenticated `/api/voice/servers/test` endpoint performs a server-side HTTP fetch to a user-supplied host and port. The current host validation is not a sufficient SSRF defense: it does not establish a strict hostname/IP allowlist or block private, loopback, link-local, and other prohibited destination ranges after DNS resolution.
- [x] The new server connectivity test must avoid arbitrary server-side URL fetching, validate and normalize host/port input, reject prohibited address ranges, defend against DNS rebinding, and use bounded timeouts. Prefer a client-to-server challenge/health-check protocol where feasible.

### Admin and moderation API

- [x] The legacy admin channel/server listing and mutation routes are globally administrator-gated, not scoped to a server owner or server administrator.
- [x] The legacy kick/mute HTTP routes accept channel and target user IDs and dispatch commands to the room after the global-admin check. They do not independently establish a server-scoped moderation permission.
- [x] The legacy admin server deletion route reassigns associated channels to the Cloudflare backend before deleting the server record. The new project must instead define explicit server deletion, channel disposition, and data-retention confirmation behavior.
- [x] The legacy admin channel update path accepts a broad set of fields and normalizes some values, but the replacement must centralize validation, permission checks, audit logging, and transactional consistency.

### Durable Object room behavior

- [x] The room authenticates WebSocket connections with a signed room ticket bound to the channel. The ticket is verified before the connection is attached as a member.
- [x] A new connection for the same account closes an older connection in that room instance; member snapshots deduplicate by user ID and ignore connections whose last activity exceeds the three-minute timeout.
- [x] The room handles member state, profile updates, publication metadata, legacy SDP/ICE signaling relay, chat, ping/pong, kick, and mute messages.
- [x] Client-originated state updates can set the member's `mic`, `deaf`, `speaking`, `sharing`, and `ptt` flags. These are reported state, not trusted enforcement.
- [x] The mute path sets the target member's reported `mic` state to false and sends a `forcedMute` event, but the room does not persist a server-enforced mute restriction. A client can subsequently send another state update. The new media service must enforce mute at the authorization/publication layer, not merely update UI state.
- [x] The room's `pub` event accepts client-supplied session IDs and track names as bounded metadata. The new service must verify that publication metadata corresponds to a session and participant actually authorized by the server.
- [x] The legacy `signal` event relays client-provided signaling data to a target member. This is part of the old mesh architecture and must not be carried into the new LiveKit-only media path.
- [x] The chat handler limits text to 500 characters, applies a per-connection burst limit, and caps attachment metadata at 8 MiB. Messages are broadcast to connected room members and retained only in the in-memory 100-message buffer described above.
- [x] The internal room HTTP handlers for state, channel update, settings, kick, mute, notice, and close are reached through the Worker Durable Object binding in the inspected architecture. In the new Go service, equivalent internal control operations need authenticated local IPC or another explicit service-to-service trust boundary.

### Migration requirements derived from this audit

- [ ] Implement one shared channel authorization service for join, token issuance, SFU session creation, publication/subscription, and reconnect.
- [ ] Enforce server-scoped owner/admin/member permissions on every server and channel mutation.
- [ ] Implement persistent moderation state (including mute/ban where supported) and enforce it in the media authorization path.
- [ ] Bind every media token and publication to a validated server, channel, user, and capability set; support revocation when membership or permissions change.
- [ ] Replace the old mesh signaling relay with LiveKit-only media signaling.
- [ ] Replace arbitrary server-side host probing with an SSRF-resistant health-check design.
- [ ] Add concurrency-safe room capacity enforcement so simultaneous joins cannot exceed the configured maximum.
- [ ] Add tests for token/channel mismatch, private-channel password bypass, revoked permissions, forged publication metadata, mute bypass, and server-scoped moderation.


## 17. Legacy database schema — verified

Source: `schema/0003_voice.sql`.

- [x] `voice_users` stores a single global `role` (`user` or `admin`) and global account status. There is no server-membership or server-scoped role table in this migration.
- [x] `channels` stores `owner_id`, visibility, password hash, allowed-user JSON, join-role JSON, backend, optional `server_id`, and a per-channel maximum-user value. These fields do not provide a complete server ownership/administration model.
- [x] `self_hosted_servers` stores a host, port, TLS flag, screen host, a Worker secret-name reference, status, creator, and creation time. It does not store a server-scoped role/membership policy, server heartbeat history, resource limits, or server lifecycle state sufficient for the new Windows host manager.
- [x] `voice_sfu_sessions` records session ID, user ID, channel ID, kind, and creation time. It has no explicit expiry/revocation field in this migration.
- [x] There is no durable chat-message table in this migration, consistent with the transient room-buffer behavior found in `voice-room.js`.
- [x] There are no dedicated persistent moderation tables for bans, timeouts, or enforced mutes in this migration.
- [x] There are no live-stream publication/directory tables or multi-view session tables in this migration.
- [x] The inspected tables use application-managed relationships; the migration does not declare foreign-key constraints or cascading cleanup for the channel/server/session relationships.
- [x] The schema comments and defaults are explicitly Cloudflare-first, with self-hosted LiveKit described as optional. These comments describe the legacy deployment and must not be copied as the new product architecture.
- [ ] Design new migrations for server registry/ownership, server memberships and roles, channel membership policy, durable chat history and retention, moderation state, stream metadata/lifecycle, upload sessions and file metadata, host heartbeat/health, quotas, and audit events.
- [ ] Decide and test foreign-key/cascade strategy, indexes, transaction boundaries, data migration, and deletion semantics for every new relationship.

### Schema migration implications

The new project must not treat the legacy `voice_users.role` as sufficient authorization. A user may own one server, administer another, and be an ordinary member elsewhere. Server and channel permissions must be represented explicitly and enforced by the Go service and control plane. Existing global-admin status may be mapped to a carefully defined platform-operator capability, but must not silently grant ownership of every community server.


## 18. Frontend interaction and media transport — deeper audit

Sources: `voice/index.html`, `voice/voice.js`, and `voice/transport.js`.

### Client structure and room lifecycle

- [x] The web client loads separate authentication, transport, and room UI modules: `voice/auth.js`, `voice/transport.js`, and `voice/voice.js`.
- [x] The UI uses a transport abstraction with three legacy implementations: Cloudflare Realtime SFU, peer-to-peer Mesh fallback, and optional self-hosted LiveKit. The old production default is not the new project's architecture. The new application must use LiveKit as the single media layer and remove the Mesh/Cloudflare media fallback.
- [x] The join flow requests a channel ticket, opens a room WebSocket, creates the selected media transport, publishes audio, and registers reconnection, member, chat, settings, moderation, and media-state handlers.
- [x] The room WebSocket client includes ping/pong health checks, ticket refresh after expiry, wake/focus/network recovery, and retry/backoff behavior. These are important user-visible reliability behaviors to preserve and test.
- [x] The UI has race protection for rapid channel switching, cancels stale join sequences, closes old sockets before media cleanup, and invalidates in-flight statistics callbacks.
- [ ] Port and test the reconnect state machine on Windows and Android, including app suspension, network changes, token expiry, and repeated rapid channel switching.

### Audio processing and device controls

- [x] The client uses browser media APIs to enumerate input/output devices and request microphone capture with echo cancellation, noise suppression, automatic gain control, and channel-count/sample-rate constraints.
- [x] A Web Audio processing graph provides a 90 Hz high-pass filter, input gain, a configurable RMS voice gate, and an audio-level meter. The VAD updates speaking state and provides a no-input indicator.
- [x] Push-to-talk mode stores the configured keyboard code locally and toggles microphone transmission on keydown/keyup. The selected mode, threshold, shortcut, input/output device IDs, input volume, noise/echo/AGC settings, and join/leave sounds are stored in browser local storage.
- [x] Per-member playback volume is local to the client, persists by member ID, and supports 0–300% using Web Audio gain where available.
- [x] Device selection and processing are browser APIs/constraints, not proof of native Windows or Android device support. The Flutter clients need native device enumeration, routing, permissions, audio focus, Bluetooth, and lifecycle handling.
- [ ] Validate audio quality and feature parity on Windows and Android, including Bluetooth headset transitions, device removal, permission revocation, audio focus, backgrounding, and PTT focus-loss behavior.

### Screen sharing and viewing

- [x] Screen capture uses `getDisplayMedia`, with selectable resolution, frame rate, bitrate, content hint (motion/detail), and optional captured system/tab audio. The client and transport clamp requested settings against channel limits.
- [x] The client supports stopping a share when the capture track ends, remote screen-watch enable/disable, viewer quality requests, per-member screen audio/video volume, full-screen viewing, and browser Picture-in-Picture where supported.
- [x] The legacy UI opens a separate popup window for a selected remote sharer. Its state stores only one `screenWin` and one `screenWinId`; opening another sharer's screen replaces the existing window. This is not the requested two-or-more simultaneous independent stream windows.
- [x] The current HTML explicitly notes that iOS/iPadOS Safari cannot initiate screen sharing. Platform capability must be represented honestly in the new clients.
- [ ] Implement and test the new multi-stream viewer: at least two simultaneous streams, independent audio controls, detachable/resizable Windows windows, Android in-app floating playback, and native PiP where supported.

### Chat and attachment interaction

- [x] The chat composer supports Enter-to-send, Shift+Enter for a newline, a 500-character message limit, unread counts, mobile chat controls, and scroll-to-new-message behavior.
- [x] The attachment picker uploads one selected file at a time using a multipart POST to `/api/voice/files`. The client hard-codes the legacy 8 MiB maximum.
- [x] The legacy upload uses ordinary `fetch` and does not expose upload progress, chunk retry, resumable upload, or client-side resume state.
- [x] Images are displayed inline; other supported files are rendered as download links. The client does not implement a durable message-history browser or message search in the inspected room UI.
- [ ] Replace the legacy uploader with the new 5,000,000,000-byte resumable transfer protocol and add progress, pause/resume, retry, integrity status, and clear failure states.
- [ ] Decide whether the new chat composer supports multiple attachments per message; the legacy UI currently selects and sends one file at a time.

### Appearance and responsive behavior

- [x] The inspected legacy page provides light/dark theme switching, a responsive desktop/mobile layout, mobile channel/member drawers, a collapsible chat panel, and a browser theme-color update.
- [x] The legacy theme control is a two-mode light/dark toggle. It does not implement the new project's planned theme library, custom backgrounds, GIF/video backgrounds, animation controls, or GPU settings.
- [ ] Rebuild the theme system in the new application while preserving the old visual language and adding the explicitly requested customization capabilities.

### Frontend parity decisions

- [ ] Keep the web client interoperable with the same LiveKit server and token/permission model used by Windows and Android.
- [ ] Keep feature availability capability-driven rather than assuming that browser-only APIs exist on every native platform.
- [ ] Add acceptance tests for the legacy UI behaviors listed above and separate platform-specific tests for Flutter clients.


## 19. Legacy local attachment service — complete route review

Source: `tools/voice-files/server.mjs`.

- [x] The service binds to `127.0.0.1` and defaults to port 8791. Its documented legacy deployment exposes `/voice-files/*` through Cloudflare Tunnel, with a shared secret header between Worker and local service.
- [x] The `/health` route is handled before the shared-secret check and returns the local data directory and configured 8 MiB maximum. If the Tunnel route exposes this path, it discloses local filesystem path information without authentication; the new service health endpoint must expose only non-sensitive status and require an appropriate local/management trust boundary.
- [x] The upload route accepts an ID in a restricted hexadecimal format and writes to `<id>.bin`. It buffers all request chunks in memory, concatenates them, writes a temporary file, and renames it into place.
- [x] The service enforces an 8 MiB request cap but has no resumable/chunked upload protocol, per-server quota, bandwidth limit, or upload concurrency policy.
- [x] Uploading an existing ID can replace the existing file; the legacy service has no explicit immutable-object/collision policy.
- [x] The download route requires the shared secret, supports a single HTTP byte range, and streams the file from disk. It returns generic `application/octet-stream` content and does not provide a metadata-backed content disposition policy.
- [x] The inspected service has no delete route, metadata database, retention policy, orphan cleanup, or storage accounting.
- [ ] The new Go file service must implement authenticated metadata-backed upload sessions, collision-safe IDs, bounded streaming, resumable chunks, finalization/integrity checks, range downloads, deletion, expiry cleanup, quota accounting, and structured operational logs.


## 20. Account lifecycle and legacy administration API — deeper audit

Source: `src/voice-auth.js` (including `adminContext`, registration/login, profile/password, attachment routes, and `/api/voice/admin/*`).

### Legacy admin surface

- [x] The legacy admin API exposes global system settings, audit-log listing, invitation creation/list/use-history/deletion, user listing, user role/status/password changes, user deletion, channel/server management, and moderation actions across the voice modules.
- [x] Admin access is granted either by the site's existing `X-Admin-Token` or by a ZFVoice account whose global role is `admin`. This is a platform-wide legacy model, not the new server-scoped ownership model.
- [x] The audit endpoint returns the latest 100 events, and the audit writer records actor, action, target, JSON detail, timestamp, and client IP.
- [x] The user update route can change global role/status or reset a password. Password reset and account disable/ban delete the user's active sessions.
- [x] The legacy user deletion route removes sessions, invite-use records, and the user row. In the inspected handler it does not explicitly remove linked `voice_identities` or `voice_sfu_sessions` records; verify schema constraints and implement deliberate identity/session cleanup in the new account-deletion workflow.
- [x] The legacy user deletion route attempts to delete only `voice/avatars/<user-id>.webp`, while avatar upload accepts and stores `.jpg`, `.png`, or `.webp`. This can leave JPG/PNG avatar objects orphaned. The new implementation should delete the exact stored object key from the user's metadata.
- [x] The password-change route verifies the old password, validates and hashes the new password, preserves the current session, and deletes other sessions.
- [x] The account registration path consumes invite codes atomically, but user creation, avatar storage, and invite-use recording are not wrapped in one database transaction. The new account-creation flow must define rollback/compensation behavior for partial failures.
- [x] The ordinary attachment upload/download handlers check that a session exists and verify channel access. The legacy `currentUser` helper itself does not filter account status; route handlers must consistently require an active account. The new Go/control-plane middleware should centralize this check instead of relying on every handler to remember it.
- [ ] Review the actual legacy admin HTML/JS screens and map every visible control to these endpoints; backend API inspection alone does not complete the admin UI inventory.

### New-project account and operations requirements

- [ ] Define platform-operator privileges separately from server owner/admin/member roles.
- [ ] Define account deletion, provider-identity unlinking, avatar cleanup, session revocation, chat/file ownership handling, and audit retention.
- [ ] Make account creation and identity linking transaction-safe or implement tested compensating actions.
- [ ] Ensure disabled/banned accounts are rejected consistently by all API, WebSocket ticket, file, and media-token paths.
- [ ] Add tests for role demotion, account disable/ban, deletion with each avatar format, linked-provider cleanup, orphaned SFU sessions, and partial registration failure.


## 21. Legacy administrator UI — verified

Source: `assets/js/admin-voice.js`.

- [x] The legacy admin experience injects a dedicated “ZF语音” tab and management pane into the existing ZFSN admin interface; it is not a standalone server-owner console.
- [x] The panel includes invite-code creation/listing/revocation, user search and role/status/password/delete actions, registration/captcha/guest/private-channel policy, recent audit events, channel creation/edit/delete/reordering, audio codec settings, screen-share limits, and optional self-hosted SFU configuration.
- [x] The panel's request wrapper supports the site's global `X-Admin-Token` and same-origin voice-admin session path. The legacy interface is therefore coupled to the existing ZFSN admin shell and global-admin authentication.
- [x] The displayed operational summary is based on loaded channel/user/invite/server records. It is not a live host dashboard with Windows process/service status, CPU, RAM, disk, bandwidth, per-user traffic, host heartbeat, or server recovery controls.
- [x] The inspected panel has no cross-server live directory moderation, stream application approval queue, multi-stream viewer operations, or per-server role/member management.
- [ ] Rebuild the new administration experience around the Windows host service and server-scoped permissions. Preserve the legacy management capabilities where applicable, but do not carry over the injected ZFSN admin-shell dependency.


## 22. Legacy LiveKit host launcher and deployment configuration — verified

Sources: `tools/livekit/voice-media-server.mjs`, `tools/livekit/livekit.example.yaml`, `tools/livekit/start.bat`, `tools/livekit/start.ps1`, and `tools/livekit/README.md`.

### What the old launcher actually does

- [x] The launcher downloads the latest Windows AMD64 LiveKit Server release and Cloudflare `cloudflared` executable on first setup, generates an API key/secret pair, writes `livekit.yaml`, and creates local state/secret files.
- [x] The generated LiveKit configuration listens on port 7880, uses TCP 7881 as fallback, and defaults to a narrow UDP media range. The documented example's 50000–50001 range is an exclusive upper bound and therefore uses UDP 50000 only.
- [x] The old launcher starts LiveKit and Cloudflare Tunnel as child processes in a foreground Node.js process. Closing the console or sending Ctrl+C stops both processes.
- [x] The launcher uses a PID lock to avoid duplicate starts, polls the local HTTP endpoint for readiness, and has a manual `doctor` check. It does not install a Windows Service, configure automatic startup, supervise/restart crashed services, or provide a persistent management API.
- [x] The old launcher can create a temporary or named Cloudflare Tunnel for the LiveKit signaling/WSS endpoint. The media path still depends on direct UDP/TCP reachability; the tunnel does not carry the UDP media path.
- [x] Optional D1 synchronization writes the generated tunnel hostname back to the legacy `self_hosted_servers` record by invoking Wrangler from the old ZFSN project. This coupling must not exist in the new self-hosted server product.
- [x] The launcher stores LiveKit API credentials in local plaintext files such as `server.json`, `livekit.yaml`, and `worker-secrets.txt` (these are gitignored). The new installer/service must use protected local secret storage and never expose secrets in logs or UI.
- [x] The setup process selects the latest GitHub release and does not verify a pinned version, checksum, or publisher signature in the inspected code. The new installer needs a pinned/verified update and supply-chain policy.
- [x] The firewall helper attempts to add inbound UDP and TCP rules for any profile. It is not a complete least-privilege firewall policy and does not provide a polished privilege-elevation or rollback workflow.
- [x] The stop path kills the process listening on port 7880. This can terminate an unrelated process if the port is occupied; the new manager must stop only processes it owns and verify executable identity.
- [x] The old configuration's `use_external_ip: true` and port forwarding guidance assume direct public reachability. CGNAT and strict NAT limitations remain real without TURN; the new product must communicate these limitations.

### Reuse decision

- [x] LiveKit itself remains the selected media server, but the legacy Node launcher is not suitable as the new Windows server manager.
- [ ] Reimplement lifecycle management in Go: install/uninstall Windows Service, start/stop/restart, boot startup, health checks, crash recovery, controlled LiveKit child-process management, authenticated IPC, and clean upgrade/rollback.
- [ ] Pin supported LiveKit versions and verify downloaded artifacts before installation; define update rollback and compatibility policy.
- [ ] Replace Cloudflare Tunnel assumptions with the new direct-connect deployment contract. Do not route media through Cloudflare Workers or Tunnel. The current version still excludes TURN, so document direct-connect limitations.
- [ ] Store API credentials using Windows-protected storage (for example DPAPI-backed service secrets), restrict file/registry ACLs, and redact sensitive values from diagnostics.
- [ ] Design firewall rules narrowly for the selected LiveKit version and configured UDP/TCP ports; request elevation only when required and provide a clear rollback path.
- [ ] Replace port-based process killing with service identity/PID ownership checks and graceful shutdown.
- [ ] Build an owner-facing dashboard for service state, LiveKit health, online users, rooms, active streams, CPU, memory, disk, network throughput, and configured limits.


## 23. Live broadcast directory — legacy absence confirmed

Sources checked: `voice/index.html`, `voice/voice.js`, `voice/transport.js`, `src/voice-realtime.js`, `src/voice-room.js`, and `schema/0003_voice.sql`.

- [x] The inspected legacy product provides in-channel screen sharing, but no separate public live-broadcast directory or cross-server live-stream discovery feature.
- [x] The inspected legacy API and schema contain no stream application/approval workflow, persistent stream listing, cover/title metadata, stream viewer-count registry, or multi-stream viewing session model.
- [x] Therefore the requested cross-server live plaza, host application and owner approval, stream title/cover, viewer count, and multi-stream playback are new product capabilities—not legacy features that can be migrated by copying existing code.
- [ ] Design stream publication lifecycle and authorization: application, approval/rejection, go-live, heartbeat, offline detection, end, moderation, and retention.
- [ ] Define server-scoped ownership and visibility for public directory entries, plus abuse/reporting and privacy controls.
- [ ] Implement multi-stream subscriptions with independent audio gain and resource limits; test at least two simultaneous streams on Windows and Android.
