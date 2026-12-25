// LiveKit short-lived token route (contract docs/contracts/paths/livekit.yaml,
// docs/API_CONTRACT.md §2.5).
//
//   POST /v1/channels/:channelId/livekit-token  authenticated + Idempotency-Key
//
// Authorization is re-derived from server state on every call:
//   - the channel must exist, be active and belong to an active server;
//   - the caller must be an active, non-banned server member;
//   - private / password-protected / whitelist channels additionally require an
//     existing channel membership (join first), except server owner/admin
//     (moderators);
//   - muted members receive a token with canPublish=false (never trusted from
//     the client); banned users receive 403 and no token;
//   - TTL defaults to 600s, is capped at 900s and out-of-range values fail
//     validation (validation_error).
//
// Client input is restricted to optional `requestedTtlSeconds`; `identity`,
// `name`, `roomName` and capabilities are all derived server-side.

import { ApiError } from '../http/errors.js';
import {
  DEFAULT_LIVEKIT_TOKEN_TTL_SECONDS,
  MAX_LIVEKIT_TOKEN_TTL_SECONDS,
  liveKitRoomName,
  readLiveKitCredentials,
  signLiveKitToken,
} from '../auth/livekit.js';
import { requireServerMember, requireSession } from '../auth/sessions.js';
import { first, nowIso } from '../db/d1.js';
import {
  assertInteger,
  assertKnownKeys,
  assertUuid7,
  readJsonBodyWithRaw,
} from '../http/validate.js';
import { runIdempotent } from '../middleware/idempotency.js';
import { writeAuditLog } from '../audit.js';
import { channelToJson, findChannelMember, isFutureIso, loadChannelWithServer } from './channels.js';

const MIN_LIVEKIT_TOKEN_TTL_SECONDS = 60;
const WSS_URL_RE = /^wss:\/\/[^\s]+$/;

/** Parses and validates the optional token request body. */
function parseTokenRequestBody(body) {
  assertKnownKeys(body, 'body', ['requestedTtlSeconds']);
  let ttlSeconds = DEFAULT_LIVEKIT_TOKEN_TTL_SECONDS;
  if (Object.prototype.hasOwnProperty.call(body, 'requestedTtlSeconds')) {
    ttlSeconds = assertInteger(body.requestedTtlSeconds, 'body.requestedTtlSeconds', {
      min: MIN_LIVEKIT_TOKEN_TTL_SECONDS,
      max: MAX_LIVEKIT_TOKEN_TTL_SECONDS,
    });
  }
  return { ttlSeconds };
}

function parseIceServers(json) {
  if (typeof json !== 'string' || json.trim() === '') return [];
  try {
    const parsed = JSON.parse(json);
    return Array.isArray(parsed) ? parsed : [];
  } catch {
    return [];
  }
}

export function registerLiveKitRoutes(router, deps) {
  void deps;

  router.post('/v1/channels/:channelId/livekit-token', async (ctx) => {
    const session = await requireSession(ctx);
    ctx.rateLimit('livekit.token', { limit: 120, windowSeconds: 60, key: session.accountId });
    const channelId = assertUuid7(ctx.params.channelId, 'path.channelId');
    const { value, raw } = await readJsonBodyWithRaw(ctx.request);

    return runIdempotent(ctx, {
      scope: 'livekit.token',
      accountId: session.accountId,
      requestBody: raw,
      handler: async () => {
        const { ttlSeconds } = parseTokenRequestBody(value);
        const now = ctx.now();
        const nowText = nowIso(now);

        const channel = await loadChannelWithServer(ctx, channelId);
        if (!channel || channel.status === 'deleted' || channel.server_status === 'deleted') {
          throw ApiError.notFound('Channel not found');
        }
        if (channel.server_status !== 'active') {
          throw new ApiError('forbidden', 'Server is not active');
        }
        if (channel.status !== 'active') {
          throw new ApiError('forbidden', 'Channel is not active');
        }

        // Re-derive server role + ban status from server_memberships.
        const { membership } = await requireServerMember(ctx, channel.server_id, { session });
        const channelMember = await findChannelMember(ctx, channelId, session.accountId);
        const isModerator = membership.role === 'owner' || membership.role === 'admin';
        const needsChannelMembership =
          channel.visibility === 'private'
          || (channel.password_hash !== null && channel.password_hash !== undefined)
          || channel.whitelist_enabled === 1;

        if (!channelMember && needsChannelMembership && !isModerator) {
          throw new ApiError('forbidden', 'Join the channel before requesting a media token');
        }
        if (!channelMember && channel.max_members !== null && channel.max_members !== undefined) {
          const countRow = await first(
            ctx.db,
            'SELECT COUNT(*) AS c FROM channel_members WHERE channel_id = ?',
            channelId,
          );
          if (Number(countRow?.c ?? 0) >= Number(channel.max_members)) {
            throw new ApiError('forbidden', 'Channel is full');
          }
        }

        const { apiKey, apiSecret } = readLiveKitCredentials(ctx.env);
        const url = typeof channel.livekit_url === 'string' ? channel.livekit_url : '';
        if (!WSS_URL_RE.test(url)) {
          throw new ApiError('service_unavailable', 'Server LiveKit endpoint is not configured');
        }
        const iceServers = parseIceServers(channel.ice_servers_json);

        const muted = isFutureIso(membership.muted_until_at, nowText)
          || isFutureIso(channelMember?.muted_until_at, nowText);
        const canPublish = !muted;
        const canSubscribe = true;
        const canPublishData = canPublish;

        const roomName = liveKitRoomName(channel.server_id, channelId);
        const signed = await signLiveKitToken({
          apiKey,
          apiSecret,
          identity: session.accountId,
          name: session.displayName,
          roomName,
          canPublish,
          canSubscribe,
          canPublishData,
          ttlSeconds,
          now,
        });

        const body = {
          token: signed.token,
          url,
          roomName,
          serverId: channel.server_id,
          channelId,
          userId: session.accountId,
          canPublish,
          canSubscribe,
          canPublishData,
          canUpdateOwnMetadata: true,
          expiresAt: signed.expiresAt,
          issuedAt: nowText,
          iceServers,
        };

        await writeAuditLog(ctx, {
          actorAccountId: session.accountId,
          actor: { accountId: session.accountId, role: membership.role },
          action: 'livekit.token.issue',
          targetType: 'channel',
          targetId: channelId,
          serverId: channel.server_id,
          channelId,
          result: 'success',
          details: { ttlSeconds, canPublish, canSubscribe, channelVisibility: channelToJson(channel).visibility },
        });

        return { status: 200, body };
      },
    });
  });
}
