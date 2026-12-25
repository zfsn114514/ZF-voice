-- ZFVoice B-02: additive schema change example (D1 / SQLite compatible).
-- Demonstrates the safe ALTER TABLE ADD COLUMN path: constant non-NULL default,
-- no PRIMARY KEY / UNIQUE / FK on the added column, CHECK restricted to the new column.
-- Applied by Wrangler / `cf d1 migrations apply` in one implicit transaction.

ALTER TABLE channels ADD COLUMN description TEXT NOT NULL DEFAULT '' CHECK (length(description) <= 500);

-- @checksum-boundary: checksum_sha256 covers the SQL above this line only.
INSERT OR IGNORE INTO schema_migrations (version, name, checksum_sha256, applied_at, notes)
VALUES (
    2,
    '0002_channel_description.sql',
    'b6e7b3f7ea5fd8effe7987eb2a16ef0bde9d9a8335a97b872352514899eebb17',
    strftime('%Y-%m-%dT%H:%M:%fZ', 'now'),
    'Additive example: channels.description with constant default; no table rebuild'
);
