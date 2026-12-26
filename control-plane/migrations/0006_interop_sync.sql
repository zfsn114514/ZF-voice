-- ZFVoice data scheme B: interop JWT epoch + mirror sync event log + local guests.
-- Additive only: columns on accounts and one new idempotent event table.
-- The mirror copies site voice_users/channels/channel_settings/self_hosted_servers;
-- token_epoch mirrors voice_users.token_epoch so interop JWT `ep` matches site.

ALTER TABLE accounts ADD COLUMN token_epoch INTEGER NOT NULL DEFAULT 0;
ALTER TABLE accounts ADD COLUMN is_guest INTEGER NOT NULL DEFAULT 0;
ALTER TABLE accounts ADD COLUMN pushed_to_site INTEGER NOT NULL DEFAULT 0;

CREATE TABLE IF NOT EXISTS sync_events (
    event_id TEXT PRIMARY KEY CHECK (length(event_id) BETWEEN 1 AND 128),
    entity TEXT NOT NULL CHECK (entity IN ('voice_users', 'channels', 'channel_settings', 'self_hosted_servers')),
    record_id TEXT NOT NULL CHECK (length(record_id) BETWEEN 1 AND 64),
    payload_json TEXT NOT NULL CHECK (json_valid(payload_json)),
    created_at TEXT NOT NULL CHECK (created_at LIKE '____-__-__T__:__:__%Z' AND substr(created_at, -1) = 'Z'),
    applied_at TEXT CHECK (applied_at IS NULL OR (applied_at LIKE '____-__-__T__:__:__%Z' AND substr(applied_at, -1) = 'Z' AND applied_at >= created_at))
);

CREATE INDEX IF NOT EXISTS idx_sync_events_entity ON sync_events (entity, record_id);

-- @checksum-boundary: checksum_sha256 covers the SQL above this line only.
INSERT OR IGNORE INTO schema_migrations (version, name, checksum_sha256, applied_at, notes)
VALUES (
    6,
    '0006_interop_sync.sql',
    'ba200f4156ebb4adb585db80960224231a2eafc23dc6fe0d6c98943c80040041',
    strftime('%Y-%m-%dT%H:%M:%fZ', 'now'),
    'Interop JWT token_epoch, local guest flag and mirror sync event log'
);
