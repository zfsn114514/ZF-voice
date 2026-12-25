-- ZFVoice B-02 -> B-01 API contract v1 alignment (D1 / SQLite compatible).
-- Migration version 0003. Authoritative contract: docs/API_CONTRACT.md v1.
-- Applied by Wrangler / `cf d1 migrations apply` as ONE implicit transaction;
-- do NOT put BEGIN / COMMIT / ROLLBACK / SAVEPOINT in this file.
--
-- Convergence summary (docs/DATA_MODEL.md §8.1):
--   C2  Server public fields + derived status online|offline (v_server_directory).
--       public_endpoint (ADR-0002 HTTPS probe) and livekit_url (WSS signaling)
--       are DISTINCT endpoints and must never substitute for each other.
--   C3  One-time server_enrollment_tokens + revocable/rotatable host_tokens
--       (hash-only); servers.secret_hash remains legacy-compatible, B-03 uses
--       host_tokens as the single authoritative host credential.
--   C4  channels.description maps to Channel.topic (documented mapping exception);
--       channels.max_members becomes NULLABLE (NULL = unlimited).
--   C5  server_memberships gains muted_until_at, banned_until_at, nickname;
--       guest is never written to membership tables (signed restricted credential).
--   C6  messages gains edited_at + idempotency_key_hash (guest idempotency);
--       body <-> content mapping retained.
--   C7  upload_sessions.status -> active|completed|aborted|expired;
--       total_size_bytes nullable (NULL until complete), chunk_index 0..596.
--   C9  livestream_requests + livestream_reports with composite FKs;
--       live_streams.state -> requested|approved|live|ended|rejected|offline.
--   C11 Writers must use fixed 3-digit fractional seconds:
--       strftime('%Y-%m-%dT%H:%M:%fZ','now'); API §1.4 still accepts 1..9 digits.
--   C12 Application validates contract regexes; DB CHECKs are a fast first line.
--
-- Controlled table rebuild: SQLite/D1 cannot ALTER a CHECK or column nullability,
-- and DROP TABLE with foreign_keys=ON fires ON DELETE CASCADE on children. All
-- affected tables are therefore backed up, dropped children-first (so no cascade
-- deletes data), recreated with the converged schema, restored, and indexed.
-- PRAGMA defer_foreign_keys=ON is D1-compatible (foreign_keys stays ON).

PRAGMA defer_foreign_keys = ON;

-- ---------------------------------------------------------------------------
-- C2: Server directory fields (additive; internal status stays active|suspended|deleted)
-- ---------------------------------------------------------------------------

ALTER TABLE servers ADD COLUMN description TEXT NOT NULL DEFAULT '' CHECK (length(description) <= 500);
ALTER TABLE servers ADD COLUMN region TEXT CHECK (region IS NULL OR length(region) <= 32);
ALTER TABLE servers ADD COLUMN discovery_visible INTEGER NOT NULL DEFAULT 1 CHECK (discovery_visible IN (0, 1));
-- Distinct from public_endpoint: livekit_url is the WSS signaling address (wss://...).
ALTER TABLE servers ADD COLUMN livekit_url TEXT CHECK (
    livekit_url IS NULL OR (
        livekit_url GLOB 'wss://*'
        AND length(livekit_url) BETWEEN 7 AND 512
        AND instr(livekit_url, ' ') = 0
    )
);
-- STUN-only JSON array (v1 forbids TURN); full item schema validated by app layer (C12).
ALTER TABLE servers ADD COLUMN ice_servers_json TEXT NOT NULL DEFAULT '[]' CHECK (
    json_valid(ice_servers_json)
    AND json_type(ice_servers_json) = 'array'
    AND ice_servers_json NOT LIKE '%turn:%'
);
ALTER TABLE servers ADD COLUMN online_user_count INTEGER NOT NULL DEFAULT 0 CHECK (online_user_count >= 0);

-- ---------------------------------------------------------------------------
-- C5: Server-level persistent moderation fields (guest never enters this table)
-- ---------------------------------------------------------------------------

ALTER TABLE server_memberships ADD COLUMN muted_until_at TEXT CHECK (
    muted_until_at IS NULL OR (muted_until_at LIKE '____-__-__T__:__:__%Z' AND substr(muted_until_at, -1) = 'Z')
);
ALTER TABLE server_memberships ADD COLUMN banned_until_at TEXT CHECK (
    banned_until_at IS NULL OR (banned_until_at LIKE '____-__-__T__:__:__%Z' AND substr(banned_until_at, -1) = 'Z')
);
ALTER TABLE server_memberships ADD COLUMN nickname TEXT CHECK (
    nickname IS NULL OR length(nickname) BETWEEN 1 AND 64
);

-- ---------------------------------------------------------------------------
-- Controlled rebuild: snapshot all tables whose schema or constraints change
-- ---------------------------------------------------------------------------

CREATE TABLE _b02_channels_backup AS SELECT * FROM channels;
CREATE TABLE _b02_channel_members_backup AS SELECT * FROM channel_members;
CREATE TABLE _b02_channel_whitelist_backup AS SELECT * FROM channel_whitelist;
CREATE TABLE _b02_messages_backup AS SELECT * FROM messages;
CREATE TABLE _b02_attachment_metadata_backup AS SELECT * FROM attachment_metadata;
CREATE TABLE _b02_upload_sessions_backup AS SELECT * FROM upload_sessions;
CREATE TABLE _b02_upload_chunks_backup AS SELECT * FROM upload_chunks;
CREATE TABLE _b02_live_streams_backup AS SELECT * FROM live_streams;
CREATE TABLE _b02_audit_logs_backup AS SELECT * FROM audit_logs;

-- Drop children before parents so ON DELETE CASCADE never removes a child row.
DROP TABLE upload_chunks;
DROP TABLE upload_sessions;
DROP TABLE attachment_metadata;
DROP TABLE messages;
DROP TABLE live_streams;
DROP TABLE channel_whitelist;
DROP TABLE channel_members;
DROP TABLE channels;
DROP TABLE audit_logs;

-- ---------------------------------------------------------------------------
-- C4: channels — max_members NULL = unlimited; description == Channel.topic
-- ---------------------------------------------------------------------------

CREATE TABLE channels (
    id TEXT PRIMARY KEY CHECK (length(id) = 36 AND substr(id, 15, 1) = '7' AND substr(id, 20, 1) IN ('8', '9', 'a', 'b')),
    server_id TEXT NOT NULL REFERENCES servers(id) ON DELETE CASCADE,
    name TEXT NOT NULL CHECK (length(name) BETWEEN 1 AND 64),
    -- Mapping exception: 0002 column description <-> API v1 Channel.topic (max 280).
    description TEXT NOT NULL DEFAULT '' CHECK (length(description) <= 280),
    visibility TEXT NOT NULL DEFAULT 'public' CHECK (visibility IN ('public', 'private')),
    password_hash TEXT CHECK (password_hash IS NULL OR length(password_hash) BETWEEN 1 AND 255),
    whitelist_enabled INTEGER NOT NULL DEFAULT 0 CHECK (whitelist_enabled IN (0, 1)),
    -- NULL = no member limit (API v1 Channel.maxMembers: null); DEFAULT 100 for new rows.
    max_members INTEGER DEFAULT 100 CHECK (max_members IS NULL OR max_members BETWEEN 1 AND 100000),
    status TEXT NOT NULL DEFAULT 'active' CHECK (status IN ('active', 'archived', 'deleted')),
    created_by_account_id TEXT REFERENCES accounts(id) ON DELETE SET NULL,
    created_at TEXT NOT NULL CHECK (created_at LIKE '____-__-__T__:__:__%Z' AND substr(created_at, -1) = 'Z'),
    updated_at TEXT NOT NULL CHECK (updated_at LIKE '____-__-__T__:__:__%Z' AND substr(updated_at, -1) = 'Z'),
    deleted_at TEXT CHECK (deleted_at IS NULL OR (deleted_at LIKE '____-__-__T__:__:__%Z' AND substr(deleted_at, -1) = 'Z')),
    UNIQUE (server_id, id),
    UNIQUE (server_id, name COLLATE NOCASE),
    CHECK (status != 'deleted' OR deleted_at IS NOT NULL)
);

CREATE TABLE channel_members (
    server_id TEXT NOT NULL,
    channel_id TEXT NOT NULL,
    account_id TEXT NOT NULL,
    joined_at TEXT NOT NULL CHECK (joined_at LIKE '____-__-__T__:__:__%Z' AND substr(joined_at, -1) = 'Z'),
    muted_until_at TEXT CHECK (muted_until_at IS NULL OR (muted_until_at LIKE '____-__-__T__:__:__%Z' AND substr(muted_until_at, -1) = 'Z')),
    FOREIGN KEY (server_id, channel_id) REFERENCES channels(server_id, id) ON DELETE CASCADE,
    FOREIGN KEY (server_id, account_id) REFERENCES server_memberships(server_id, account_id) ON DELETE CASCADE,
    PRIMARY KEY (server_id, channel_id, account_id),
    UNIQUE (channel_id, account_id)
);

CREATE TABLE channel_whitelist (
    server_id TEXT NOT NULL,
    channel_id TEXT NOT NULL,
    account_id TEXT NOT NULL,
    added_by_account_id TEXT REFERENCES accounts(id) ON DELETE SET NULL,
    created_at TEXT NOT NULL CHECK (created_at LIKE '____-__-__T__:__:__%Z' AND substr(created_at, -1) = 'Z'),
    FOREIGN KEY (server_id, channel_id) REFERENCES channels(server_id, id) ON DELETE CASCADE,
    FOREIGN KEY (server_id, account_id) REFERENCES server_memberships(server_id, account_id) ON DELETE CASCADE,
    PRIMARY KEY (channel_id, account_id),
    UNIQUE (server_id, channel_id, account_id)
);

-- ---------------------------------------------------------------------------
-- C6: messages — edited_at + idempotency_key_hash (works for guest messages too)
-- ---------------------------------------------------------------------------

CREATE TABLE messages (
    id TEXT PRIMARY KEY CHECK (length(id) = 36 AND substr(id, 15, 1) = '7' AND substr(id, 20, 1) IN ('8', '9', 'a', 'b')),
    server_id TEXT NOT NULL,
    channel_id TEXT NOT NULL,
    -- NULL for guest messages; guest still gets idempotency via idempotency_key_hash.
    sender_account_id TEXT REFERENCES accounts(id) ON DELETE SET NULL,
    body TEXT NOT NULL CHECK (length(body) BETWEEN 1 AND 500),
    idempotency_key TEXT CHECK (idempotency_key IS NULL OR length(idempotency_key) BETWEEN 1 AND 128),
    -- SHA-256 of (scope + ':' + Idempotency-Key), covering authenticated and guest sends.
    idempotency_key_hash TEXT CHECK (
        idempotency_key_hash IS NULL
        OR (length(idempotency_key_hash) = 64 AND idempotency_key_hash NOT GLOB '*[^0-9a-f]*')
    ),
    edited_at TEXT CHECK (edited_at IS NULL OR (edited_at LIKE '____-__-__T__:__:__%Z' AND substr(edited_at, -1) = 'Z')),
    status TEXT NOT NULL DEFAULT 'active' CHECK (status IN ('active', 'deleted')),
    created_at TEXT NOT NULL CHECK (created_at LIKE '____-__-__T__:__:__%Z' AND substr(created_at, -1) = 'Z'),
    expires_at TEXT NOT NULL CHECK (expires_at LIKE '____-__-__T__:__:__%Z' AND substr(expires_at, -1) = 'Z' AND expires_at > created_at),
    deleted_at TEXT CHECK (deleted_at IS NULL OR (deleted_at LIKE '____-__-__T__:__:__%Z' AND substr(deleted_at, -1) = 'Z')),
    delete_reason TEXT CHECK (delete_reason IS NULL OR length(delete_reason) <= 120),
    FOREIGN KEY (server_id, channel_id) REFERENCES channels(server_id, id) ON DELETE CASCADE,
    UNIQUE (channel_id, sender_account_id, idempotency_key),
    CHECK (edited_at IS NULL OR edited_at >= created_at),
    CHECK (status != 'deleted' OR deleted_at IS NOT NULL)
);

CREATE TABLE attachment_metadata (
    id TEXT PRIMARY KEY CHECK (length(id) = 36 AND substr(id, 15, 1) = '7' AND substr(id, 20, 1) IN ('8', '9', 'a', 'b')),
    server_id TEXT NOT NULL,
    channel_id TEXT NOT NULL,
    uploader_account_id TEXT REFERENCES accounts(id) ON DELETE SET NULL,
    message_id TEXT REFERENCES messages(id) ON DELETE SET NULL,
    file_name TEXT NOT NULL CHECK (length(file_name) BETWEEN 1 AND 255),
    mime_type TEXT NOT NULL CHECK (length(mime_type) BETWEEN 1 AND 255),
    size_bytes INTEGER NOT NULL CHECK (size_bytes BETWEEN 0 AND 5000000000),
    sha256 TEXT NOT NULL CHECK (length(sha256) = 64 AND sha256 NOT GLOB '*[^0-9a-f]*'),
    storage_key TEXT NOT NULL CHECK (length(storage_key) BETWEEN 1 AND 512),
    status TEXT NOT NULL DEFAULT 'pending' CHECK (status IN ('pending', 'committed', 'deleted')),
    created_at TEXT NOT NULL CHECK (created_at LIKE '____-__-__T__:__:__%Z' AND substr(created_at, -1) = 'Z'),
    committed_at TEXT CHECK (committed_at IS NULL OR (committed_at LIKE '____-__-__T__:__:__%Z' AND substr(committed_at, -1) = 'Z')),
    deleted_at TEXT CHECK (deleted_at IS NULL OR (deleted_at LIKE '____-__-__T__:__:__%Z' AND substr(deleted_at, -1) = 'Z')),
    expires_at TEXT CHECK (expires_at IS NULL OR (expires_at LIKE '____-__-__T__:__:__%Z' AND substr(expires_at, -1) = 'Z')),
    FOREIGN KEY (server_id, channel_id) REFERENCES channels(server_id, id) ON DELETE CASCADE,
    CHECK (status != 'committed' OR committed_at IS NOT NULL)
);

-- ---------------------------------------------------------------------------
-- C7: upload_sessions — contract enum + nullable total_size_bytes + 8 MiB chunk indexes
-- ---------------------------------------------------------------------------

CREATE TABLE upload_sessions (
    id TEXT PRIMARY KEY CHECK (length(id) = 36 AND substr(id, 15, 1) = '7' AND substr(id, 20, 1) IN ('8', '9', 'a', 'b')),
    server_id TEXT NOT NULL,
    channel_id TEXT NOT NULL,
    uploader_account_id TEXT NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
    -- NULL = total unknown at session creation; required (non-NULL) on /complete.
    total_size_bytes INTEGER CHECK (total_size_bytes IS NULL OR total_size_bytes BETWEEN 0 AND 5000000000),
    chunk_size_bytes INTEGER NOT NULL CHECK (chunk_size_bytes BETWEEN 1048576 AND 16777216),
    total_chunks INTEGER CHECK (total_chunks IS NULL OR total_chunks BETWEEN 0 AND 597),
    received_chunks INTEGER NOT NULL DEFAULT 0 CHECK (received_chunks >= 0 AND (total_chunks IS NULL OR received_chunks <= total_chunks)),
    uploaded_bytes INTEGER NOT NULL DEFAULT 0 CHECK (
        uploaded_bytes >= 0 AND uploaded_bytes <= 5000000000
        AND (total_size_bytes IS NULL OR uploaded_bytes <= total_size_bytes)
    ),
    status TEXT NOT NULL DEFAULT 'active' CHECK (status IN ('active', 'completed', 'aborted', 'expired')),
    authorization_token_hash TEXT CHECK (
        authorization_token_hash IS NULL
        OR (length(authorization_token_hash) = 64 AND authorization_token_hash NOT GLOB '*[^0-9a-f]*')
    ),
    storage_key TEXT NOT NULL CHECK (length(storage_key) BETWEEN 1 AND 512),
    final_sha256 TEXT CHECK (final_sha256 IS NULL OR (length(final_sha256) = 64 AND final_sha256 NOT GLOB '*[^0-9a-f]*')),
    committed_attachment_id TEXT REFERENCES attachment_metadata(id) ON DELETE SET NULL,
    idempotency_key TEXT CHECK (idempotency_key IS NULL OR length(idempotency_key) BETWEEN 1 AND 128),
    created_at TEXT NOT NULL CHECK (created_at LIKE '____-__-__T__:__:__%Z' AND substr(created_at, -1) = 'Z'),
    updated_at TEXT NOT NULL CHECK (updated_at LIKE '____-__-__T__:__:__%Z' AND substr(updated_at, -1) = 'Z'),
    expires_at TEXT NOT NULL CHECK (expires_at LIKE '____-__-__T__:__:__%Z' AND substr(expires_at, -1) = 'Z' AND expires_at > created_at),
    committed_at TEXT CHECK (committed_at IS NULL OR (committed_at LIKE '____-__-__T__:__:__%Z' AND substr(committed_at, -1) = 'Z')),
    FOREIGN KEY (server_id, channel_id) REFERENCES channels(server_id, id) ON DELETE CASCADE,
    UNIQUE (server_id, uploader_account_id, idempotency_key),
    CHECK (
        (total_size_bytes IS NULL AND total_chunks IS NULL)
        OR (total_size_bytes IS NOT NULL
            AND total_chunks = (total_size_bytes + chunk_size_bytes - 1) / chunk_size_bytes)
    ),
    CHECK (status != 'completed' OR (
        total_size_bytes IS NOT NULL
        AND uploaded_bytes = total_size_bytes
        AND committed_attachment_id IS NOT NULL
        AND committed_at IS NOT NULL
    ))
);

CREATE TABLE upload_chunks (
    upload_session_id TEXT NOT NULL REFERENCES upload_sessions(id) ON DELETE CASCADE,
    -- 5,000,000,000 bytes / 8 MiB default => indexes 0..596.
    chunk_index INTEGER NOT NULL CHECK (chunk_index BETWEEN 0 AND 596),
    size_bytes INTEGER NOT NULL CHECK (size_bytes BETWEEN 0 AND 16777216),
    checksum_sha256 TEXT NOT NULL CHECK (length(checksum_sha256) = 64 AND checksum_sha256 NOT GLOB '*[^0-9a-f]*'),
    received_at TEXT NOT NULL CHECK (received_at LIKE '____-__-__T__:__:__%Z' AND substr(received_at, -1) = 'Z'),
    PRIMARY KEY (upload_session_id, chunk_index)
);

-- ---------------------------------------------------------------------------
-- C9: Livestream request/report carriers + single contract state on live_streams
-- ---------------------------------------------------------------------------

CREATE TABLE livestream_requests (
    id TEXT PRIMARY KEY CHECK (length(id) = 36 AND substr(id, 15, 1) = '7' AND substr(id, 20, 1) IN ('8', '9', 'a', 'b')),
    server_id TEXT NOT NULL,
    channel_id TEXT NOT NULL,
    applicant_account_id TEXT NOT NULL,
    title TEXT NOT NULL CHECK (length(title) BETWEEN 1 AND 120),
    cover_storage_key TEXT CHECK (cover_storage_key IS NULL OR length(cover_storage_key) BETWEEN 1 AND 512),
    status TEXT NOT NULL DEFAULT 'pending' CHECK (status IN ('pending', 'approved', 'rejected')),
    reviewed_by_account_id TEXT REFERENCES accounts(id) ON DELETE SET NULL,
    reviewed_at TEXT CHECK (reviewed_at IS NULL OR (reviewed_at LIKE '____-__-__T__:__:__%Z' AND substr(reviewed_at, -1) = 'Z')),
    reason TEXT CHECK (reason IS NULL OR length(reason) <= 280),
    created_at TEXT NOT NULL CHECK (created_at LIKE '____-__-__T__:__:__%Z' AND substr(created_at, -1) = 'Z'),
    FOREIGN KEY (server_id, channel_id) REFERENCES channels(server_id, id) ON DELETE CASCADE,
    FOREIGN KEY (server_id, applicant_account_id) REFERENCES server_memberships(server_id, account_id) ON DELETE CASCADE,
    UNIQUE (server_id, id),
    CHECK (status = 'pending' OR (reviewed_by_account_id IS NOT NULL AND reviewed_at IS NOT NULL))
);

CREATE TABLE live_streams (
    id TEXT PRIMARY KEY CHECK (length(id) = 36 AND substr(id, 15, 1) = '7' AND substr(id, 20, 1) IN ('8', '9', 'a', 'b')),
    server_id TEXT NOT NULL,
    channel_id TEXT NOT NULL,
    request_id TEXT,
    host_account_id TEXT REFERENCES accounts(id) ON DELETE SET NULL,
    title TEXT NOT NULL CHECK (length(title) BETWEEN 1 AND 120),
    cover_storage_key TEXT CHECK (cover_storage_key IS NULL OR length(cover_storage_key) BETWEEN 1 AND 512),
    viewer_count INTEGER NOT NULL DEFAULT 0 CHECK (viewer_count BETWEEN 0 AND 1000000),
    -- API v1 Livestream.state (single authoritative status column).
    state TEXT NOT NULL DEFAULT 'requested' CHECK (state IN ('requested', 'approved', 'live', 'ended', 'rejected', 'offline')),
    approved_by_account_id TEXT REFERENCES accounts(id) ON DELETE SET NULL,
    approved_at TEXT CHECK (approved_at IS NULL OR (approved_at LIKE '____-__-__T__:__:__%Z' AND substr(approved_at, -1) = 'Z')),
    heartbeat_at TEXT CHECK (heartbeat_at IS NULL OR (heartbeat_at LIKE '____-__-__T__:__:__%Z' AND substr(heartbeat_at, -1) = 'Z')),
    expires_at TEXT CHECK (expires_at IS NULL OR (expires_at LIKE '____-__-__T__:__:__%Z' AND substr(expires_at, -1) = 'Z')),
    started_at TEXT CHECK (started_at IS NULL OR (started_at LIKE '____-__-__T__:__:__%Z' AND substr(started_at, -1) = 'Z')),
    ended_at TEXT CHECK (ended_at IS NULL OR (ended_at LIKE '____-__-__T__:__:__%Z' AND substr(ended_at, -1) = 'Z')),
    created_at TEXT NOT NULL CHECK (created_at LIKE '____-__-__T__:__:__%Z' AND substr(created_at, -1) = 'Z'),
    updated_at TEXT NOT NULL CHECK (updated_at LIKE '____-__-__T__:__:__%Z' AND substr(updated_at, -1) = 'Z'),
    FOREIGN KEY (server_id, channel_id) REFERENCES channels(server_id, id) ON DELETE CASCADE,
    FOREIGN KEY (server_id, request_id) REFERENCES livestream_requests(server_id, id),
    UNIQUE (server_id, id),
    CHECK (state != 'approved' OR approved_by_account_id IS NOT NULL),
    CHECK (state != 'live' OR (approved_by_account_id IS NOT NULL AND heartbeat_at IS NOT NULL)),
    CHECK (expires_at IS NULL OR heartbeat_at IS NULL OR expires_at >= heartbeat_at)
);

CREATE TABLE livestream_reports (
    id TEXT PRIMARY KEY CHECK (length(id) = 36 AND substr(id, 15, 1) = '7' AND substr(id, 20, 1) IN ('8', '9', 'a', 'b')),
    server_id TEXT NOT NULL,
    livestream_id TEXT NOT NULL,
    reporter_account_id TEXT NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
    reason TEXT NOT NULL CHECK (length(reason) BETWEEN 1 AND 280),
    status TEXT NOT NULL DEFAULT 'pending' CHECK (status IN ('pending', 'reviewed', 'dismissed')),
    created_at TEXT NOT NULL CHECK (created_at LIKE '____-__-__T__:__:__%Z' AND substr(created_at, -1) = 'Z'),
    reviewed_at TEXT CHECK (reviewed_at IS NULL OR (reviewed_at LIKE '____-__-__T__:__:__%Z' AND substr(reviewed_at, -1) = 'Z')),
    -- Composite FK prevents cross-server livestream report forgery.
    FOREIGN KEY (server_id, livestream_id) REFERENCES live_streams(server_id, id) ON DELETE CASCADE,
    UNIQUE (server_id, livestream_id, reporter_account_id)
);

CREATE TABLE audit_logs (
    id TEXT PRIMARY KEY CHECK (length(id) = 36 AND substr(id, 15, 1) = '7' AND substr(id, 20, 1) IN ('8', '9', 'a', 'b')),
    occurred_at TEXT NOT NULL CHECK (occurred_at LIKE '____-__-__T__:__:__%Z' AND substr(occurred_at, -1) = 'Z'),
    actor_account_id TEXT REFERENCES accounts(id) ON DELETE SET NULL,
    actor_snapshot TEXT NOT NULL CHECK (json_valid(actor_snapshot)),
    action TEXT NOT NULL CHECK (length(action) BETWEEN 1 AND 80),
    target_type TEXT NOT NULL CHECK (target_type IN (
        'account', 'oauth_identity', 'session', 'server', 'heartbeat', 'channel',
        'server_membership', 'channel_member', 'channel_whitelist', 'message',
        'attachment', 'upload_session', 'live_stream', 'idempotency_key',
        'enrollment_token', 'host_token', 'livestream_request', 'livestream_report'
    )),
    target_id TEXT NOT NULL CHECK (length(target_id) BETWEEN 1 AND 255),
    server_id TEXT REFERENCES servers(id) ON DELETE SET NULL,
    channel_id TEXT REFERENCES channels(id) ON DELETE SET NULL,
    result TEXT NOT NULL CHECK (result IN ('success', 'denied', 'error')),
    details_json TEXT CHECK (details_json IS NULL OR json_valid(details_json)),
    ip_hash TEXT CHECK (ip_hash IS NULL OR (length(ip_hash) = 64 AND ip_hash NOT GLOB '*[^0-9a-f]*'))
);

-- ---------------------------------------------------------------------------
-- Restore data (legacy statuses mapped to contract enums)
-- ---------------------------------------------------------------------------

INSERT INTO channels (
    id, server_id, name, description, visibility, password_hash, whitelist_enabled,
    max_members, status, created_by_account_id, created_at, updated_at, deleted_at
)
SELECT
    id, server_id, name, description, visibility, password_hash, whitelist_enabled,
    max_members, status, created_by_account_id, created_at, updated_at, deleted_at
FROM _b02_channels_backup;

INSERT INTO channel_members (server_id, channel_id, account_id, joined_at, muted_until_at)
SELECT server_id, channel_id, account_id, joined_at, muted_until_at
FROM _b02_channel_members_backup;

INSERT INTO channel_whitelist (server_id, channel_id, account_id, added_by_account_id, created_at)
SELECT server_id, channel_id, account_id, added_by_account_id, created_at
FROM _b02_channel_whitelist_backup;

INSERT INTO messages (
    id, server_id, channel_id, sender_account_id, body, idempotency_key,
    idempotency_key_hash, edited_at, status, created_at, expires_at, deleted_at, delete_reason
)
SELECT
    id, server_id, channel_id, sender_account_id, body, idempotency_key,
    NULL, NULL, status, created_at, expires_at, deleted_at, delete_reason
FROM _b02_messages_backup;

INSERT INTO attachment_metadata (
    id, server_id, channel_id, uploader_account_id, message_id, file_name, mime_type,
    size_bytes, sha256, storage_key, status, created_at, committed_at, deleted_at, expires_at
)
SELECT
    id, server_id, channel_id, uploader_account_id, message_id, file_name, mime_type,
    size_bytes, sha256, storage_key, status, created_at, committed_at, deleted_at, expires_at
FROM _b02_attachment_metadata_backup;

INSERT INTO upload_sessions (
    id, server_id, channel_id, uploader_account_id, total_size_bytes, chunk_size_bytes,
    total_chunks, received_chunks, uploaded_bytes, status, authorization_token_hash,
    storage_key, final_sha256, committed_attachment_id, idempotency_key,
    created_at, updated_at, expires_at, committed_at
)
SELECT
    id, server_id, channel_id, uploader_account_id, total_size_bytes,
    CASE WHEN chunk_size_bytes < 1048576 THEN 1048576 ELSE chunk_size_bytes END,
    CASE WHEN total_size_bytes IS NULL THEN NULL
         ELSE (total_size_bytes + CASE WHEN chunk_size_bytes < 1048576 THEN 1048576 ELSE chunk_size_bytes END - 1)
              / CASE WHEN chunk_size_bytes < 1048576 THEN 1048576 ELSE chunk_size_bytes END END,
    received_chunks, uploaded_bytes,
    CASE status
        WHEN 'initiated' THEN 'active'
        WHEN 'uploading' THEN 'active'
        WHEN 'finalizing' THEN 'active'
        WHEN 'committed' THEN 'completed'
        ELSE status
    END,
    authorization_token_hash, storage_key, final_sha256, committed_attachment_id,
    idempotency_key, created_at, updated_at, expires_at, committed_at
FROM _b02_upload_sessions_backup;

INSERT INTO upload_chunks (upload_session_id, chunk_index, size_bytes, checksum_sha256, received_at)
SELECT upload_session_id, chunk_index, size_bytes, checksum_sha256, received_at
FROM _b02_upload_chunks_backup;

INSERT INTO live_streams (
    id, server_id, channel_id, request_id, host_account_id, title, cover_storage_key,
    viewer_count, state, approved_by_account_id, approved_at, heartbeat_at, expires_at,
    started_at, ended_at, created_at, updated_at
)
SELECT
    id, server_id, channel_id, NULL, host_account_id, title, cover_storage_key,
    viewer_count,
    CASE
        WHEN approval_status = 'rejected' THEN 'rejected'
        WHEN stream_status = 'live' THEN 'live'
        WHEN stream_status IN ('ended', 'expired') THEN 'ended'
        WHEN approval_status = 'approved' THEN 'approved'
        ELSE 'requested'
    END,
    approved_by_account_id, approved_at, heartbeat_at, expires_at,
    started_at, ended_at, created_at, updated_at
FROM _b02_live_streams_backup;

INSERT INTO audit_logs (
    id, occurred_at, actor_account_id, actor_snapshot, action, target_type, target_id,
    server_id, channel_id, result, details_json, ip_hash
)
SELECT
    id, occurred_at, actor_account_id, actor_snapshot, action, target_type, target_id,
    server_id, channel_id, result, details_json, ip_hash
FROM _b02_audit_logs_backup;

-- ---------------------------------------------------------------------------
-- Indexes (recreate dropped indexes + add contract-v1 indexes)
-- ---------------------------------------------------------------------------

CREATE UNIQUE INDEX IF NOT EXISTS uq_messages_idempotency_hash
    ON messages (channel_id, idempotency_key_hash) WHERE idempotency_key_hash IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_channels_server_status ON channels (server_id, status, visibility);
CREATE INDEX IF NOT EXISTS idx_channel_members_channel ON channel_members (channel_id, account_id);
CREATE INDEX IF NOT EXISTS idx_channel_members_server_account ON channel_members (server_id, account_id);
CREATE INDEX IF NOT EXISTS idx_channel_whitelist_server_account ON channel_whitelist (server_id, account_id);
CREATE INDEX IF NOT EXISTS idx_messages_channel_created ON messages (channel_id, status, created_at DESC);
CREATE INDEX IF NOT EXISTS idx_messages_server_channel_created ON messages (server_id, channel_id, created_at DESC);
CREATE INDEX IF NOT EXISTS idx_messages_expires ON messages (expires_at);
CREATE INDEX IF NOT EXISTS idx_attachments_channel_status ON attachment_metadata (server_id, channel_id, status, created_at DESC);
CREATE INDEX IF NOT EXISTS idx_attachments_expires ON attachment_metadata (expires_at);
CREATE INDEX IF NOT EXISTS idx_upload_sessions_status_expiry ON upload_sessions (status, expires_at);
CREATE INDEX IF NOT EXISTS idx_upload_sessions_channel_uploader ON upload_sessions (server_id, channel_id, uploader_account_id);
CREATE INDEX IF NOT EXISTS idx_livestream_requests_server_status ON livestream_requests (server_id, status, created_at DESC);
CREATE INDEX IF NOT EXISTS idx_live_streams_directory ON live_streams (state, heartbeat_at DESC);
CREATE INDEX IF NOT EXISTS idx_live_streams_server_channel ON live_streams (server_id, channel_id);
CREATE INDEX IF NOT EXISTS idx_livestream_reports_livestream ON livestream_reports (server_id, livestream_id, created_at DESC);
CREATE INDEX IF NOT EXISTS idx_audit_logs_occurred ON audit_logs (occurred_at DESC);
CREATE INDEX IF NOT EXISTS idx_audit_logs_target ON audit_logs (target_type, target_id, occurred_at DESC);
CREATE INDEX IF NOT EXISTS idx_audit_logs_server ON audit_logs (server_id, occurred_at DESC);
CREATE INDEX IF NOT EXISTS idx_audit_logs_actor ON audit_logs (actor_account_id, occurred_at DESC);
CREATE INDEX IF NOT EXISTS idx_servers_discovery ON servers (discovery_visible, status);

-- ---------------------------------------------------------------------------
-- C3: Hash-only enrollment tokens (one-time) and host tokens (rotatable)
-- ---------------------------------------------------------------------------

CREATE TABLE IF NOT EXISTS server_enrollment_tokens (
    token_hash TEXT PRIMARY KEY CHECK (length(token_hash) = 64 AND token_hash NOT GLOB '*[^0-9a-f]*'),
    -- Typically bound to serverId at POST /v1/servers; nullable pre-assignment,
    -- but consumption always binds a server_id.
    server_id TEXT REFERENCES servers(id) ON DELETE CASCADE,
    created_at TEXT NOT NULL CHECK (created_at LIKE '____-__-__T__:__:__%Z' AND substr(created_at, -1) = 'Z'),
    expires_at TEXT NOT NULL CHECK (
        expires_at LIKE '____-__-__T__:__:__%Z' AND substr(expires_at, -1) = 'Z' AND expires_at > created_at
    ),
    consumed_at TEXT CHECK (consumed_at IS NULL OR (consumed_at LIKE '____-__-__T__:__:__%Z' AND substr(consumed_at, -1) = 'Z')),
    CHECK (consumed_at IS NULL OR (
        server_id IS NOT NULL AND consumed_at >= created_at AND consumed_at <= expires_at
    ))
);

CREATE INDEX IF NOT EXISTS idx_enrollment_tokens_server ON server_enrollment_tokens (server_id, expires_at);

CREATE TABLE IF NOT EXISTS host_tokens (
    id TEXT PRIMARY KEY CHECK (length(id) = 36 AND substr(id, 15, 1) = '7' AND substr(id, 20, 1) IN ('8', '9', 'a', 'b')),
    server_id TEXT NOT NULL REFERENCES servers(id) ON DELETE CASCADE,
    token_hash TEXT NOT NULL UNIQUE CHECK (length(token_hash) = 64 AND token_hash NOT GLOB '*[^0-9a-f]*'),
    status TEXT NOT NULL DEFAULT 'active' CHECK (status IN ('active', 'revoked')),
    created_at TEXT NOT NULL CHECK (created_at LIKE '____-__-__T__:__:__%Z' AND substr(created_at, -1) = 'Z'),
    expires_at TEXT CHECK (expires_at IS NULL OR (expires_at LIKE '____-__-__T__:__:__%Z' AND substr(expires_at, -1) = 'Z')),
    rotated_at TEXT CHECK (rotated_at IS NULL OR (rotated_at LIKE '____-__-__T__:__:__%Z' AND substr(rotated_at, -1) = 'Z')),
    CHECK (rotated_at IS NULL OR rotated_at >= created_at)
);

-- At most one active host token per server; rotation revokes old token in the same batch.
CREATE UNIQUE INDEX IF NOT EXISTS uq_host_tokens_active_server
    ON host_tokens (server_id) WHERE status = 'active';
CREATE INDEX IF NOT EXISTS idx_host_tokens_server ON host_tokens (server_id, status, created_at DESC);

-- ---------------------------------------------------------------------------
-- C2: Public Server.status = online|offline derived from internal status + heartbeat
-- ---------------------------------------------------------------------------

CREATE VIEW IF NOT EXISTS v_server_directory AS
SELECT
    s.id AS server_id,
    s.owner_account_id AS owner_id,
    s.name,
    s.description,
    s.region,
    CASE
        WHEN s.status = 'active'
             AND h.status = 'online'
             AND h.expires_at > strftime('%Y-%m-%dT%H:%M:%fZ', 'now')
        THEN 'online' ELSE 'offline'
    END AS status,
    s.discovery_visible,
    s.livekit_url,
    s.ice_servers_json,
    s.online_user_count,
    s.max_concurrent_users,
    s.max_channels,
    s.max_live_streams,
    s.max_upload_bytes_per_user,
    s.max_download_bytes_per_user,
    h.last_heartbeat_at,
    -- ADR-0002 HTTPS public probe endpoint; distinct from livekit_url (WSS).
    s.public_endpoint,
    s.created_at,
    s.updated_at
FROM servers s
LEFT JOIN server_heartbeats h ON h.server_id = s.id;

DROP TABLE _b02_audit_logs_backup;
DROP TABLE _b02_live_streams_backup;
DROP TABLE _b02_upload_chunks_backup;
DROP TABLE _b02_upload_sessions_backup;
DROP TABLE _b02_attachment_metadata_backup;
DROP TABLE _b02_messages_backup;
DROP TABLE _b02_channel_whitelist_backup;
DROP TABLE _b02_channel_members_backup;
DROP TABLE _b02_channels_backup;

PRAGMA defer_foreign_keys = OFF;

-- @checksum-boundary: checksum_sha256 covers the SQL above this line only.
INSERT OR IGNORE INTO schema_migrations (version, name, checksum_sha256, applied_at, notes)
VALUES (
    3,
    '0003_api_contract_alignment.sql',
    '09d4e9e3e80f26e5eb8ba79e3067af2b65a574098776c8d38c495f1028a09e1a',
    strftime('%Y-%m-%dT%H:%M:%fZ', 'now'),
    'Align D1 schema to frozen API contract v1: derived Server.status, enrollment/host tokens, nullable maxMembers, server moderation, guest message idempotency, upload/livestream enums, STUN-only ICE, 3-digit timestamp writer convention'
);
