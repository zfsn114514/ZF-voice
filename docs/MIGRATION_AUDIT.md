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

- [ ] Room signaling and participant lifecycle.
- [ ] Microphone and output-device selection.
- [ ] Noise suppression.
- [ ] Echo cancellation.
- [ ] Automatic gain control.
- [ ] Push-to-talk.
- [ ] Per-user volume and mute.
- [ ] Voice activity detection and speaking indicators.
- [ ] Reconnection and device-loss behavior.

## 3. Chat and attachments

- [ ] Message schema and delivery behavior.
- [ ] Message retention and persistence (distinguish memory buffer from durable storage).
- [ ] Attachment upload/download paths.
- [ ] Supported file MIME types and extensions.
- [ ] File size limits.
- [ ] Magic-byte/content validation.
- [ ] Channel visibility and role authorization.
- [ ] Storage backend and retention/deletion semantics.

## 4. Channels and moderation

- [ ] Create/edit/delete channel.
- [ ] Public/private channel behavior.
- [ ] Password behavior and default state.
- [ ] Member allowlist behavior.
- [ ] Owner/admin/member role model.
- [ ] Kick, ban, and mute authorization.
- [ ] Existing global-admin assumptions that must become server-scoped.
- [ ] Audit log and moderation history.

## 5. Screen sharing and live streaming

- [ ] Screen/window capture.
- [ ] Resolution, frame rate, and bitrate controls.
- [ ] System audio capture.
- [ ] Viewer windows and independent playback.
- [ ] Live stream creation and lifecycle.
- [ ] Live-stream metadata and viewer count.
- [ ] Cross-server live directory requirements.
- [ ] Multi-stream layout, independent volume, full-screen, and picture-in-picture.

## 6. Admin and operations

- [ ] Existing admin pages and controls.
- [ ] User and invitation management.
- [ ] Server/channel settings.
- [ ] Audit events.
- [ ] File service deployment and authentication.
- [ ] Existing LiveKit scripts and configuration.
- [ ] Existing Worker/D1/KV bindings and migrations.
- [ ] Existing deployment documentation versus actual deployed behavior.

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

1. Inspect the complete `voice-realtime.js` route handlers for channel ownership, global-admin checks, and LiveKit token issuance.
2. Inspect `voice-room.js` in full for chat persistence, kick/mute enforcement, and legacy mesh signaling.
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
