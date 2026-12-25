-- ZFVoice B-02: Cloudflare D1 initial schema (SQLite dialect).
-- Migration version 0001. Applied by Wrangler / `cf d1 migrations apply` as ONE implicit
-- transaction; do NOT put BEGIN / COMMIT / ROLLBACK / SAVEPOINT in this file.
-- D1 enforces foreign keys by default (equivalent to PRAGMA foreign_keys = ON).
-- Local SQLite test runners must set PRAGMA foreign_keys = ON before opening the transaction.
--
-- Conventions (aligned with docs/API_CONTRACT.md assumptions, see docs/DATA_MODEL.md):
--   * All IDs are UUIDv7 strings (36 chars, version nibble '7', RFC4122 variant).
--   * All timestamps are RFC3339 UTC strings ending with uppercase 'Z', fixed-width
--     fractional seconds so lexicographic order equals chronological order.
--   * SHA-256 hashes are lowercase 64-char hex; raw secrets/tokens are NEVER stored.
--   * D1 stores metadata only: no file bodies (up to 5,000,000,000 bytes), no media.
--   * Old ZFSN in-memory 100-message buffer is NOT permanent history; `messages` is a
--     new, explicitly expiring retention store (see docs/DATA_MODEL.md).
--   * Cross-server boundaries are enforced by composite foreign keys, not only by app code.

CREATE TABLE IF NOT EXISTS schema_migrations (
    version INTEGER PRIMARY KEY CHECK (version > 0),
    name TEXT NOT NULL UNIQUE CHECK (length(name) BETWEEN 1 AND 120),
    checksum_sha256 TEXT NOT NULL CHECK (length(checksum_sha256) = 64 AND checksum_sha256 NOT GLOB '*[^0-9a-f]*'),
    applied_at TEXT NOT NULL CHECK (applied_at LIKE '____-__-__T__:__:__%Z' AND substr(applied_at, -1) = 'Z'),
    notes TEXT NOT NULL DEFAULT '' CHECK (length(notes) <= 500)
);

-- ---------------------------------------------------------------------------
-- Accounts, OAuth identities, sessions
-- ---------------------------------------------------------------------------

CREATE TABLE IF NOT EXISTS accounts (
    id TEXT PRIMARY KEY CHECK (length(id) = 36 AND substr(id, 15, 1) = '7' AND substr(id, 20, 1) IN ('8', '9', 'a', 'b')),
    username TEXT NOT NULL COLLATE NOCASE UNIQUE CHECK (length(username) BETWEEN 2 AND 32),
    email TEXT COLLATE NOCASE UNIQUE CHECK (email IS NULL OR (length(email) BETWEEN 3 AND 254 AND instr(email, '@') > 1)),
    display_name TEXT NOT NULL CHECK (length(display_name) BETWEEN 1 AND 64),
    avatar_storage_key TEXT CHECK (avatar_storage_key IS NULL OR length(avatar_storage_key) BETWEEN 1 AND 512),
    password_hash TEXT CHECK (password_hash IS NULL OR length(password_hash) BETWEEN 1 AND 255),
    status TEXT NOT NULL DEFAULT 'active' CHECK (status IN ('active', 'suspended', 'deleted')),
    -- Platform operator role is strictly separate from server owner/admin/member roles.
    platform_role TEXT NOT NULL DEFAULT 'user' CHECK (platform_role IN ('user', 'operator')),
    created_at TEXT NOT NULL CHECK (created_at LIKE '____-__-__T__:__:__%Z' AND substr(created_at, -1) = 'Z'),
    updated_at TEXT NOT NULL CHECK (updated_at LIKE '____-__-__T__:__:__%Z' AND substr(updated_at, -1) = 'Z'),
    deleted_at TEXT CHECK (deleted_at IS NULL OR (deleted_at LIKE '____-__-__T__:__:__%Z' AND substr(deleted_at, -1) = 'Z')),
    CHECK (status != 'deleted' OR deleted_at IS NOT NULL)
);

CREATE TABLE IF NOT EXISTS idempotency_keys (
    scope TEXT NOT NULL CHECK (length(scope) BETWEEN 1 AND 64),
    account_id TEXT NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
    key TEXT NOT NULL CHECK (length(key) BETWEEN 1 AND 128),
    request_hash TEXT NOT NULL CHECK (length(request_hash) = 64 AND request_hash NOT GLOB '*[^0-9a-f]*'),
    response_status INTEGER NOT NULL CHECK (response_status BETWEEN 100 AND 599),
    response_body_json TEXT CHECK (response_body_json IS NULL OR json_valid(response_body_json)),
    created_at TEXT NOT NULL CHECK (created_at LIKE '____-__-__T__:__:__%Z' AND substr(created_at, -1) = 'Z'),
    expires_at TEXT NOT NULL CHECK (expires_at LIKE '____-__-__T__:__:__%Z' AND substr(expires_at, -1) = 'Z' AND expires_at > created_at),
    PRIMARY KEY (scope, account_id, key)
);

CREATE TABLE IF NOT EXISTS oauth_identities (
    id TEXT PRIMARY KEY CHECK (length(id) = 36 AND substr(id, 15, 1) = '7' AND substr(id, 20, 1) IN ('8', '9', 'a', 'b')),
    account_id TEXT NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
    provider TEXT NOT NULL CHECK (provider IN ('google', 'github', 'steam')),
    provider_subject TEXT NOT NULL CHECK (length(provider_subject) BETWEEN 1 AND 255),
    created_at TEXT NOT NULL CHECK (created_at LIKE '____-__-__T__:__:__%Z' AND substr(created_at, -1) = 'Z'),
    linked_at TEXT NOT NULL CHECK (linked_at LIKE '____-__-__T__:__:__%Z' AND substr(linked_at, -1) = 'Z'),
    -- Prevents silent duplicate account creation on repeated or conflicting OAuth logins.
    UNIQUE (provider, provider_subject),
    UNIQUE (account_id, provider)
);

CREATE TABLE IF NOT EXISTS sessions (
    id TEXT PRIMARY KEY CHECK (length(id) = 36 AND substr(id, 15, 1) = '7' AND substr(id, 20, 1) IN ('8', '9', 'a', 'b')),
    account_id TEXT NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
    token_hash TEXT NOT NULL UNIQUE CHECK (length(token_hash) = 64 AND token_hash NOT GLOB '*[^0-9a-f]*'),
    remember_me INTEGER NOT NULL DEFAULT 0 CHECK (remember_me IN (0, 1)),
    created_at TEXT NOT NULL CHECK (created_at LIKE '____-__-__T__:__:__%Z' AND substr(created_at, -1) = 'Z'),
    expires_at TEXT NOT NULL CHECK (expires_at LIKE '____-__-__T__:__:__%Z' AND substr(expires_at, -1) = 'Z' AND expires_at > created_at),
    last_seen_at TEXT CHECK (last_seen_at IS NULL OR (last_seen_at LIKE '____-__-__T__:__:__%Z' AND substr(last_seen_at, -1) = 'Z')),
    revoked_at TEXT CHECK (revoked_at IS NULL OR (revoked_at LIKE '____-__-__T__:__:__%Z' AND substr(revoked_at, -1) = 'Z')),
    revoked_reason TEXT CHECK (revoked_reason IS NULL OR length(revoked_reason) <= 120)
);

-- ---------------------------------------------------------------------------
-- Servers and heartbeats
-- ---------------------------------------------------------------------------

CREATE TABLE IF NOT EXISTS servers (
    id TEXT PRIMARY KEY CHECK (length(id) = 36 AND substr(id, 15, 1) = '7' AND substr(id, 20, 1) IN ('8', '9', 'a', 'b')),
    -- UNIQUE: one account owns at most one server.
    owner_account_id TEXT NOT NULL UNIQUE REFERENCES accounts(id) ON DELETE CASCADE,
    name TEXT NOT NULL CHECK (length(name) BETWEEN 2 AND 64),
    -- SHA-256 of the host registration/heartbeat secret; plaintext secret is NEVER stored.
    secret_hash TEXT NOT NULL CHECK (length(secret_hash) = 64 AND secret_hash NOT GLOB '*[^0-9a-f]*'),
    status TEXT NOT NULL DEFAULT 'active' CHECK (status IN ('active', 'suspended', 'deleted')),
    public_endpoint TEXT CHECK (public_endpoint IS NULL OR length(public_endpoint) BETWEEN 1 AND 512),
    max_concurrent_users INTEGER NOT NULL DEFAULT 100 CHECK (max_concurrent_users BETWEEN 1 AND 100000),
    max_channels INTEGER NOT NULL DEFAULT 50 CHECK (max_channels BETWEEN 1 AND 10000),
    max_live_streams INTEGER NOT NULL DEFAULT 10 CHECK (max_live_streams BETWEEN 0 AND 1000),
    max_upload_bytes_per_user INTEGER NOT NULL DEFAULT 5000000000 CHECK (max_upload_bytes_per_user BETWEEN 0 AND 5000000000),
    max_download_bytes_per_user INTEGER NOT NULL DEFAULT 5000000000 CHECK (max_download_bytes_per_user BETWEEN 0 AND 5000000000),
    created_at TEXT NOT NULL CHECK (created_at LIKE '____-__-__T__:__:__%Z' AND substr(created_at, -1) = 'Z'),
    updated_at TEXT NOT NULL CHECK (updated_at LIKE '____-__-__T__:__:__%Z' AND substr(updated_at, -1) = 'Z'),
    deleted_at TEXT CHECK (deleted_at IS NULL OR (deleted_at LIKE '____-__-__T__:__:__%Z' AND substr(deleted_at, -1) = 'Z')),
    CHECK (status != 'deleted' OR deleted_at IS NOT NULL)
);

CREATE TABLE IF NOT EXISTS server_heartbeats (
    server_id TEXT PRIMARY KEY REFERENCES servers(id) ON DELETE CASCADE,
    status TEXT NOT NULL DEFAULT 'offline' CHECK (status IN ('online', 'offline', 'expired')),
    last_heartbeat_at TEXT CHECK (last_heartbeat_at IS NULL OR (last_heartbeat_at LIKE '____-__-__T__:__:__%Z' AND substr(last_heartbeat_at, -1) = 'Z')),
    expires_at TEXT CHECK (expires_at IS NULL OR (expires_at LIKE '____-__-__T__:__:__%Z' AND substr(expires_at, -1) = 'Z')),
    offline_since_at TEXT CHECK (offline_since_at IS NULL OR (offline_since_at LIKE '____-__-__T__:__:__%Z' AND substr(offline_since_at, -1) = 'Z')),
    recovery_count INTEGER NOT NULL DEFAULT 0 CHECK (recovery_count >= 0),
    last_recovered_at TEXT CHECK (last_recovered_at IS NULL OR (last_recovered_at LIKE '____-__-__T__:__:__%Z' AND substr(last_recovered_at, -1) = 'Z')),
    -- SHA-256 hash of the credential presented on the last authenticated heartbeat; never plaintext.
    last_auth_key_hash TEXT CHECK (last_auth_key_hash IS NULL OR (length(last_auth_key_hash) = 64 AND last_auth_key_hash NOT GLOB '*[^0-9a-f]*')),
    last_status_reason TEXT CHECK (last_status_reason IS NULL OR length(last_status_reason) <= 512),
    updated_at TEXT NOT NULL CHECK (updated_at LIKE '____-__-__T__:__:__%Z' AND substr(updated_at, -1) = 'Z'),
    CHECK (
        (status = 'online' AND last_heartbeat_at IS NOT NULL AND expires_at IS NOT NULL AND expires_at > last_heartbeat_at)
        OR status IN ('offline', 'expired')
    )
);

-- ---------------------------------------------------------------------------
-- Channels, server memberships, channel members, whitelist
-- ---------------------------------------------------------------------------

CREATE TABLE IF NOT EXISTS channels (
    id TEXT PRIMARY KEY CHECK (length(id) = 36 AND substr(id, 15, 1) = '7' AND substr(id, 20, 1) IN ('8', '9', 'a', 'b')),
    server_id TEXT NOT NULL REFERENCES servers(id) ON DELETE CASCADE,
    name TEXT NOT NULL CHECK (length(name) BETWEEN 1 AND 64),
    visibility TEXT NOT NULL DEFAULT 'public' CHECK (visibility IN ('public', 'private')),
    password_hash TEXT CHECK (password_hash IS NULL OR length(password_hash) BETWEEN 1 AND 255),
    whitelist_enabled INTEGER NOT NULL DEFAULT 0 CHECK (whitelist_enabled IN (0, 1)),
    max_members INTEGER NOT NULL DEFAULT 100 CHECK (max_members BETWEEN 1 AND 100000),
    status TEXT NOT NULL DEFAULT 'active' CHECK (status IN ('active', 'archived', 'deleted')),
    created_by_account_id TEXT REFERENCES accounts(id) ON DELETE SET NULL,
    created_at TEXT NOT NULL CHECK (created_at LIKE '____-__-__T__:__:__%Z' AND substr(created_at, -1) = 'Z'),
    updated_at TEXT NOT NULL CHECK (updated_at LIKE '____-__-__T__:__:__%Z' AND substr(updated_at, -1) = 'Z'),
    deleted_at TEXT CHECK (deleted_at IS NULL OR (deleted_at LIKE '____-__-__T__:__:__%Z' AND substr(deleted_at, -1) = 'Z')),
    -- UNIQUE (server_id, id) is the parent key for composite FKs that prevent cross-server ID substitution.
    UNIQUE (server_id, id),
    UNIQUE (server_id, name COLLATE NOCASE),
    CHECK (status != 'deleted' OR deleted_at IS NOT NULL)
);

CREATE TABLE IF NOT EXISTS server_memberships (
    id TEXT PRIMARY KEY CHECK (length(id) = 36 AND substr(id, 15, 1) = '7' AND substr(id, 20, 1) IN ('8', '9', 'a', 'b')),
    server_id TEXT NOT NULL REFERENCES servers(id) ON DELETE CASCADE,
    account_id TEXT NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
    role TEXT NOT NULL DEFAULT 'member' CHECK (role IN ('owner', 'admin', 'member')),
    status TEXT NOT NULL DEFAULT 'active' CHECK (status IN ('active', 'banned', 'left')),
    created_at TEXT NOT NULL CHECK (created_at LIKE '____-__-__T__:__:__%Z' AND substr(created_at, -1) = 'Z'),
    updated_at TEXT NOT NULL CHECK (updated_at LIKE '____-__-__T__:__:__%Z' AND substr(updated_at, -1) = 'Z'),
    UNIQUE (server_id, account_id),
    CHECK (role != 'owner' OR status = 'active')
);

-- Exactly one owner per server; enforced by data layer, not only by application checks.
CREATE UNIQUE INDEX IF NOT EXISTS uq_server_memberships_owner
    ON server_memberships (server_id) WHERE role = 'owner';

CREATE TABLE IF NOT EXISTS channel_members (
    server_id TEXT NOT NULL,
    channel_id TEXT NOT NULL,
    account_id TEXT NOT NULL,
    joined_at TEXT NOT NULL CHECK (joined_at LIKE '____-__-__T__:__:__%Z' AND substr(joined_at, -1) = 'Z'),
    muted_until_at TEXT CHECK (muted_until_at IS NULL OR (muted_until_at LIKE '____-__-__T__:__:__%Z' AND substr(muted_until_at, -1) = 'Z')),
    -- Both composite FKs must match the SAME server_id: channel and membership cannot be mixed across servers.
    FOREIGN KEY (server_id, channel_id) REFERENCES channels(server_id, id) ON DELETE CASCADE,
    FOREIGN KEY (server_id, account_id) REFERENCES server_memberships(server_id, account_id) ON DELETE CASCADE,
    PRIMARY KEY (server_id, channel_id, account_id),
    UNIQUE (channel_id, account_id)
);

CREATE TABLE IF NOT EXISTS channel_whitelist (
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
-- Messages (explicit retention) and attachment/upload metadata (5 GB cap)
-- ---------------------------------------------------------------------------

CREATE TABLE IF NOT EXISTS messages (
    id TEXT PRIMARY KEY CHECK (length(id) = 36 AND substr(id, 15, 1) = '7' AND substr(id, 20, 1) IN ('8', '9', 'a', 'b')),
    server_id TEXT NOT NULL,
    channel_id TEXT NOT NULL,
    sender_account_id TEXT REFERENCES accounts(id) ON DELETE SET NULL,
    body TEXT NOT NULL CHECK (length(body) BETWEEN 1 AND 500),
    idempotency_key TEXT CHECK (idempotency_key IS NULL OR length(idempotency_key) BETWEEN 1 AND 128),
    status TEXT NOT NULL DEFAULT 'active' CHECK (status IN ('active', 'deleted')),
    created_at TEXT NOT NULL CHECK (created_at LIKE '____-__-__T__:__:__%Z' AND substr(created_at, -1) = 'Z'),
    -- NOT permanent history: expired rows are purged by the retention job (default 90 days, see DATA_MODEL.md).
    expires_at TEXT NOT NULL CHECK (expires_at LIKE '____-__-__T__:__:__%Z' AND substr(expires_at, -1) = 'Z' AND expires_at > created_at),
    deleted_at TEXT CHECK (deleted_at IS NULL OR (deleted_at LIKE '____-__-__T__:__:__%Z' AND substr(deleted_at, -1) = 'Z')),
    delete_reason TEXT CHECK (delete_reason IS NULL OR length(delete_reason) <= 120),
    FOREIGN KEY (server_id, channel_id) REFERENCES channels(server_id, id) ON DELETE CASCADE,
    UNIQUE (channel_id, sender_account_id, idempotency_key),
    CHECK (status != 'deleted' OR deleted_at IS NOT NULL)
);

CREATE TABLE IF NOT EXISTS attachment_metadata (
    id TEXT PRIMARY KEY CHECK (length(id) = 36 AND substr(id, 15, 1) = '7' AND substr(id, 20, 1) IN ('8', '9', 'a', 'b')),
    server_id TEXT NOT NULL,
    channel_id TEXT NOT NULL,
    uploader_account_id TEXT REFERENCES accounts(id) ON DELETE SET NULL,
    message_id TEXT REFERENCES messages(id) ON DELETE SET NULL,
    file_name TEXT NOT NULL CHECK (length(file_name) BETWEEN 1 AND 255),
    mime_type TEXT NOT NULL CHECK (length(mime_type) BETWEEN 1 AND 255),
    -- Decimal 5 GB = 5,000,000,000 bytes; 0 bytes is allowed.
    size_bytes INTEGER NOT NULL CHECK (size_bytes BETWEEN 0 AND 5000000000),
    sha256 TEXT NOT NULL CHECK (length(sha256) = 64 AND sha256 NOT GLOB '*[^0-9a-f]*'),
    -- Opaque key on the host's file/object storage; D1 never holds file bytes.
    storage_key TEXT NOT NULL CHECK (length(storage_key) BETWEEN 1 AND 512),
    status TEXT NOT NULL DEFAULT 'pending' CHECK (status IN ('pending', 'committed', 'deleted')),
    created_at TEXT NOT NULL CHECK (created_at LIKE '____-__-__T__:__:__%Z' AND substr(created_at, -1) = 'Z'),
    committed_at TEXT CHECK (committed_at IS NULL OR (committed_at LIKE '____-__-__T__:__:__%Z' AND substr(committed_at, -1) = 'Z')),
    deleted_at TEXT CHECK (deleted_at IS NULL OR (deleted_at LIKE '____-__-__T__:__:__%Z' AND substr(deleted_at, -1) = 'Z')),
    expires_at TEXT CHECK (expires_at IS NULL OR (expires_at LIKE '____-__-__T__:__:__%Z' AND substr(expires_at, -1) = 'Z')),
    FOREIGN KEY (server_id, channel_id) REFERENCES channels(server_id, id) ON DELETE CASCADE,
    CHECK (status != 'committed' OR committed_at IS NOT NULL)
);

CREATE TABLE IF NOT EXISTS upload_sessions (
    id TEXT PRIMARY KEY CHECK (length(id) = 36 AND substr(id, 15, 1) = '7' AND substr(id, 20, 1) IN ('8', '9', 'a', 'b')),
    server_id TEXT NOT NULL,
    channel_id TEXT NOT NULL,
    uploader_account_id TEXT NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
    total_size_bytes INTEGER NOT NULL CHECK (total_size_bytes BETWEEN 0 AND 5000000000),
    chunk_size_bytes INTEGER NOT NULL CHECK (chunk_size_bytes BETWEEN 1 AND 16777216),
    total_chunks INTEGER NOT NULL CHECK (total_chunks BETWEEN 0 AND 5000),
    received_chunks INTEGER NOT NULL DEFAULT 0 CHECK (received_chunks >= 0 AND received_chunks <= total_chunks),
    uploaded_bytes INTEGER NOT NULL DEFAULT 0 CHECK (uploaded_bytes >= 0 AND uploaded_bytes <= total_size_bytes),
    status TEXT NOT NULL DEFAULT 'initiated' CHECK (status IN ('initiated', 'uploading', 'finalizing', 'committed', 'aborted', 'expired')),
    -- Hash of the short-lived single-purpose upload authorization token, never plaintext.
    authorization_token_hash TEXT CHECK (authorization_token_hash IS NULL OR (length(authorization_token_hash) = 64 AND authorization_token_hash NOT GLOB '*[^0-9a-f]*')),
    -- Temporary object key on the host; only metadata lives in D1.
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
    CHECK (total_chunks = (total_size_bytes + chunk_size_bytes - 1) / chunk_size_bytes),
    CHECK (status != 'committed' OR (committed_attachment_id IS NOT NULL AND committed_at IS NOT NULL))
);

CREATE TABLE IF NOT EXISTS upload_chunks (
    upload_session_id TEXT NOT NULL REFERENCES upload_sessions(id) ON DELETE CASCADE,
    chunk_index INTEGER NOT NULL CHECK (chunk_index >= 0),
    size_bytes INTEGER NOT NULL CHECK (size_bytes BETWEEN 0 AND 16777216),
    checksum_sha256 TEXT NOT NULL CHECK (length(checksum_sha256) = 64 AND checksum_sha256 NOT GLOB '*[^0-9a-f]*'),
    received_at TEXT NOT NULL CHECK (received_at LIKE '____-__-__T__:__:__%Z' AND substr(received_at, -1) = 'Z'),
    PRIMARY KEY (upload_session_id, chunk_index)
);

-- ---------------------------------------------------------------------------
-- Cross-server live directory and audit trail
-- ---------------------------------------------------------------------------

CREATE TABLE IF NOT EXISTS live_streams (
    id TEXT PRIMARY KEY CHECK (length(id) = 36 AND substr(id, 15, 1) = '7' AND substr(id, 20, 1) IN ('8', '9', 'a', 'b')),
    server_id TEXT NOT NULL,
    channel_id TEXT NOT NULL,
    host_account_id TEXT REFERENCES accounts(id) ON DELETE SET NULL,
    title TEXT NOT NULL CHECK (length(title) BETWEEN 1 AND 120),
    cover_storage_key TEXT CHECK (cover_storage_key IS NULL OR length(cover_storage_key) BETWEEN 1 AND 512),
    viewer_count INTEGER NOT NULL DEFAULT 0 CHECK (viewer_count BETWEEN 0 AND 1000000),
    approval_status TEXT NOT NULL DEFAULT 'pending' CHECK (approval_status IN ('pending', 'approved', 'rejected', 'revoked')),
    stream_status TEXT NOT NULL DEFAULT 'idle' CHECK (stream_status IN ('idle', 'live', 'ended', 'expired')),
    approved_by_account_id TEXT REFERENCES accounts(id) ON DELETE SET NULL,
    approved_at TEXT CHECK (approved_at IS NULL OR (approved_at LIKE '____-__-__T__:__:__%Z' AND substr(approved_at, -1) = 'Z')),
    heartbeat_at TEXT CHECK (heartbeat_at IS NULL OR (heartbeat_at LIKE '____-__-__T__:__:__%Z' AND substr(heartbeat_at, -1) = 'Z')),
    expires_at TEXT CHECK (expires_at IS NULL OR (expires_at LIKE '____-__-__T__:__:__%Z' AND substr(expires_at, -1) = 'Z')),
    started_at TEXT CHECK (started_at IS NULL OR (started_at LIKE '____-__-__T__:__:__%Z' AND substr(started_at, -1) = 'Z')),
    ended_at TEXT CHECK (ended_at IS NULL OR (ended_at LIKE '____-__-__T__:__:__%Z' AND substr(ended_at, -1) = 'Z')),
    created_at TEXT NOT NULL CHECK (created_at LIKE '____-__-__T__:__:__%Z' AND substr(created_at, -1) = 'Z'),
    updated_at TEXT NOT NULL CHECK (updated_at LIKE '____-__-__T__:__:__%Z' AND substr(updated_at, -1) = 'Z'),
    FOREIGN KEY (server_id, channel_id) REFERENCES channels(server_id, id) ON DELETE CASCADE,
    CHECK (approval_status != 'approved' OR approved_by_account_id IS NOT NULL),
    CHECK (stream_status != 'live' OR (approval_status = 'approved' AND heartbeat_at IS NOT NULL)),
    CHECK (expires_at IS NULL OR heartbeat_at IS NULL OR expires_at >= heartbeat_at)
);

CREATE TABLE IF NOT EXISTS audit_logs (
    id TEXT PRIMARY KEY CHECK (length(id) = 36 AND substr(id, 15, 1) = '7' AND substr(id, 20, 1) IN ('8', '9', 'a', 'b')),
    occurred_at TEXT NOT NULL CHECK (occurred_at LIKE '____-__-__T__:__:__%Z' AND substr(occurred_at, -1) = 'Z'),
    -- SET NULL keeps the audit row after account/server/channel hard deletion;
    -- actor_snapshot / target_id / details_json preserve the historical context.
    actor_account_id TEXT REFERENCES accounts(id) ON DELETE SET NULL,
    actor_snapshot TEXT NOT NULL CHECK (json_valid(actor_snapshot)),
    action TEXT NOT NULL CHECK (length(action) BETWEEN 1 AND 80),
    target_type TEXT NOT NULL CHECK (target_type IN (
        'account', 'oauth_identity', 'session', 'server', 'heartbeat', 'channel',
        'server_membership', 'channel_member', 'channel_whitelist', 'message',
        'attachment', 'upload_session', 'live_stream', 'idempotency_key'
    )),
    target_id TEXT NOT NULL CHECK (length(target_id) BETWEEN 1 AND 255),
    server_id TEXT REFERENCES servers(id) ON DELETE SET NULL,
    channel_id TEXT REFERENCES channels(id) ON DELETE SET NULL,
    result TEXT NOT NULL CHECK (result IN ('success', 'denied', 'error')),
    details_json TEXT CHECK (details_json IS NULL OR json_valid(details_json)),
    ip_hash TEXT CHECK (ip_hash IS NULL OR (length(ip_hash) = 64 AND ip_hash NOT GLOB '*[^0-9a-f]*'))
);

-- ---------------------------------------------------------------------------
-- Indexes for common control-plane queries (see docs/DATA_MODEL.md section 6)
-- ---------------------------------------------------------------------------

CREATE INDEX IF NOT EXISTS idx_oauth_identities_account ON oauth_identities (account_id);
CREATE INDEX IF NOT EXISTS idx_sessions_account_active ON sessions (account_id, revoked_at, expires_at);
CREATE INDEX IF NOT EXISTS idx_sessions_expires ON sessions (expires_at);
CREATE INDEX IF NOT EXISTS idx_servers_status_owner ON servers (status, owner_account_id);
CREATE INDEX IF NOT EXISTS idx_server_heartbeats_status_expiry ON server_heartbeats (status, expires_at);
CREATE INDEX IF NOT EXISTS idx_channels_server_status ON channels (server_id, status, visibility);
CREATE INDEX IF NOT EXISTS idx_server_memberships_account ON server_memberships (account_id, status);
CREATE INDEX IF NOT EXISTS idx_server_memberships_server_role ON server_memberships (server_id, role, status);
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
CREATE INDEX IF NOT EXISTS idx_live_streams_directory ON live_streams (stream_status, approval_status, heartbeat_at DESC);
CREATE INDEX IF NOT EXISTS idx_live_streams_server_channel ON live_streams (server_id, channel_id);
CREATE INDEX IF NOT EXISTS idx_audit_logs_occurred ON audit_logs (occurred_at DESC);
CREATE INDEX IF NOT EXISTS idx_audit_logs_target ON audit_logs (target_type, target_id, occurred_at DESC);
CREATE INDEX IF NOT EXISTS idx_audit_logs_server ON audit_logs (server_id, occurred_at DESC);
CREATE INDEX IF NOT EXISTS idx_audit_logs_actor ON audit_logs (actor_account_id, occurred_at DESC);
CREATE INDEX IF NOT EXISTS idx_idempotency_keys_expires ON idempotency_keys (expires_at);

-- @checksum-boundary: checksum_sha256 covers the SQL above this line only.
INSERT OR IGNORE INTO schema_migrations (version, name, checksum_sha256, applied_at, notes)
VALUES (
    1,
    '0001_init.sql',
    'e770f3d55e3f998686583438cf0fa1ff5ddca4a45390799666cbcc1bdd74b8c0',
    strftime('%Y-%m-%dT%H:%M:%fZ', 'now'),
    'Initial D1 schema: identity, servers, channels, retention messages, 5GB upload metadata, live directory, audit'
);
