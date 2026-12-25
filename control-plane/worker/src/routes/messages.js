// Chat message routes (contract docs/contracts/paths/chat.yaml, API §2.6).
//
//   GET    /v1/channels/:channelId/messages            authenticated (guest gap: Session required)
//   POST   /v1/channels/:channelId/messages            authenticated + Idempotency-Key
//   DELETE /v1/channels/:channelId/messages/:messageId author-or-admin
//
// Implementation notes / documented gaps:
//   - The contract marks list/post as `authenticated-or-guest`, but no guest
//     credential issuance endpoint or table is frozen yet. This module therefore
//     requires a valid user Session and never invents a guest token format.
//   - Channel visibility/role is always resolved from the channel's own
//     `server_id` row plus `server_memberships`; client supplied roles or
//     server ids are never trusted. Private channels additionally require a
//     `channel_members` row (server owner/admin may moderate), and
//     `whitelist_enabled` channels require a `channel_whitelist` row.
//   - Message idempotency uses `messages.idempotency_key_hash` =
//     sha256("messages:<channelId>:<Idempotency-Key>"). The partial unique index
//     `uq_messages_idempotency_hash(channel_id, idempotency_key_hash)` converges
//     concurrent duplicates. The same key with a different principal, content or
//     attachment set returns `409 idempotency_conflict`.
//   - Retention: `expires_at = created_at + 90 days` (DATA_MODEL default).

import { ApiError } from '../http/errors.js';
import {
  LIMITS,
  assertArray,
  assertKnownKeys,
  assertString,
  assertUuid7,
  isRfc3339Utc,
  isUuid7,
  parsePagination,
  readJsonBodyWithRaw,
  requireIdempotencyKey,
} from '../http/validate.js';
import { requireServerMember, resolveSession } from '../auth/sessions.js';
import { sha256Hex, uuidv7 } from '../auth/tokens.js';
import {
  addSecondsIso,
  all,
  decodeCursor,
  encodeCursor,
  first,
  isUniqueConstraintError,
  nowIso,
} from '../db/d1.js';
import { writeAuditLog } from '../audit.js';

const MESSAGE_POST_KEYS = ['content', 'attachmentIds'];
const MESSAGE_RETENTION_SECONDS = 90 * 86_400;

// ---------------------------------------------------------------------------
// Shared channel authorization (also imported by routes/uploads.js)
// ---------------------------------------------------------------------------

/**
 * Loads the channel by id (never trusting a client-supplied serverId) and
 * enforces server membership, ban state, private-channel membership and
 * whitelist rules.
 *
 * Returns `{ channel, server, membership }` or throws:
 *   - not_found  channel missing or soft-deleted;
 *   - forbidden  server inactive / not a member / banned / private channel or
 *                whitelist not satisfied.
 */
export async function requireChannelAccess(ctx, channelId, session) {
  const channel = await first(
    ctx.db,
    `SELECT id, server_id, visibility, whitelist_enabled, status, deleted_at
       FROM channels
      WHERE id = ?`,
    channelId,
  );
  if (!channel || channel.status === 'deleted' || channel.deleted_at !== null) {
    throw ApiError.notFound('Channel not found');
  }
  if (channel.status !== 'active') {
    throw new ApiError('forbidden', 'Channel is not active');
  }
  const { server, membership } = await requireServerMember(ctx, channel.server_id, { session });
  const moderator = membership.role === 'owner' || membership.role === 'admin';
  if (!moderator) {
    if (channel.visibility === 'private') {
      const joined = await first(
        ctx.db,
        `SELECT 1 AS present
           FROM channel_members
          WHERE server_id = ? AND channel_id = ? AND account_id = ?`,
        channel.server_id,
        channel.id,
        session.accountId,
      );
      if (!joined) throw new ApiError('forbidden', 'You are not a member of this private channel');
    }
    if (channel.whitelist_enabled) {
      const listed = await first(
        ctx.db,
        `SELECT 1 AS present
           FROM channel_whitelist
          WHERE server_id = ? AND channel_id = ? AND account_id = ?`,
        channel.server_id,
        channel.id,
        session.accountId,
      );
      if (!listed) throw new ApiError('forbidden', 'You are not on this channel whitelist');
    }
  }
  return { channel, server, membership };
}

// ---------------------------------------------------------------------------
// Projection / helpers
// ---------------------------------------------------------------------------

function toMessage(row, attachmentIds) {
  return {
    messageId: row.id,
    channelId: row.channel_id,
    serverId: row.server_id,
    senderId: row.sender_account_id,
    senderDisplayName: row.sender_display_name ?? 'Unknown',
    content: row.body,
    attachmentIds,
    createdAt: row.created_at,
    editedAt: row.edited_at ?? null,
    deletedAt: row.deleted_at ?? null,
  };
}

async function attachmentsByMessage(db, messageIds) {
  const map = new Map();
  if (messageIds.length === 0) return map;
  const placeholders = messageIds.map(() => '?').join(', ');
  const rows = await all(
    db,
    `SELECT message_id, id
       FROM attachment_metadata
      WHERE message_id IN (${placeholders}) AND status != 'deleted'
      ORDER BY message_id ASC, id ASC`,
    ...messageIds,
  );
  for (const row of rows) {
    if (!map.has(row.message_id)) map.set(row.message_id, []);
    map.get(row.message_id).push(row.id);
  }
  return map;
}

async function messageAttachmentIds(db, messageId) {
  const rows = await all(
    db,
    `SELECT id FROM attachment_metadata WHERE message_id = ? ORDER BY id ASC`,
    messageId,
  );
  return rows.map((row) => row.id);
}

function sameIdSet(left, right) {
  if (left.length !== right.length) return false;
  const a = [...left].sort();
  const b = [...right].sort();
  return a.every((value, index) => value === b[index]);
}

function validatePostMessageBody(body) {
  assertKnownKeys(body, 'body', MESSAGE_POST_KEYS);
  if (!Object.prototype.hasOwnProperty.call(body, 'content')) {
    throw ApiError.validation('body.content', 'is required');
  }
  const content = assertString(body.content, 'body.content', { min: 1, max: LIMITS.maxMessageChars });
  if (content.trim().length === 0) {
    throw ApiError.validation('body.content', 'must not be empty');
  }
  let attachmentIds = [];
  if (body.attachmentIds !== undefined) {
    assertArray(body.attachmentIds, 'body.attachmentIds', { min: 0, max: 1 });
    attachmentIds = body.attachmentIds.map((id, index) =>
      assertUuid7(id, `body.attachmentIds[${index}]`),
    );
  }
  return { content, attachmentIds };
}

const MESSAGE_WITH_SENDER_SQL = `SELECT m.*, a.display_name AS sender_display_name
   FROM messages m
   LEFT JOIN accounts a ON a.id = m.sender_account_id`;

async function findIdempotentMessage(db, channelId, accountId, key, keyHash) {
  return first(
    db,
    `${MESSAGE_WITH_SENDER_SQL}
      WHERE m.channel_id = ?
        AND (m.idempotency_key_hash = ? OR (m.sender_account_id = ? AND m.idempotency_key = ?))
      ORDER BY m.created_at ASC
      LIMIT 1`,
    channelId,
    keyHash,
    accountId,
    key,
  );
}

async function respondIdempotentReplay(ctx, session, existing, input) {
  if (existing.sender_account_id !== session.accountId) {
    throw new ApiError(
      'idempotency_conflict',
      'Idempotency-Key was reused with a different request payload or principal',
    );
  }
  const existingAttachmentIds = await messageAttachmentIds(ctx.db, existing.id);
  if (existing.body !== input.content || !sameIdSet(existingAttachmentIds, input.attachmentIds)) {
    throw new ApiError(
      'idempotency_conflict',
      'Idempotency-Key was reused with a different request payload or principal',
    );
  }
  return ctx.json(toMessage(existing, existingAttachmentIds), {
    status: 201,
    headers: { 'Idempotency-Replayed': 'true' },
  });
}

async function loadAttachableAttachment(ctx, channel, input) {
  if (input.attachmentIds.length === 0) return null;
  const attachmentId = input.attachmentIds[0];
  const row = await first(
    ctx.db,
    `SELECT id, server_id, channel_id, status, message_id
       FROM attachment_metadata
      WHERE id = ?`,
    attachmentId,
  );
  if (!row) throw ApiError.notFound('Attachment not found');
  if (row.server_id !== channel.server_id || row.channel_id !== channel.id) {
    throw new ApiError('forbidden', 'Attachment does not belong to this channel');
  }
  if (row.status === 'deleted') throw new ApiError('conflict', 'Attachment has been deleted');
  if (row.status !== 'committed') throw new ApiError('conflict', 'Attachment is not committed');
  if (row.message_id !== null && row.message_id !== undefined) {
    throw new ApiError('conflict', 'Attachment is already linked to another message');
  }
  return row;
}

// ---------------------------------------------------------------------------
// Handlers
// ---------------------------------------------------------------------------

async function listMessages(ctx) {
  const session = await resolveSession(ctx);
  ctx.rateLimit('messages.list', { limit: 300, windowSeconds: 60, key: session.accountId });
  const channelId = assertUuid7(ctx.params.channelId, 'path.channelId');
  const { channel } = await requireChannelAccess(ctx, channelId, session);

  const { limit, cursor } = parsePagination(ctx.url);
  const scope = `messages:list:${session.accountId}:${channel.id}`;
  const nowText = nowIso(ctx.now());

  const params = [channel.server_id, channel.id, nowText];
  let cursorClause = '';
  if (cursor !== null) {
    const decoded = decodeCursor(scope, cursor);
    if (!isRfc3339Utc(decoded.createdAt) || !isUuid7(decoded.id)) {
      throw new ApiError('bad_request', 'Invalid cursor for this resource');
    }
    cursorClause = ' AND (m.created_at < ? OR (m.created_at = ? AND m.id < ?))';
    params.push(decoded.createdAt, decoded.createdAt, decoded.id);
  }

  const rows = await all(
    ctx.db,
    `SELECT m.id, m.channel_id, m.server_id, m.sender_account_id, m.body,
            m.created_at, m.edited_at, m.deleted_at,
            a.display_name AS sender_display_name
       FROM messages m
       JOIN accounts a ON a.id = m.sender_account_id
      WHERE m.server_id = ? AND m.channel_id = ?
        AND m.status = 'active' AND m.expires_at > ?${cursorClause}
      ORDER BY m.created_at DESC, m.id DESC
      LIMIT ?`,
    ...params,
    limit + 1,
  );

  const hasMore = rows.length > limit;
  const pageRows = hasMore ? rows.slice(0, limit) : rows;
  const attachments = await attachmentsByMessage(
    ctx.db,
    pageRows.map((row) => row.id),
  );
  const items = pageRows.map((row) => toMessage(row, attachments.get(row.id) ?? []));
  const last = pageRows[pageRows.length - 1];
  const nextCursor =
    hasMore && last ? encodeCursor(scope, { createdAt: last.created_at, id: last.id }) : null;

  return ctx.json({ items, nextCursor, hasMore });
}

async function postMessage(ctx) {
  const session = await resolveSession(ctx);
  ctx.rateLimit('messages.post', { limit: 60, windowSeconds: 60, key: session.accountId });
  const channelId = assertUuid7(ctx.params.channelId, 'path.channelId');
  const key = requireIdempotencyKey(ctx.request);
  const { value: body } = await readJsonBodyWithRaw(ctx.request);
  const input = validatePostMessageBody(body);
  const { channel } = await requireChannelAccess(ctx, channelId, session);

  const keyHash = await sha256Hex(`messages:${channel.id}:${key}`);
  const existing = await findIdempotentMessage(
    ctx.db,
    channel.id,
    session.accountId,
    key,
    keyHash,
  );
  if (existing) return respondIdempotentReplay(ctx, session, existing, input);

  const attachment = await loadAttachableAttachment(ctx, channel, input);
  const now = ctx.now();
  const nowText = nowIso(now);
  const expiresAt = addSecondsIso(now, MESSAGE_RETENTION_SECONDS);
  const messageId = uuidv7(now.getTime());

  try {
    const statements = [
      ctx.db
        .prepare(
          `INSERT INTO messages
             (id, server_id, channel_id, sender_account_id, body, idempotency_key,
              idempotency_key_hash, status, created_at, expires_at)
           VALUES (?, ?, ?, ?, ?, ?, ?, 'active', ?, ?)`,
        )
        .bind(
          messageId,
          channel.server_id,
          channel.id,
          session.accountId,
          input.content,
          key,
          keyHash,
          nowText,
          expiresAt,
        ),
    ];
    if (attachment) {
      statements.push(
        ctx.db
          .prepare(
            `UPDATE attachment_metadata SET message_id = ? WHERE id = ? AND message_id IS NULL`,
          )
          .bind(messageId, attachment.id),
      );
    }
    await ctx.db.batch(statements);
  } catch (error) {
    if (isUniqueConstraintError(error)) {
      const winner = await findIdempotentMessage(
        ctx.db,
        channel.id,
        session.accountId,
        key,
        keyHash,
      );
      if (winner) return respondIdempotentReplay(ctx, session, winner, input);
    }
    throw error;
  }

  const message = {
    messageId,
    channelId: channel.id,
    serverId: channel.server_id,
    senderId: session.accountId,
    senderDisplayName: session.displayName,
    content: input.content,
    attachmentIds: attachment ? [attachment.id] : [],
    createdAt: nowText,
    editedAt: null,
    deletedAt: null,
  };
  return ctx.json(message, { status: 201 });
}

async function deleteMessage(ctx) {
  const session = await resolveSession(ctx);
  ctx.rateLimit('messages.delete', { limit: 60, windowSeconds: 60, key: session.accountId });
  const channelId = assertUuid7(ctx.params.channelId, 'path.channelId');
  const messageId = assertUuid7(ctx.params.messageId, 'path.messageId');
  const { channel, membership } = await requireChannelAccess(ctx, channelId, session);
  const nowText = nowIso(ctx.now());

  const message = await first(ctx.db, 'SELECT * FROM messages WHERE id = ?', messageId);
  if (
    !message ||
    message.server_id !== channel.server_id ||
    message.channel_id !== channel.id ||
    message.expires_at <= nowText
  ) {
    throw ApiError.notFound('Message not found');
  }

  const isAuthor = message.sender_account_id === session.accountId;
  const isModerator = membership.role === 'owner' || membership.role === 'admin';
  if (!isAuthor && !isModerator) {
    throw new ApiError('forbidden', 'Only the author or a server admin can delete this message');
  }
  if (message.status === 'deleted') {
    // Already deleted: deleting an own/moderated message is idempotent.
    return ctx.empty(204);
  }

  const deleteReason = isAuthor ? 'deleted_by_author' : 'deleted_by_moderator';
  await ctx.db.batch([
    ctx.db
      .prepare(
        `UPDATE messages
            SET status = 'deleted', deleted_at = ?, delete_reason = ?
          WHERE id = ? AND status = 'active'`,
      )
      .bind(nowText, deleteReason, message.id),
    ctx.db
      .prepare('UPDATE attachment_metadata SET message_id = NULL WHERE message_id = ?')
      .bind(message.id),
  ]);

  await writeAuditLog(ctx, {
    actorAccountId: session.accountId,
    actor: { accountId: session.accountId, role: membership.role, type: 'account' },
    action: 'message.delete',
    targetType: 'message',
    targetId: message.id,
    serverId: message.server_id,
    channelId: message.channel_id,
    result: 'success',
    details: { author: isAuthor, moderated: !isAuthor },
  });

  return ctx.empty(204);
}

export function registerMessageRoutes(router, deps) {
  void deps;
  router.get('/v1/channels/:channelId/messages', listMessages);
  router.post('/v1/channels/:channelId/messages', postMessage);
  router.delete('/v1/channels/:channelId/messages/:messageId', deleteMessage);
}
