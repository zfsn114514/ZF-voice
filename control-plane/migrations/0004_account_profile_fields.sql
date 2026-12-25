-- ZFVoice B-03: additive account profile columns for /v1/users/me/profile (contract v1 UserProfile).
-- Additive only: constant defaults, CHECK restricted to each new column, no table rebuild.
-- profile_version is the optimistic-concurrency version (>= 1); API field: version.
-- avatar_url is a public HTTPS URL; local avatar_storage_key remains for server-side assets.

ALTER TABLE accounts ADD COLUMN avatar_url TEXT CHECK (avatar_url IS NULL OR (length(avatar_url) BETWEEN 1 AND 512 AND avatar_url LIKE 'https://%'));
ALTER TABLE accounts ADD COLUMN bio TEXT NOT NULL DEFAULT '' CHECK (length(bio) <= 280);
ALTER TABLE accounts ADD COLUMN status_message TEXT NOT NULL DEFAULT '' CHECK (length(status_message) <= 120);
ALTER TABLE accounts ADD COLUMN profile_version INTEGER NOT NULL DEFAULT 1 CHECK (profile_version >= 1);

-- @checksum-boundary: checksum_sha256 covers the SQL above this line only.
INSERT OR IGNORE INTO schema_migrations (version, name, checksum_sha256, applied_at, notes)
VALUES (
    4,
    '0004_account_profile_fields.sql',
    'abe451c76106233121780178aa60e2f5a932852998ced5d7ef3cb91f6ca9aec2',
    strftime('%Y-%m-%dT%H:%M:%fZ', 'now'),
    'Additive account profile columns: avatar_url, bio, status_message, profile_version'
);
