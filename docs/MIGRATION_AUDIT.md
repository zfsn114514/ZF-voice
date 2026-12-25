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
