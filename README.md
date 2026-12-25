# ZFVoice

**A standalone cross-platform voice and community application derived from the existing ZFVoice implementation in [ZFSN](https://github.com/zfsn114514/ZFSN).**

This repository is the independent home of the new application: its source, documentation, version history, and releases. The original ZFSN website remains a separate project and is the functional baseline to preserve.

**Status:** requirements and architecture baseline. No production-ready release is available yet.

## Goals

- Native-feeling Windows and Android clients, interoperable with the existing web client.
- Preserve the established ZFVoice feature set; migration must not silently remove capabilities.
- Allow community owners to host and administer their own servers on Windows PCs.
- Use one LiveKit-based media architecture across web, Windows, and Android.
- Publish and version the application independently from ZFSN.

## Planned technology

| Area | Technology |
|---|---|
| Windows and Android clients | Flutter |
| Self-hosted server control service | Go |
| Real-time media | LiveKit SFU |
| Account, identity, discovery, control plane | Cloudflare Workers + D1 |
| Web compatibility | Existing web client, migrated to the shared LiveKit media architecture |

Cloudflare is a control-plane dependency, not a media relay. Clients should connect directly to the owner's server for real-time media whenever the network permits.

## Networking constraints

The current design uses UDP-first connectivity with ICE/STUN discovery and TCP fallback. **TURN is intentionally excluded from the current version.** Some symmetric NAT, CGNAT, and restrictive firewall environments may therefore be unable to connect. STUN and TCP fallback do not guarantee universal reachability.

## Feature preservation

The migration baseline includes existing accounts and third-party sign-in, voice processing and device controls, push-to-talk, text chat, file transfer (target maximum 5 GB per attachment), channel and member permissions, screen sharing, and moderation/admin behavior. The new product also includes cross-server live discovery and multi-stream viewing.

See [Development Specification](docs/DEVELOPMENT_SPEC.md) and [Migration Audit](docs/MIGRATION_AUDIT.md).

## Initial repository layout

This repository starts documentation-first. Source directories will be introduced with their implementation milestones rather than filled with placeholder code.

- docs/DEVELOPMENT_SPEC.md — product requirements and acceptance criteria.
- docs/ARCHITECTURE.md — system boundaries and communication paths.
- docs/MIGRATION_AUDIT.md — source audit and feature migration tracking.

## Development principles

1. Treat the existing ZFSN implementation as the behavior baseline; audit before replacing.
2. Keep this repository independent. Do not use ZFSN as the release target.
3. Preserve existing accounts and data through an explicit migration and identity-linking plan.
4. Enforce server-scoped ownership and permissions.
5. Be explicit about reachability limits in the no-TURN design.
6. Never commit secrets, signing keys, or private server credentials.

Build instructions will be added when the Flutter and Go skeletons are introduced and validated.
