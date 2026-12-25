-- ZFVoice B-04: OAuth authorization state (PKCE + nonce), pending link confirmation
-- and public-endpoint idempotency for /v1/auth/oauth/*.
-- Additive only: new tables and indexes, no ALTER TABLE and no table rebuild.
-- Security: `state` and `linkToken` plaintext values are only ever returned to the
-- client; only their SHA-256 hashes are stored here. PKCE `code_verifier` is a
-- server-generated secret kept in D1 until the one-time state is consumed.

CREATE TABLE IF NOT EXISTS oauth_authorization_states (
    id TEXT PRIMARY KEY CHECK (length(id) = 36 AND substr(id, 15, 1) = '7' AND substr(id, 20, 1) IN ('8', '9', 'a', 'b')),
    state_hash TEXT NOT NULL UNIQUE CHECK (length(state_hash) = 64 AND state_hash NOT GLOB '*[^0-9a-f]*'),
    provider TEXT NOT NULL CHECK (provider IN ('google', 'github', 'steam')),
    intent TEXT NOT NULL CHECK (intent IN ('login', 'link')),
    link_account_id TEXT REFERENCES accounts(id) ON DELETE CASCADE,
    redirect_uri TEXT NOT NULL CHECK (length(redirect_uri) BETWEEN 9 AND 2048 AND redirect_uri LIKE 'https://%'),
    code_verifier TEXT NOT NULL CHECK (length(code_verifier) BETWEEN 43 AND 128 AND code_verifier NOT GLOB '*[^A-Za-z0-9_-]*'),
    nonce TEXT CHECK (nonce IS NULL OR (length(nonce) BETWEEN 16 AND 256 AND nonce NOT GLOB '*[^A-Za-z0-9_-]*')),
    created_at TEXT NOT NULL CHECK (created_at LIKE '____-__-__T__:__:__%Z' AND substr(created_at, -1) = 'Z'),
    expires_at TEXT NOT NULL CHECK (expires_at LIKE '____-__-__T__:__:__%Z' AND substr(expires_at, -1) = 'Z' AND expires_at > created_at),
    consumed_at TEXT CHECK (consumed_at IS NULL OR (consumed_at LIKE '____-__-__T__:__:__%Z' AND substr(consumed_at, -1) = 'Z' AND consumed_at >= created_at AND consumed_at <= expires_at)),
    -- link intent must be bound to the authenticated account; login intent never is.
    CHECK ((intent = 'login' AND link_account_id IS NULL) OR (intent = 'link' AND link_account_id IS NOT NULL))
);

CREATE INDEX IF NOT EXISTS idx_oauth_authorization_states_expires ON oauth_authorization_states (expires_at);
CREATE INDEX IF NOT EXISTS idx_oauth_authorization_states_account ON oauth_authorization_states (link_account_id);

-- One-time confirmation tokens issued by the callback when an authenticated user
-- links a new provider identity. Only the token hash and the pending provider
-- profile are stored; the identity row is inserted only after /v1/auth/oauth/link.
CREATE TABLE IF NOT EXISTS oauth_link_requests (
    id TEXT PRIMARY KEY CHECK (length(id) = 36 AND substr(id, 15, 1) = '7' AND substr(id, 20, 1) IN ('8', '9', 'a', 'b')),
    token_hash TEXT NOT NULL UNIQUE CHECK (length(token_hash) = 64 AND token_hash NOT GLOB '*[^0-9a-f]*'),
    account_id TEXT NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
    provider TEXT NOT NULL CHECK (provider IN ('google', 'github', 'steam')),
    provider_subject TEXT NOT NULL CHECK (length(provider_subject) BETWEEN 1 AND 255),
    display_name TEXT NOT NULL CHECK (length(display_name) BETWEEN 1 AND 64),
    avatar_url TEXT CHECK (avatar_url IS NULL OR (length(avatar_url) BETWEEN 1 AND 512 AND avatar_url LIKE 'https://%')),
    created_at TEXT NOT NULL CHECK (created_at LIKE '____-__-__T__:__:__%Z' AND substr(created_at, -1) = 'Z'),
    expires_at TEXT NOT NULL CHECK (expires_at LIKE '____-__-__T__:__:__%Z' AND substr(expires_at, -1) = 'Z' AND expires_at > created_at),
    consumed_at TEXT CHECK (consumed_at IS NULL OR (consumed_at LIKE '____-__-__T__:__:__%Z' AND substr(consumed_at, -1) = 'Z' AND consumed_at >= created_at AND consumed_at <= expires_at))
);

CREATE INDEX IF NOT EXISTS idx_oauth_link_requests_account ON oauth_link_requests (account_id, expires_at);

-- Idempotency records for public OAuth endpoints (start/callback). The shared
-- idempotency_keys table requires an account principal, which does not exist yet
-- for anonymous OAuth flows; this table stores the same replay contract keyed by
-- (scope, key) and binds the stored response to a request fingerprint + principal.
CREATE TABLE IF NOT EXISTS oauth_idempotency_keys (
    scope TEXT NOT NULL CHECK (length(scope) BETWEEN 1 AND 64),
    key TEXT NOT NULL CHECK (length(key) BETWEEN 1 AND 128),
    principal TEXT NOT NULL CHECK (length(principal) BETWEEN 1 AND 80),
    request_hash TEXT NOT NULL CHECK (length(request_hash) = 64 AND request_hash NOT GLOB '*[^0-9a-f]*'),
    response_status INTEGER NOT NULL CHECK (response_status BETWEEN 100 AND 599),
    response_body_json TEXT CHECK (response_body_json IS NULL OR json_valid(response_body_json)),
    created_at TEXT NOT NULL CHECK (created_at LIKE '____-__-__T__:__:__%Z' AND substr(created_at, -1) = 'Z'),
    expires_at TEXT NOT NULL CHECK (expires_at LIKE '____-__-__T__:__:__%Z' AND substr(expires_at, -1) = 'Z' AND expires_at > created_at),
    PRIMARY KEY (scope, key)
);

CREATE INDEX IF NOT EXISTS idx_oauth_idempotency_keys_expires ON oauth_idempotency_keys (expires_at);

-- @checksum-boundary: checksum_sha256 covers the SQL above this line only.
INSERT OR IGNORE INTO schema_migrations (version, name, checksum_sha256, applied_at, notes)
VALUES (
    5,
    '0005_oauth_states.sql',
    '643791245188e14e3b3c0d2d3cfa28dd4f87270af0b5c914a9b5b487c5e81d23',
    strftime('%Y-%m-%dT%H:%M:%fZ', 'now'),
    'OAuth authorization states (PKCE/nonce), pending link requests and public OAuth idempotency keys'
);
