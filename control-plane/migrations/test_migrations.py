"""B-02 D1 migrations verification using Python 3.13 stdlib sqlite3 + unittest.

Runs the real SQL migration files on an in-memory SQLite database with FK
enforcement enabled, mirroring Cloudflare D1's default FK enforcement and
per-migration implicit transaction semantics. No external dependencies.
"""

from __future__ import annotations

import hashlib
import pathlib
import sqlite3
import unittest

MIGRATIONS_DIR = pathlib.Path(__file__).resolve().parent
MIGRATION_FILES = sorted(MIGRATIONS_DIR.glob("[0-9]*.sql"))
CHECKSUM_BOUNDARY = "-- @checksum-boundary:"

T0 = "2026-12-25T00:00:00.000Z"
T1 = "2026-12-25T00:01:00.000Z"
T2 = "2026-12-25T00:02:00.000Z"
T3 = "2026-12-25T00:03:00.000Z"
T4 = "2026-12-25T00:04:00.000Z"
T5 = "2026-12-25T00:05:00.000Z"

MAX_ATTACHMENT_BYTES = 5_000_000_000
MAX_CHUNK_BYTES = 16_777_216
ZERO_HASH = "0" * 64


def uuid7(n: int) -> str:
    """Deterministic UUIDv7-shaped string: version nibble 7, RFC4122 variant."""
    return f"01950000-0000-7000-8000-{n:012d}"


def sha256_hex(value: str) -> str:
    return hashlib.sha256(value.encode("utf-8")).hexdigest()


def canonical_checksum(sql: str) -> str:
    """Checksum of the migration body before the checksum boundary comment."""
    return sha256_hex(sql.split(CHECKSUM_BOUNDARY, 1)[0])


def split_statements(sql: str) -> list[str]:
    """Split SQL into complete statements while preserving comments and strings."""
    statements: list[str] = []
    buffer: list[str] = []
    for line in sql.splitlines(keepends=True):
        buffer.append(line)
        chunk = "".join(buffer)
        if sqlite3.complete_statement(chunk):
            statement = chunk.strip()
            if statement:
                statements.append(statement)
            buffer.clear()
    remainder = "".join(buffer).strip()
    if remainder:
        statements.append(remainder)
    return statements


def new_connection() -> sqlite3.Connection:
    # isolation_level=None disables Python's implicit transactions so each migration
    # can be wrapped in an explicit BEGIN/COMMIT/ROLLBACK like D1's implicit transaction.
    conn = sqlite3.connect(":memory:", isolation_level=None)
    conn.execute("PRAGMA foreign_keys = ON")
    return conn


def apply_sql_in_transaction(conn: sqlite3.Connection, sql: str) -> None:
    conn.execute("BEGIN")
    try:
        for statement in split_statements(sql):
            conn.execute(statement)
    except Exception:
        conn.execute("ROLLBACK")
        raise
    conn.execute("COMMIT")


def migration_version(path: pathlib.Path) -> int:
    return int(path.name.split("_", 1)[0])


def is_version_applied(conn: sqlite3.Connection, version: int) -> bool:
    has_table = conn.execute(
        "SELECT 1 FROM sqlite_master WHERE type='table' AND name='schema_migrations'"
    ).fetchone()
    if not has_table:
        return False
    return conn.execute(
        "SELECT 1 FROM schema_migrations WHERE version = ?", (version,)
    ).fetchone() is not None


def apply_migration(conn: sqlite3.Connection, path: pathlib.Path, *, force: bool = False) -> str:
    """Apply one migration unless its version is already recorded (mirrors D1 bookkeeping).

    `force=True` executes the SQL unconditionally, used to test raw DDL idempotency.
    """
    sql = path.read_text(encoding="utf-8")
    version = migration_version(path)
    if not force and is_version_applied(conn, version):
        return canonical_checksum(sql)
    apply_sql_in_transaction(conn, sql)
    return canonical_checksum(sql)


def apply_all_migrations(conn: sqlite3.Connection) -> dict[int, tuple[str, str]]:
    applied: dict[int, tuple[str, str]] = {}
    for path in MIGRATION_FILES:
        applied[migration_version(path)] = (path.name, apply_migration(conn, path))
    return applied


class MigrationTestBase(unittest.TestCase):
    def setUp(self) -> None:
        self.conn = new_connection()
        self.expected = apply_all_migrations(self.conn)
        self._seq = 100

    def tearDown(self) -> None:
        self.conn.close()

    def next_id(self) -> str:
        self._seq += 1
        return uuid7(self._seq)

    def add_account(
        self,
        username: str | None = None,
        *,
        email: str | None = None,
        status: str = "active",
        deleted_at: str | None = None,
    ) -> str:
        account_id = self.next_id()
        name = username or f"user_{self._seq}"
        self.conn.execute(
            """INSERT INTO accounts
               (id, username, email, display_name, password_hash, status, created_at, updated_at, deleted_at)
               VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)""",
            (
                account_id,
                name,
                email if email is not None else f"{name}@example.test",
                name,
                sha256_hex(f"pw-{name}"),
                status,
                T0,
                T1,
                deleted_at,
            ),
        )
        return account_id

    def add_oauth_identity(
        self,
        account_id: str,
        provider: str = "google",
        subject: str = "sub-1",
    ) -> str:
        identity_id = self.next_id()
        self.conn.execute(
            """INSERT INTO oauth_identities
               (id, account_id, provider, provider_subject, created_at, linked_at)
               VALUES (?, ?, ?, ?, ?, ?)""",
            (identity_id, account_id, provider, subject, T0, T0),
        )
        return identity_id

    def add_server(
        self,
        owner_account_id: str,
        name: str = "Alpha Server",
        *,
        secret: str = "host-secret-placeholder",
    ) -> str:
        server_id = self.next_id()
        self.conn.execute(
            """INSERT INTO servers
               (id, owner_account_id, name, secret_hash, status, created_at, updated_at)
               VALUES (?, ?, ?, ?, 'active', ?, ?)""",
            (server_id, owner_account_id, name, sha256_hex(secret), T0, T1),
        )
        self.conn.execute(
            """INSERT INTO server_memberships
               (id, server_id, account_id, role, status, created_at, updated_at)
               VALUES (?, ?, ?, 'owner', 'active', ?, ?)""",
            (self.next_id(), server_id, owner_account_id, T0, T1),
        )
        return server_id

    def add_channel(
        self,
        server_id: str,
        name: str = "general",
        *,
        visibility: str = "public",
        password_hash: str | None = None,
        whitelist_enabled: int = 0,
        created_by: str | None = None,
    ) -> str:
        channel_id = self.next_id()
        self.conn.execute(
            """INSERT INTO channels
               (id, server_id, name, visibility, password_hash, whitelist_enabled,
                created_by_account_id, created_at, updated_at)
               VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)""",
            (
                channel_id,
                server_id,
                name,
                visibility,
                password_hash,
                whitelist_enabled,
                created_by,
                T0,
                T1,
            ),
        )
        return channel_id

    def add_membership(
        self, server_id: str, account_id: str, role: str = "member"
    ) -> str:
        membership_id = self.next_id()
        self.conn.execute(
            """INSERT INTO server_memberships
               (id, server_id, account_id, role, status, created_at, updated_at)
               VALUES (?, ?, ?, ?, 'active', ?, ?)""",
            (membership_id, server_id, account_id, role, T0, T1),
        )
        return membership_id

    def add_audit(
        self,
        actor_account_id: str | None,
        action: str,
        target_type: str,
        target_id: str,
        *,
        server_id: str | None = None,
        channel_id: str | None = None,
    ) -> str:
        audit_id = self.next_id()
        self.conn.execute(
            """INSERT INTO audit_logs
               (id, occurred_at, actor_account_id, actor_snapshot, action,
                target_type, target_id, server_id, channel_id, result, details_json, ip_hash)
               VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 'success', ?, ?)""",
            (
                audit_id,
                T1,
                actor_account_id,
                '{"id":"snapshot-id","username":"snapshot-name"}',
                action,
                target_type,
                target_id,
                server_id,
                channel_id,
                '{"note":"unit-test"}',
                ZERO_HASH,
            ),
        )
        return audit_id


class TestMigrationVersioning(unittest.TestCase):
    def setUp(self) -> None:
        self.conn = new_connection()

    def tearDown(self) -> None:
        self.conn.close()

    def test_apply_records_versions_and_checksums(self) -> None:
        expected = apply_all_migrations(self.conn)
        rows = self.conn.execute(
            "SELECT version, name, checksum_sha256, applied_at FROM schema_migrations ORDER BY version"
        ).fetchall()
        self.assertEqual(len(rows), len(expected))
        for version, name, checksum, applied_at in rows:
            self.assertIn(version, expected)
            self.assertEqual((name, checksum), expected[version])
            self.assertRegex(applied_at, r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z$")
        self.assertEqual(self.conn.execute("PRAGMA foreign_key_check").fetchall(), [])
        self.assertEqual(self.conn.execute("PRAGMA quick_check").fetchone()[0], "ok")

    def test_migrations_are_repeatable_and_version_rows_do_not_duplicate(self) -> None:
        expected = apply_all_migrations(self.conn)
        apply_all_migrations(self.conn)  # second pass skips recorded versions
        rows = self.conn.execute(
            "SELECT version, name, checksum_sha256 FROM schema_migrations ORDER BY version"
        ).fetchall()
        self.assertEqual([(v, n, c) for v, (n, c) in expected.items()], rows)
        # 0001 uses CREATE TABLE/INDEX IF NOT EXISTS + INSERT OR IGNORE: raw re-run is safe.
        apply_migration(self.conn, MIGRATIONS_DIR / "0001_init.sql", force=True)
        # 0002 uses ALTER TABLE ADD COLUMN (no IF NOT EXISTS in SQLite/D1): version guard is required.
        with self.assertRaises(sqlite3.OperationalError):
            apply_migration(self.conn, MIGRATIONS_DIR / "0002_channel_description.sql", force=True)
        self.assertEqual(
            self.conn.execute("SELECT COUNT(*) FROM schema_migrations WHERE version = 1").fetchone()[0],
            1,
        )
        self.assertEqual(self.conn.execute("PRAGMA foreign_key_check").fetchall(), [])

    def test_partial_failure_of_migration_rolls_back_entire_file(self) -> None:
        apply_all_migrations(self.conn)
        before = self.conn.execute("SELECT version, name FROM schema_migrations ORDER BY version").fetchall()
        broken_sql = """
        CREATE TABLE migrations_rollback_probe (id TEXT PRIMARY KEY);
        INSERT INTO migrations_rollback_probe (id) VALUES ('01950000-0000-7000-8000-000000000001');
        INSERT INTO schema_migrations (version, name, checksum_sha256, applied_at)
        VALUES (99, '00099_broken.sql', 'not-a-valid-sha256', '2026-12-25T00:00:00.000Z');
        """
        with self.assertRaises(sqlite3.IntegrityError):
            apply_sql_in_transaction(self.conn, broken_sql)
        exists = self.conn.execute(
            "SELECT 1 FROM sqlite_master WHERE type='table' AND name='migrations_rollback_probe'"
        ).fetchone()
        self.assertIsNone(exists, "DDL and DML from failed migration must be rolled back")
        self.assertEqual(
            self.conn.execute("SELECT version, name FROM schema_migrations ORDER BY version").fetchall(),
            before,
        )


class TestIdentityAndServerOwnership(MigrationTestBase):
    def test_duplicate_oauth_identity_is_rejected(self) -> None:
        a1 = self.add_account("alice")
        a2 = self.add_account("bob")
        self.add_oauth_identity(a1, "google", "google-sub-1")
        # Same provider + subject mapped to a different account: silent duplicate forbidden.
        with self.assertRaises(sqlite3.IntegrityError):
            self.add_oauth_identity(a2, "google", "google-sub-1")
        # One identity per provider per account.
        with self.assertRaises(sqlite3.IntegrityError):
            self.add_oauth_identity(a1, "google", "google-sub-2")
        # Distinct provider for same account, or same subject on distinct provider, is allowed.
        self.add_oauth_identity(a1, "github", "google-sub-1")
        self.add_oauth_identity(a2, "steam", "steam-sub-1")
        self.assertEqual(self.conn.execute("SELECT COUNT(*) FROM oauth_identities").fetchone()[0], 3)

    def test_concurrent_registration_conflict_transaction_and_unique_constraint(self) -> None:
        """Interleaved check-then-insert registrations: unique index + rollback prevents duplicates."""
        subject = "concurrent-subject"
        # Registration A: checks then writes account + identity + idempotency + audit, commits.
        self.conn.execute("BEGIN")
        self.assertIsNone(
            self.conn.execute(
                "SELECT 1 FROM oauth_identities WHERE provider='google' AND provider_subject=?",
                (subject,),
            ).fetchone()
        )
        acct_a = self.add_account("race_a")
        self.add_oauth_identity(acct_a, "google", subject)
        self.conn.execute("COMMIT")

        # Registration B had already passed its own check before A committed; now its insert fails.
        self.conn.execute("BEGIN")
        acct_b = self.add_account("race_b")
        with self.assertRaises(sqlite3.IntegrityError):
            self.add_oauth_identity(acct_b, "google", subject)
        self.conn.execute("ROLLBACK")

        self.assertEqual(
            self.conn.execute("SELECT COUNT(*) FROM oauth_identities WHERE provider_subject=?", (subject,)).fetchone()[0],
            1,
        )
        self.assertIsNone(self.conn.execute("SELECT 1 FROM accounts WHERE username='race_b'").fetchone())
        # Case-insensitive duplicate username/email also blocked by data layer.
        with self.assertRaises(sqlite3.IntegrityError):
            self.add_account("RACE_A", email="other@example.test")
        with self.assertRaises(sqlite3.IntegrityError):
            self.add_account("race_c", email="RACE_A@example.test")

    def test_one_server_per_account_and_one_owner_per_server(self) -> None:
        owner = self.add_account("owner")
        other = self.add_account("other")
        s1 = self.add_server(owner, "First")
        with self.assertRaises(sqlite3.IntegrityError):
            self.add_server(owner, "Second")
        self.add_server(other, "Other Server")
        with self.assertRaises(sqlite3.IntegrityError):
            self.add_membership(s1, other, role="owner")
        self.assertEqual(
            self.conn.execute(
                "SELECT COUNT(*) FROM server_memberships WHERE server_id=? AND role='owner'", (s1,)
            ).fetchone()[0],
            1,
        )

    def test_sessions_and_hashes_never_store_plaintext_secrets(self) -> None:
        account_id = self.add_account("session_user")
        self.conn.execute(
            """INSERT INTO sessions (id, account_id, token_hash, created_at, expires_at)
               VALUES (?, ?, ?, ?, ?)""",
            (self.next_id(), account_id, sha256_hex("raw-token"), T0, T2),
        )
        with self.assertRaises(sqlite3.IntegrityError):
            self.conn.execute(
                """INSERT INTO sessions (id, account_id, token_hash, created_at, expires_at)
                   VALUES (?, ?, ?, ?, ?)""",
                (self.next_id(), account_id, "raw-token", T0, T2),
            )
        with self.assertRaises(sqlite3.IntegrityError):
            self.conn.execute(
                """INSERT INTO sessions (id, account_id, token_hash, created_at, expires_at)
                   VALUES (?, ?, ?, ?, ?)""",
                (self.next_id(), account_id, sha256_hex("short"), T2, T1),
            )
        server_id = self.add_server(account_id, "Secret Server")
        with self.assertRaises(sqlite3.IntegrityError):
            self.conn.execute(
                "INSERT INTO servers (id, owner_account_id, name, secret_hash, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?)",
                (self.next_id(), self.add_account("bad_owner"), "Bad", "plaintext-secret", T0, T1),
            )
        self.conn.execute(
            """INSERT INTO server_heartbeats
               (server_id, status, last_heartbeat_at, expires_at, last_auth_key_hash, updated_at)
               VALUES (?, 'online', ?, ?, ?, ?)""",
            (server_id, T1, T2, sha256_hex("host-secret-placeholder"), T1),
        )
        with self.assertRaises(sqlite3.IntegrityError):
            self.conn.execute(
                "UPDATE server_heartbeats SET last_auth_key_hash = ? WHERE server_id = ?",
                ("plaintext-secret", server_id),
            )


class TestCrossServerBoundary(MigrationTestBase):
    def setUp(self) -> None:
        super().setUp()
        self.owner_a = self.add_account("owner_a")
        self.owner_b = self.add_account("owner_b")
        self.member = self.add_account("member")
        self.server_a = self.add_server(self.owner_a, "Server A")
        self.server_b = self.add_server(self.owner_b, "Server B")
        self.channel_a = self.add_channel(self.server_a, "general")
        self.add_membership(self.server_b, self.member)

    def test_channel_members_cannot_mix_server_and_channel_ids(self) -> None:
        # Valid: channel A + membership in A.
        self.conn.execute(
            "INSERT INTO channel_members (server_id, channel_id, account_id, joined_at) VALUES (?, ?, ?, ?)",
            (self.server_a, self.channel_a, self.owner_a, T1),
        )
        # Attack 1: substitute server_id=B while pointing to channel A (channel belongs to A).
        with self.assertRaises(sqlite3.IntegrityError):
            self.conn.execute(
                "INSERT INTO channel_members (server_id, channel_id, account_id, joined_at) VALUES (?, ?, ?, ?)",
                (self.server_b, self.channel_a, self.member, T1),
            )
        # Attack 2: channel A + account that is only a member of server B.
        with self.assertRaises(sqlite3.IntegrityError):
            self.conn.execute(
                "INSERT INTO channel_members (server_id, channel_id, account_id, joined_at) VALUES (?, ?, ?, ?)",
                (self.server_a, self.channel_a, self.member, T1),
            )

    def test_whitelist_messages_attachments_uploads_streams_enforce_channel_server_pair(self) -> None:
        with self.assertRaises(sqlite3.IntegrityError):
            self.conn.execute(
                """INSERT INTO channel_whitelist (server_id, channel_id, account_id, created_at)
                   VALUES (?, ?, ?, ?)""",
                (self.server_b, self.channel_a, self.member, T1),
            )
        with self.assertRaises(sqlite3.IntegrityError):
            self.conn.execute(
                """INSERT INTO messages (id, server_id, channel_id, sender_account_id, body, created_at, expires_at)
                   VALUES (?, ?, ?, ?, 'hi', ?, ?)""",
                (self.next_id(), self.server_b, self.channel_a, self.owner_b, T1, T2),
            )
        with self.assertRaises(sqlite3.IntegrityError):
            self.conn.execute(
                """INSERT INTO attachment_metadata
                   (id, server_id, channel_id, file_name, mime_type, size_bytes, sha256, storage_key, created_at)
                   VALUES (?, ?, ?, 'a.txt', 'text/plain', 1, ?, 'key', ?)""",
                (self.next_id(), self.server_b, self.channel_a, ZERO_HASH, T1),
            )
        with self.assertRaises(sqlite3.IntegrityError):
            self.conn.execute(
                """INSERT INTO upload_sessions
                   (id, server_id, channel_id, uploader_account_id, total_size_bytes, chunk_size_bytes,
                    total_chunks, storage_key, created_at, expires_at)
                   VALUES (?, ?, ?, ?, 0, 1048576, 0, 'tmp-key', ?, ?)""",
                (self.next_id(), self.server_b, self.channel_a, self.member, T1, T2),
            )
        with self.assertRaises(sqlite3.IntegrityError):
            self.conn.execute(
                """INSERT INTO live_streams
                   (id, server_id, channel_id, title, created_at, updated_at)
                   VALUES (?, ?, ?, 'stream', ?, ?)""",
                (self.next_id(), self.server_b, self.channel_a, T1, T1),
            )
        # Valid whitelist entry with matching server/channel/membership succeeds.
        self.conn.execute(
            """INSERT INTO channel_whitelist (server_id, channel_id, account_id, created_at)
               VALUES (?, ?, ?, ?)""",
            (self.server_a, self.channel_a, self.owner_a, T1),
        )


class TestAttachmentAndUploadMetadata(MigrationTestBase):
    def setUp(self) -> None:
        super().setUp()
        self.account_id = self.add_account("uploader")
        self.server_id = self.add_server(self.account_id, "Upload Server")
        self.channel_id = self.add_channel(self.server_id, "files")
        self.conn.execute(
            "INSERT INTO channel_members (server_id, channel_id, account_id, joined_at) VALUES (?, ?, ?, ?)",
            (self.server_id, self.channel_id, self.account_id, T1),
        )

    def _add_attachment(self, size_bytes: int, suffix: str = "") -> str:
        attachment_id = self.next_id()
        self.conn.execute(
            """INSERT INTO attachment_metadata
               (id, server_id, channel_id, uploader_account_id, file_name, mime_type,
                size_bytes, sha256, storage_key, status, created_at, committed_at)
               VALUES (?, ?, ?, ?, ?, 'application/octet-stream', ?, ?, ?, 'committed', ?, ?)""",
            (
                attachment_id,
                self.server_id,
                self.channel_id,
                self.account_id,
                f"file{suffix}.bin",
                size_bytes,
                ZERO_HASH,
                f"host-key-{attachment_id}",
                T1,
                T1,
            ),
        )
        return attachment_id

    def _add_upload_session(self, total_size_bytes: int, chunk_size: int = MAX_CHUNK_BYTES) -> str:
        total_chunks = (total_size_bytes + chunk_size - 1) // chunk_size
        session_id = self.next_id()
        self.conn.execute(
            """INSERT INTO upload_sessions
               (id, server_id, channel_id, uploader_account_id, total_size_bytes,
                chunk_size_bytes, total_chunks, storage_key, created_at, updated_at, expires_at)
               VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)""",
            (
                session_id,
                self.server_id,
                self.channel_id,
                self.account_id,
                total_size_bytes,
                chunk_size,
                total_chunks,
                f"tmp-{session_id}",
                T1,
                T1,
                T5,
            ),
        )
        return session_id

    def test_5gb_boundary_and_zero_byte_allowed(self) -> None:
        self._add_attachment(0, "-zero")
        self._add_attachment(MAX_ATTACHMENT_BYTES, "-max")
        self._add_upload_session(0)
        self._add_upload_session(MAX_ATTACHMENT_BYTES)
        with self.assertRaises(sqlite3.IntegrityError):
            self._add_attachment(MAX_ATTACHMENT_BYTES + 1, "-over")
        with self.assertRaises(sqlite3.IntegrityError):
            self._add_attachment(-1, "-negative")
        with self.assertRaises(sqlite3.IntegrityError):
            self._add_upload_session(MAX_ATTACHMENT_BYTES + 1)
        self.assertEqual(self.conn.execute("SELECT COUNT(*) FROM attachment_metadata").fetchone()[0], 2)

    def test_chunk_resume_metadata_and_state_machine_checks(self) -> None:
        session_id = self._add_upload_session(MAX_ATTACHMENT_BYTES)
        # Chunk metadata: idempotent per (session, chunk_index) and checksum required.
        self.conn.execute(
            """INSERT INTO upload_chunks (upload_session_id, chunk_index, size_bytes, checksum_sha256, received_at)
               VALUES (?, 0, ?, ?, ?)""",
            (session_id, MAX_CHUNK_BYTES, ZERO_HASH, T2),
        )
        with self.assertRaises(sqlite3.IntegrityError):
            self.conn.execute(
                """INSERT INTO upload_chunks (upload_session_id, chunk_index, size_bytes, checksum_sha256, received_at)
                   VALUES (?, 0, ?, ?, ?)""",
                (session_id, MAX_CHUNK_BYTES, ZERO_HASH, T3),
            )
        with self.assertRaises(sqlite3.IntegrityError):
            self.conn.execute(
                """INSERT INTO upload_chunks (upload_session_id, chunk_index, size_bytes, checksum_sha256, received_at)
                   VALUES (?, 1, ?, 'not-a-sha256', ?)""",
                (session_id, 1024, T3),
            )
        # Resume progress cannot exceed declared total size or total chunks.
        with self.assertRaises(sqlite3.IntegrityError):
            self.conn.execute(
                "UPDATE upload_sessions SET uploaded_bytes = ? WHERE id = ?",
                (MAX_ATTACHMENT_BYTES + 1, session_id),
            )
        with self.assertRaises(sqlite3.IntegrityError):
            self.conn.execute(
                "UPDATE upload_sessions SET received_chunks = total_chunks + 1 WHERE id = ?",
                (session_id,),
            )
        with self.assertRaises(sqlite3.IntegrityError):
            self.conn.execute(
                "UPDATE upload_sessions SET total_chunks = 999 WHERE id = ?",
                (session_id,),
            )
        # Completed state requires an attachment and commit timestamp.
        with self.assertRaises(sqlite3.IntegrityError):
            self.conn.execute(
                "UPDATE upload_sessions SET status = 'completed' WHERE id = ?",
                (session_id,),
            )
        attachment_id = self._add_attachment(MAX_ATTACHMENT_BYTES, "-committed")
        self.conn.execute(
            """UPDATE upload_sessions
               SET status = 'completed', committed_attachment_id = ?, committed_at = ?,
                   received_chunks = total_chunks, uploaded_bytes = total_size_bytes
               WHERE id = ?""",
            (attachment_id, T4, session_id),
        )
        self.assertEqual(
            self.conn.execute("SELECT status FROM upload_sessions WHERE id=?", (session_id,)).fetchone()[0],
            "completed",
        )


class TestDeletionAndAudit(MigrationTestBase):
    def test_channel_server_account_deletion_cascades_and_audit_survives(self) -> None:
        account = self.add_account("deleteme")
        server = self.add_server(account, "Owned")
        channel = self.add_channel(server, "general", created_by=account)
        self.conn.execute(
            "INSERT INTO channel_members (server_id, channel_id, account_id, joined_at) VALUES (?, ?, ?, ?)",
            (server, channel, account, T1),
        )
        self.conn.execute(
            """INSERT INTO server_heartbeats (server_id, status, last_heartbeat_at, expires_at, updated_at)
               VALUES (?, 'online', ?, ?, ?)""",
            (server, T1, T2, T1),
        )
        message_id = self.next_id()
        self.conn.execute(
            """INSERT INTO messages (id, server_id, channel_id, sender_account_id, body, created_at, expires_at)
               VALUES (?, ?, ?, ?, 'hello', ?, ?)""",
            (message_id, server, channel, account, T1, T2),
        )
        attachment_id = self.next_id()
        self.conn.execute(
            """INSERT INTO attachment_metadata
               (id, server_id, channel_id, uploader_account_id, message_id, file_name, mime_type,
                size_bytes, sha256, storage_key, status, created_at)
               VALUES (?, ?, ?, ?, ?, 'f.txt', 'text/plain', 10, ?, 'key', 'pending', ?)""",
            (attachment_id, server, channel, account, message_id, ZERO_HASH, T1),
        )
        upload_id = self.next_id()
        self.conn.execute(
            """INSERT INTO upload_sessions
               (id, server_id, channel_id, uploader_account_id, total_size_bytes, chunk_size_bytes,
                total_chunks, storage_key, created_at, updated_at, expires_at)
               VALUES (?, ?, ?, ?, 10, 1048576, 1, 'tmp', ?, ?, ?)""",
            (upload_id, server, channel, account, T1, T1, T2),
        )
        self.conn.execute(
            """INSERT INTO upload_chunks (upload_session_id, chunk_index, size_bytes, checksum_sha256, received_at)
               VALUES (?, 0, 10, ?, ?)""",
            (upload_id, ZERO_HASH, T1),
        )
        stream_id = self.next_id()
        self.conn.execute(
            """INSERT INTO live_streams (id, server_id, channel_id, host_account_id, title, created_at, updated_at)
               VALUES (?, ?, ?, ?, 'live', ?, ?)""",
            (stream_id, server, channel, account, T1, T1),
        )
        self.add_oauth_identity(account, "steam", "steam-delete")
        self.conn.execute(
            """INSERT INTO sessions (id, account_id, token_hash, created_at, expires_at)
               VALUES (?, ?, ?, ?, ?)""",
            (self.next_id(), account, sha256_hex("session-token"), T0, T2),
        )
        audit_id = self.add_audit(account, "server.deleted", "server", server, server_id=server, channel_id=channel)

        # Deleting the message leaves attachment metadata with message_id = NULL.
        self.conn.execute("DELETE FROM messages WHERE id = ?", (message_id,))
        self.assertIsNone(
            self.conn.execute("SELECT message_id FROM attachment_metadata WHERE id=?", (attachment_id,)).fetchone()[0]
        )

        # Hard-delete channel cascades its channel-scoped rows but preserves audit history.
        self.conn.execute("DELETE FROM channels WHERE id = ?", (channel,))
        for table in ("channel_members", "channel_whitelist", "attachment_metadata", "upload_sessions", "upload_chunks", "live_streams"):
            self.assertEqual(self.conn.execute(f"SELECT COUNT(*) FROM {table}").fetchone()[0], 0, table)
        audit = self.conn.execute(
            "SELECT actor_account_id, target_id, channel_id, server_id, actor_snapshot FROM audit_logs WHERE id=?",
            (audit_id,),
        ).fetchone()
        self.assertEqual(audit[1], server)
        self.assertIsNone(audit[2])
        self.assertEqual(audit[3], server)
        self.assertIn("snapshot-name", audit[4])

        # Hard-delete account cascades owned server, heartbeat, memberships, OAuth identities, sessions.
        self.conn.execute("DELETE FROM accounts WHERE id = ?", (account,))
        self.assertEqual(self.conn.execute("SELECT COUNT(*) FROM servers").fetchone()[0], 0)
        self.assertEqual(self.conn.execute("SELECT COUNT(*) FROM server_heartbeats").fetchone()[0], 0)
        self.assertEqual(self.conn.execute("SELECT COUNT(*) FROM oauth_identities").fetchone()[0], 0)
        self.assertEqual(self.conn.execute("SELECT COUNT(*) FROM sessions").fetchone()[0], 0)
        audit_after = self.conn.execute(
            "SELECT actor_account_id, target_id, actor_snapshot FROM audit_logs WHERE id=?", (audit_id,)
        ).fetchone()
        self.assertIsNone(audit_after[0])
        self.assertEqual(audit_after[1], server)
        self.assertIn("snapshot-name", audit_after[2])
        self.assertEqual(self.conn.execute("PRAGMA foreign_key_check").fetchall(), [])

    def test_soft_delete_status_constraints_and_audit_records(self) -> None:
        account = self.add_account("soft")
        with self.assertRaises(sqlite3.IntegrityError):
            self.add_account("soft_bad", status="deleted", deleted_at=None)
        self.conn.execute("UPDATE accounts SET status='deleted', deleted_at=? WHERE id=?", (T3, account))
        server = self.add_server(account, "Soft Server")
        with self.assertRaises(sqlite3.IntegrityError):
            self.conn.execute("UPDATE servers SET status='deleted', deleted_at=NULL WHERE id=?", (server,))
        self.conn.execute("UPDATE servers SET status='deleted', deleted_at=? WHERE id=?", (T3, server))
        channel = self.add_channel(server, "general")
        with self.assertRaises(sqlite3.IntegrityError):
            self.conn.execute("UPDATE channels SET status='deleted', deleted_at=NULL WHERE id=?", (channel,))
        self.conn.execute("UPDATE channels SET status='deleted', deleted_at=? WHERE id=?", (T3, channel))
        self.add_audit(account, "account.deleted", "account", account)
        self.assertEqual(self.conn.execute("SELECT COUNT(*) FROM audit_logs").fetchone()[0], 1)

    def test_business_transaction_partial_failure_rollback(self) -> None:
        account = self.add_account("txn_user")
        server = self.add_server(account, "Txn Server")
        before = self.conn.execute("SELECT COUNT(*) FROM channels").fetchone()[0]
        self.conn.execute("BEGIN")
        self.add_channel(server, "transaction-ok")
        with self.assertRaises(sqlite3.IntegrityError):
            self.add_channel(server, "transaction-ok")  # duplicate name in server
        self.conn.execute("ROLLBACK")
        self.assertEqual(self.conn.execute("SELECT COUNT(*) FROM channels").fetchone()[0], before)


class TestLiveDirectoryAndRetention(MigrationTestBase):
    def setUp(self) -> None:
        super().setUp()
        self.owner = self.add_account("stream_owner")
        self.approver = self.add_account("server_admin")
        self.server_id = self.add_server(self.owner, "Stream Server")
        self.add_membership(self.server_id, self.approver, role="admin")
        self.channel_id = self.add_channel(self.server_id, "stage")

    def test_live_stream_approval_and_heartbeat_state_constraints(self) -> None:
        stream_id = self.next_id()
        self.conn.execute(
            """INSERT INTO live_streams (id, server_id, channel_id, host_account_id, title, created_at, updated_at)
               VALUES (?, ?, ?, ?, 'My Live', ?, ?)""",
            (stream_id, self.server_id, self.channel_id, self.owner, T1, T1),
        )
        # Live without approval / heartbeat is rejected.
        with self.assertRaises(sqlite3.IntegrityError):
            self.conn.execute("UPDATE live_streams SET state = 'live' WHERE id = ?", (stream_id,))
        self.conn.execute(
            """UPDATE live_streams
               SET state = 'approved', approved_by_account_id = ?, approved_at = ?
               WHERE id = ?""",
            (self.approver, T1, stream_id),
        )
        with self.assertRaises(sqlite3.IntegrityError):
            self.conn.execute("UPDATE live_streams SET state = 'live' WHERE id = ?", (stream_id,))
        self.conn.execute(
            """UPDATE live_streams
               SET state = 'live', heartbeat_at = ?, expires_at = ?, viewer_count = 3
               WHERE id = ?""",
            (T2, T3, stream_id),
        )
        with self.assertRaises(sqlite3.IntegrityError):
            self.conn.execute("UPDATE live_streams SET viewer_count = -1 WHERE id = ?", (stream_id,))
        with self.assertRaises(sqlite3.IntegrityError):
            self.conn.execute("UPDATE live_streams SET expires_at = ? WHERE id = ?", (T1, stream_id))
        # Expiry sweep marks stale live streams offline (API v1 state enum).
        self.conn.execute(
            "UPDATE live_streams SET state = 'offline', ended_at = ? WHERE state = 'live' AND expires_at < ?",
            (T4, T4),
        )
        self.assertEqual(
            self.conn.execute(
                "SELECT state, approved_by_account_id, viewer_count FROM live_streams WHERE id=?", (stream_id,)
            ).fetchone(),
            ("offline", self.approver, 3),
        )

    def test_message_retention_and_audit_json_constraints(self) -> None:
        message_id = self.next_id()
        self.conn.execute(
            """INSERT INTO messages (id, server_id, channel_id, sender_account_id, body, created_at, expires_at)
               VALUES (?, ?, ?, ?, 'hello', ?, ?)""",
            (message_id, self.server_id, self.channel_id, self.owner, T1, T2),
        )
        with self.assertRaises(sqlite3.IntegrityError):
            self.conn.execute(
                """INSERT INTO messages (id, server_id, channel_id, sender_account_id, body, created_at, expires_at)
                   VALUES (?, ?, ?, ?, ?, ?, ?)""",
                (self.next_id(), self.server_id, self.channel_id, self.owner, "x" * 501, T1, T2),
            )
        with self.assertRaises(sqlite3.IntegrityError):
            self.conn.execute(
                """INSERT INTO messages (id, server_id, channel_id, sender_account_id, body, created_at, expires_at)
                   VALUES (?, ?, ?, ?, 'x', ?, ?)""",
                (self.next_id(), self.server_id, self.channel_id, self.owner, T2, T1),
            )
        # Retention purge removes expired messages; audit remains append-only with valid JSON.
        self.conn.execute("DELETE FROM messages WHERE expires_at < ?", (T3,))
        self.assertEqual(self.conn.execute("SELECT COUNT(*) FROM messages").fetchone()[0], 0)
        with self.assertRaises(sqlite3.IntegrityError):
            self.conn.execute(
                """INSERT INTO audit_logs
                   (id, occurred_at, actor_snapshot, action, target_type, target_id, result, details_json)
                   VALUES (?, ?, '{}', 'test.action', 'server', ?, 'success', 'not-json')""",
                (self.next_id(), T1, self.server_id),
            )
        self.add_audit(self.owner, "message.deleted", "message", message_id, channel_id=self.channel_id)
        self.assertEqual(self.conn.execute("SELECT COUNT(*) FROM audit_logs").fetchone()[0], 1)


class TestHeartbeatsAndIdempotency(MigrationTestBase):
    def test_heartbeat_expiry_sweep_and_recovery(self) -> None:
        account = self.add_account("hb_owner")
        server = self.add_server(account, "HB Server")
        key_hash = sha256_hex("host-secret-placeholder")
        self.conn.execute(
            """INSERT INTO server_heartbeats
               (server_id, status, last_heartbeat_at, expires_at, last_auth_key_hash, updated_at)
               VALUES (?, 'online', ?, ?, ?, ?)""",
            (server, T1, T2, key_hash, T1),
        )
        # Expiry sweep: D1 has no scheduler; Worker periodically transitions stale rows.
        self.conn.execute(
            """UPDATE server_heartbeats
               SET status = 'expired', offline_since_at = expires_at, updated_at = ?
               WHERE status = 'online' AND expires_at < ?""",
            (T3, T3),
        )
        row = self.conn.execute(
            "SELECT status, offline_since_at, recovery_count FROM server_heartbeats WHERE server_id=?",
            (server,),
        ).fetchone()
        self.assertEqual(row[0], "expired")
        self.assertEqual(row[1], T2)
        self.assertEqual(row[2], 0)

        # Recovery on next authenticated heartbeat.
        self.conn.execute(
            """UPDATE server_heartbeats
               SET status = 'online', last_heartbeat_at = ?, expires_at = ?, offline_since_at = NULL,
                   recovery_count = recovery_count + 1, last_recovered_at = ?,
                   last_auth_key_hash = ?, updated_at = ?
               WHERE server_id = ?""",
            (T3, T4, T3, key_hash, T3, server),
        )
        row = self.conn.execute(
            """SELECT status, last_heartbeat_at, expires_at, offline_since_at,
                      recovery_count, last_recovered_at, last_auth_key_hash
               FROM server_heartbeats WHERE server_id=?""",
            (server,),
        ).fetchone()
        self.assertEqual(row[0], "online")
        self.assertEqual(row[1], T3)
        self.assertEqual(row[2], T4)
        self.assertIsNone(row[3])
        self.assertEqual(row[4], 1)
        self.assertEqual(row[5], T3)
        self.assertEqual(row[6], key_hash)
        # Online heartbeat must carry a future expiry.
        with self.assertRaises(sqlite3.IntegrityError):
            self.conn.execute(
                "UPDATE server_heartbeats SET expires_at = last_heartbeat_at WHERE server_id=?",
                (server,),
            )

    def test_idempotency_key_uniqueness_and_expiry(self) -> None:
        a1 = self.add_account("idem_1")
        a2 = self.add_account("idem_2")
        request_hash = sha256_hex("request-body")
        self.conn.execute(
            """INSERT INTO idempotency_keys
               (scope, account_id, key, request_hash, response_status, response_body_json, created_at, expires_at)
               VALUES ('server.create', ?, 'key-1', ?, 201, '{"ok":true}', ?, ?)""",
            (a1, request_hash, T1, T2),
        )
        with self.assertRaises(sqlite3.IntegrityError):
            self.conn.execute(
                """INSERT INTO idempotency_keys
                   (scope, account_id, key, request_hash, response_status, created_at, expires_at)
                   VALUES ('server.create', ?, 'key-1', ?, 201, ?, ?)""",
                (a1, request_hash, T1, T2),
            )
        # Different scope or different account is a distinct key.
        self.conn.execute(
            """INSERT INTO idempotency_keys
               (scope, account_id, key, request_hash, response_status, created_at, expires_at)
               VALUES ('channel.create', ?, 'key-1', ?, 201, ?, ?)""",
            (a1, request_hash, T1, T2),
        )
        self.conn.execute(
            """INSERT INTO idempotency_keys
               (scope, account_id, key, request_hash, response_status, created_at, expires_at)
               VALUES ('server.create', ?, 'key-1', ?, 201, ?, ?)""",
            (a2, request_hash, T1, T2),
        )
        with self.assertRaises(sqlite3.IntegrityError):
            self.conn.execute(
                """INSERT INTO idempotency_keys
                   (scope, account_id, key, request_hash, response_status, created_at, expires_at)
                   VALUES ('server.create', ?, 'bad-expiry', ?, 201, ?, ?)""",
                (a1, request_hash, T2, T1),
            )
        self.assertEqual(self.conn.execute("SELECT COUNT(*) FROM idempotency_keys").fetchone()[0], 3)

    def test_uuid7_and_rfc3339_utc_data_layer_checks(self) -> None:
        # Non-UUIDv7 id rejected.
        with self.assertRaises(sqlite3.IntegrityError):
            self.conn.execute(
                """INSERT INTO accounts (id, username, display_name, created_at, updated_at)
                   VALUES (?, 'bad-id', 'Bad', ?, ?)""",
                ("01950000-0000-4000-8000-000000000099", T0, T1),
            )
        # Non-UTC / non-RFC3339 timestamp rejected.
        with self.assertRaises(sqlite3.IntegrityError):
            self.conn.execute(
                """INSERT INTO accounts (id, username, display_name, created_at, updated_at)
                   VALUES (?, 'bad-time', 'Bad', '2026-12-25 00:00:00', ?)""",
                (self.next_id(), T1),
            )


# ---------------------------------------------------------------------------
# B-02 -> B-01 API contract v1 alignment (0003_api_contract_alignment.sql)
# ---------------------------------------------------------------------------

FUTURE = "2099-01-01T00:00:00.000Z"
DEFAULT_CHUNK_BYTES = 8_388_608


class TestAlignmentVersioningAndRebuild(MigrationTestBase):
    def test_version_3_checksum_and_idempotency(self) -> None:
        sql_0003 = (MIGRATIONS_DIR / "0003_api_contract_alignment.sql").read_text(encoding="utf-8")
        row = self.conn.execute(
            "SELECT version, name, checksum_sha256, applied_at FROM schema_migrations WHERE version = 3"
        ).fetchone()
        self.assertIsNotNone(row)
        self.assertEqual(row[1], "0003_api_contract_alignment.sql")
        self.assertEqual(row[2], canonical_checksum(sql_0003))
        self.assertRegex(row[3], r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z$")
        self.assertEqual(self.conn.execute("SELECT COUNT(*) FROM schema_migrations").fetchone()[0], len(MIGRATION_FILES))
        # Repeated version-guarded application skips recorded versions.
        apply_all_migrations(self.conn)
        self.assertEqual(self.conn.execute("SELECT COUNT(*) FROM schema_migrations").fetchone()[0], len(MIGRATION_FILES))
        # Raw re-run of additive ALTER migration requires the version guard (same as 0002).
        with self.assertRaises(sqlite3.OperationalError):
            apply_migration(self.conn, MIGRATIONS_DIR / "0003_api_contract_alignment.sql", force=True)
        self.assertEqual(self.conn.execute("PRAGMA foreign_key_check").fetchall(), [])
        self.assertEqual(self.conn.execute("PRAGMA quick_check").fetchone()[0], "ok")

    def test_controlled_rebuild_preserves_data_indexes_and_maps_legacy_enums(self) -> None:
        """Insert rows after 0002, run 0003, and verify full data/FK/index retention."""
        conn = new_connection()
        try:
            for path in MIGRATION_FILES:
                if migration_version(path) <= 2:
                    apply_migration(conn, path)
            seq = 1000

            def nid() -> str:
                nonlocal seq
                seq += 1
                return uuid7(seq)

            owner = nid()
            conn.execute(
                """INSERT INTO accounts (id, username, email, display_name, password_hash, created_at, updated_at)
                   VALUES (?, 'rebuild_owner', 'rebuild@example.test', 'Rebuild', ?, ?, ?)""",
                (owner, ZERO_HASH, T0, T1),
            )
            server = nid()
            conn.execute(
                """INSERT INTO servers (id, owner_account_id, name, secret_hash, public_endpoint, created_at, updated_at)
                   VALUES (?, ?, 'Legacy Server', ?, 'https://probe.example.test:17891', ?, ?)""",
                (server, owner, ZERO_HASH, T0, T1),
            )
            conn.execute(
                """INSERT INTO server_memberships (id, server_id, account_id, role, status, created_at, updated_at)
                   VALUES (?, ?, ?, 'owner', 'active', ?, ?)""",
                (nid(), server, owner, T0, T1),
            )
            channel = nid()
            conn.execute(
                """INSERT INTO channels (id, server_id, name, description, visibility, max_members, created_at, updated_at)
                   VALUES (?, ?, 'general', 'legacy topic', 'public', 42, ?, ?)""",
                (channel, server, T0, T1),
            )
            conn.execute(
                "INSERT INTO channel_members (server_id, channel_id, account_id, joined_at) VALUES (?, ?, ?, ?)",
                (server, channel, owner, T1),
            )
            conn.execute(
                """INSERT INTO channel_whitelist (server_id, channel_id, account_id, created_at)
                   VALUES (?, ?, ?, ?)""",
                (server, channel, owner, T1),
            )
            message = nid()
            conn.execute(
                """INSERT INTO messages (id, server_id, channel_id, sender_account_id, body, idempotency_key, created_at, expires_at)
                   VALUES (?, ?, ?, ?, 'legacy hello', 'idem-1', ?, ?)""",
                (message, server, channel, owner, T1, T5),
            )
            attachment = nid()
            conn.execute(
                """INSERT INTO attachment_metadata
                   (id, server_id, channel_id, uploader_account_id, message_id, file_name, mime_type,
                    size_bytes, sha256, storage_key, status, created_at, committed_at)
                   VALUES (?, ?, ?, ?, ?, 'f.txt', 'text/plain', 10, ?, 'key', 'committed', ?, ?)""",
                (attachment, server, channel, owner, message, ZERO_HASH, T1, T2),
            )
            upload = nid()
            conn.execute(
                """INSERT INTO upload_sessions
                   (id, server_id, channel_id, uploader_account_id, total_size_bytes, chunk_size_bytes,
                    total_chunks, received_chunks, uploaded_bytes, status, storage_key,
                    committed_attachment_id, created_at, updated_at, expires_at, committed_at)
                   VALUES (?, ?, ?, ?, 10, 10, 1, 1, 10, 'committed', 'tmp', ?, ?, ?, ?, ?)""",
                (upload, server, channel, owner, attachment, T1, T1, T5, T2),
            )
            conn.execute(
                """INSERT INTO upload_chunks (upload_session_id, chunk_index, size_bytes, checksum_sha256, received_at)
                   VALUES (?, 0, 10, ?, ?)""",
                (upload, ZERO_HASH, T1),
            )
            stream = nid()
            conn.execute(
                """INSERT INTO live_streams
                   (id, server_id, channel_id, title, approval_status, stream_status,
                    approved_by_account_id, approved_at, heartbeat_at, expires_at, created_at, updated_at)
                   VALUES (?, ?, ?, 'legacy live', 'approved', 'live', ?, ?, ?, ?, ?, ?)""",
                (stream, server, channel, owner, T1, T2, T3, T1, T1),
            )
            audit = nid()
            conn.execute(
                """INSERT INTO audit_logs
                   (id, occurred_at, actor_account_id, actor_snapshot, action, target_type, target_id,
                    server_id, channel_id, result)
                   VALUES (?, ?, ?, '{}', 'channel.created', 'channel', ?, ?, ?, 'success')""",
                (audit, T1, owner, channel, server, channel),
            )
            before_indexes = conn.execute(
                "SELECT COUNT(*) FROM sqlite_master WHERE type='index' AND name LIKE 'idx_%'"
            ).fetchone()[0]

            apply_migration(conn, MIGRATIONS_DIR / "0003_api_contract_alignment.sql")

            self.assertEqual(conn.execute("SELECT description, max_members FROM channels WHERE id=?", (channel,)).fetchone(),
                             ("legacy topic", 42))
            self.assertEqual(conn.execute("SELECT COUNT(*) FROM channel_members").fetchone()[0], 1)
            self.assertEqual(conn.execute("SELECT COUNT(*) FROM channel_whitelist").fetchone()[0], 1)
            self.assertEqual(conn.execute("SELECT body FROM messages WHERE id=?", (message,)).fetchone()[0], "legacy hello")
            self.assertEqual(conn.execute("SELECT storage_key FROM attachment_metadata WHERE id=?", (attachment,)).fetchone()[0], "key")
            upload_row = conn.execute(
                "SELECT status, chunk_size_bytes, total_chunks, committed_attachment_id FROM upload_sessions WHERE id=?",
                (upload,),
            ).fetchone()
            # Legacy status + sub-1MiB chunk size are normalized to contract v1.
            self.assertEqual(upload_row, ("completed", 1048576, 1, attachment))
            self.assertEqual(conn.execute("SELECT COUNT(*) FROM upload_chunks").fetchone()[0], 1)
            self.assertEqual(conn.execute("SELECT state, approved_by_account_id FROM live_streams WHERE id=?", (stream,)).fetchone(),
                             ("live", owner))
            self.assertEqual(conn.execute("SELECT channel_id, server_id FROM audit_logs WHERE id=?", (audit,)).fetchone(),
                             (channel, server))
            self.assertGreaterEqual(
                conn.execute("SELECT COUNT(*) FROM sqlite_master WHERE type='index' AND name LIKE 'idx_%'").fetchone()[0],
                before_indexes,
            )
            self.assertEqual(conn.execute("PRAGMA foreign_key_check").fetchall(), [])
            self.assertEqual(conn.execute("PRAGMA quick_check").fetchone()[0], "ok")
            self.assertEqual(
                conn.execute("SELECT name FROM sqlite_master WHERE type='table' AND name LIKE '_b02_%'").fetchall(), []
            )
        finally:
            conn.close()


class TestAlignmentServerDirectoryAndTokens(MigrationTestBase):
    def setUp(self) -> None:
        super().setUp()
        self.owner = self.add_account("dir_owner")
        self.server = self.add_server(self.owner, "Directory Server")

    def test_c2_derived_status_distinct_endpoints_and_stun_only(self) -> None:
        self.conn.execute(
            """UPDATE servers
               SET description = 'A voice server', region = 'ap-east', discovery_visible = 1,
                   livekit_url = 'wss://media.example.test:7880',
                   ice_servers_json = ?, online_user_count = 7,
                   public_endpoint = 'https://probe.example.test:17891'
               WHERE id = ?""",
            ('[{"urls":["stun:stun.example.test:3478"]}]', self.server),
        )
        self.conn.execute(
            """INSERT INTO server_heartbeats (server_id, status, last_heartbeat_at, expires_at, updated_at)
               VALUES (?, 'online', ?, ?, ?)""",
            (self.server, T0, FUTURE, T0),
        )
        row = self.conn.execute(
            """SELECT status, description, region, discovery_visible, livekit_url,
                      ice_servers_json, online_user_count, public_endpoint
               FROM v_server_directory WHERE server_id = ?""",
            (self.server,),
        ).fetchone()
        self.assertEqual(row[0], "online")
        self.assertEqual(row[1:3], ("A voice server", "ap-east"))
        self.assertEqual(row[3], 1)
        self.assertEqual(row[4], "wss://media.example.test:7880")
        self.assertEqual(row[7], "https://probe.example.test:17891")
        self.assertNotEqual(row[4], row[7])
        self.assertEqual(row[6], 7)

        # Derived status falls back to offline when internal status is not active.
        self.conn.execute("UPDATE servers SET status = 'suspended' WHERE id = ?", (self.server,))
        self.assertEqual(
            self.conn.execute("SELECT status FROM v_server_directory WHERE server_id=?", (self.server,)).fetchone()[0],
            "offline",
        )
        self.conn.execute("UPDATE servers SET status = 'active' WHERE id = ?", (self.server,))
        self.conn.execute("UPDATE server_heartbeats SET status = 'expired' WHERE server_id = ?", (self.server,))
        self.assertEqual(
            self.conn.execute("SELECT status FROM v_server_directory WHERE server_id=?", (self.server,)).fetchone()[0],
            "offline",
        )

        # livekit_url must be WSS; ICE must be STUN-only (no TURN).
        with self.assertRaises(sqlite3.IntegrityError):
            self.conn.execute("UPDATE servers SET livekit_url = ? WHERE id = ?", ("https://media.example.test", self.server))
        with self.assertRaises(sqlite3.IntegrityError):
            self.conn.execute(
                "UPDATE servers SET ice_servers_json = ? WHERE id = ?",
                ('[{"urls":["turn:turn.example.test:3478"]}]', self.server),
            )
        with self.assertRaises(sqlite3.IntegrityError):
            self.conn.execute("UPDATE servers SET online_user_count = -1 WHERE id = ?", (self.server,))

    def test_c3_enrollment_token_one_time_consumption(self) -> None:
        token_hash = sha256_hex("enrollment-secret-1")
        self.conn.execute(
            """INSERT INTO server_enrollment_tokens (token_hash, server_id, created_at, expires_at)
               VALUES (?, ?, ?, ?)""",
            (token_hash, self.server, T0, T2),
        )
        with self.assertRaises(sqlite3.IntegrityError):
            self.conn.execute(
                "INSERT INTO server_enrollment_tokens (token_hash, server_id, created_at, expires_at) VALUES (?, ?, ?, ?)",
                ("raw-enrollment-token", self.server, T0, T2),
            )
        with self.assertRaises(sqlite3.IntegrityError):
            self.conn.execute(
                "INSERT INTO server_enrollment_tokens (token_hash, server_id, created_at, expires_at) VALUES (?, ?, ?, ?)",
                (sha256_hex("short-lived"), self.server, T2, T1),
            )
        # Atomic single-use consumption.
        consumed = self.conn.execute(
            """UPDATE server_enrollment_tokens SET consumed_at = ?
               WHERE token_hash = ? AND consumed_at IS NULL AND expires_at > ?""",
            (T1, token_hash, T1),
        )
        self.assertEqual(consumed.rowcount, 1)
        replay = self.conn.execute(
            """UPDATE server_enrollment_tokens SET consumed_at = ?
               WHERE token_hash = ? AND consumed_at IS NULL AND expires_at > ?""",
            (T1, token_hash, T1),
        )
        self.assertEqual(replay.rowcount, 0)
        with self.assertRaises(sqlite3.IntegrityError):
            self.conn.execute("UPDATE server_enrollment_tokens SET consumed_at = ? WHERE token_hash = ?", (T3, token_hash))
        # server_id nullable before assignment, but consumption must bind a server.
        pre_hash = sha256_hex("pre-assigned-token")
        self.conn.execute(
            "INSERT INTO server_enrollment_tokens (token_hash, server_id, created_at, expires_at) VALUES (?, NULL, ?, ?)",
            (pre_hash, T0, T2),
        )
        with self.assertRaises(sqlite3.IntegrityError):
            self.conn.execute("UPDATE server_enrollment_tokens SET consumed_at = ? WHERE token_hash = ?", (T1, pre_hash))

    def test_c3_host_token_rotation_and_single_active_credential(self) -> None:
        old_hash = sha256_hex("host-token-v1")
        self.conn.execute(
            """INSERT INTO host_tokens (id, server_id, token_hash, status, created_at, expires_at)
               VALUES (?, ?, ?, 'active', ?, ?)""",
            (self.next_id(), self.server, old_hash, T0, T4),
        )
        # Only one active host token per server.
        with self.assertRaises(sqlite3.IntegrityError):
            self.conn.execute(
                """INSERT INTO host_tokens (id, server_id, token_hash, status, created_at)
                   VALUES (?, ?, ?, 'active', ?)""",
                (self.next_id(), self.server, sha256_hex("host-token-v2"), T1),
            )
        # Rotation revokes old token and activates new one in one transaction.
        self.conn.execute("BEGIN")
        self.conn.execute(
            "UPDATE host_tokens SET status = 'revoked', rotated_at = ? WHERE server_id = ? AND status = 'active'",
            (T2, self.server),
        )
        new_hash = sha256_hex("host-token-v2")
        self.conn.execute(
            """INSERT INTO host_tokens (id, server_id, token_hash, status, created_at, expires_at)
               VALUES (?, ?, ?, 'active', ?, ?)""",
            (self.next_id(), self.server, new_hash, T2, T5),
        )
        self.conn.execute("COMMIT")
        self.assertEqual(
            self.conn.execute(
                "SELECT status, rotated_at FROM host_tokens WHERE token_hash = ?", (old_hash,)
            ).fetchone(),
            ("revoked", T2),
        )
        self.assertEqual(
            self.conn.execute("SELECT status FROM host_tokens WHERE token_hash = ?", (new_hash,)).fetchone()[0],
            "active",
        )
        self.assertEqual(
            self.conn.execute("SELECT COUNT(*) FROM host_tokens WHERE server_id=? AND status='active'", (self.server,)).fetchone()[0],
            1,
        )
        with self.assertRaises(sqlite3.IntegrityError):
            self.conn.execute(
                "INSERT INTO host_tokens (id, server_id, token_hash, created_at) VALUES (?, ?, ?, ?)",
                (self.next_id(), self.server, "plaintext-host-token", T2),
            )

    def test_c12_audit_logs_accept_new_target_types(self) -> None:
        for target_type in ("enrollment_token", "host_token", "livestream_request", "livestream_report"):
            self.add_audit(self.owner, "test.action", target_type, self.next_id(), server_id=self.server)
        self.assertEqual(self.conn.execute("SELECT COUNT(*) FROM audit_logs").fetchone()[0], 4)


class TestAlignmentChannelsModerationAndMessages(MigrationTestBase):
    def setUp(self) -> None:
        super().setUp()
        self.owner = self.add_account("align_owner")
        self.server = self.add_server(self.owner, "Align Server")
        self.channel = self.add_channel(self.server, "general")

    def test_c4_nullable_max_members_and_topic_mapping(self) -> None:
        self.assertEqual(self.conn.execute("SELECT description, max_members FROM channels WHERE id=?", (self.channel,)).fetchone(),
                         ("", 100))
        self.conn.execute("UPDATE channels SET max_members = NULL, description = ? WHERE id = ?", ("t" * 280, self.channel))
        self.assertEqual(self.conn.execute("SELECT description, max_members FROM channels WHERE id=?", (self.channel,)).fetchone(),
                         ("t" * 280, None))
        with self.assertRaises(sqlite3.IntegrityError):
            self.conn.execute("UPDATE channels SET description = ? WHERE id = ?", ("t" * 281, self.channel))
        with self.assertRaises(sqlite3.IntegrityError):
            self.conn.execute("UPDATE channels SET max_members = -1 WHERE id = ?", (self.channel,))

    def test_c5_server_level_moderation_fields_and_guest_exclusion(self) -> None:
        member = self.add_account("align_member")
        membership_id = self.add_membership(self.server, member)
        self.conn.execute(
            "UPDATE server_memberships SET nickname = ?, muted_until_at = ?, banned_until_at = ? WHERE id = ?",
            ("Member Nick", T3, T4, membership_id),
        )
        self.assertEqual(
            self.conn.execute(
                "SELECT nickname, muted_until_at, banned_until_at FROM server_memberships WHERE id=?", (membership_id,)
            ).fetchone(),
            ("Member Nick", T3, T4),
        )
        with self.assertRaises(sqlite3.IntegrityError):
            self.conn.execute("UPDATE server_memberships SET nickname = ? WHERE id = ?", ("n" * 65, membership_id))
        with self.assertRaises(sqlite3.IntegrityError):
            self.conn.execute("UPDATE server_memberships SET banned_until_at = 'bad-time' WHERE id = ?", (membership_id,))
        # guest is a server role only in API responses; no guest membership row is created.
        self.assertEqual(
            self.conn.execute("SELECT COUNT(*) FROM server_memberships WHERE server_id=?", (self.server,)).fetchone()[0],
            2,
        )

    def test_c6_edited_at_and_guest_message_idempotency(self) -> None:
        guest_hash = sha256_hex("guest:send:key-1")
        self.conn.execute(
            """INSERT INTO messages
               (id, server_id, channel_id, sender_account_id, body, idempotency_key_hash, created_at, expires_at)
               VALUES (?, ?, ?, NULL, 'guest hello', ?, ?, ?)""",
            (self.next_id(), self.server, self.channel, guest_hash, T1, T5),
        )
        # Same idempotency key hash replay in the same channel is blocked even with sender_account_id NULL.
        with self.assertRaises(sqlite3.IntegrityError):
            self.conn.execute(
                """INSERT INTO messages
                   (id, server_id, channel_id, sender_account_id, body, idempotency_key_hash, created_at, expires_at)
                   VALUES (?, ?, ?, NULL, 'guest hello retry', ?, ?, ?)""",
                (self.next_id(), self.server, self.channel, guest_hash, T2, T5),
            )
        # Different channel with the same key hash is a distinct scope.
        other_channel = self.add_channel(self.server, "other")
        self.conn.execute(
            """INSERT INTO messages
               (id, server_id, channel_id, sender_account_id, body, idempotency_key_hash, created_at, expires_at)
               VALUES (?, ?, ?, NULL, 'guest hello', ?, ?, ?)""",
            (self.next_id(), self.server, other_channel, guest_hash, T1, T5),
        )
        message_id = self.conn.execute(
            "SELECT id FROM messages WHERE channel_id=? AND idempotency_key_hash=?", (self.channel, guest_hash)
        ).fetchone()[0]
        self.conn.execute("UPDATE messages SET edited_at = ? WHERE id = ?", (T2, message_id))
        with self.assertRaises(sqlite3.IntegrityError):
            self.conn.execute("UPDATE messages SET edited_at = ? WHERE id = ?", (T0, message_id))
        with self.assertRaises(sqlite3.IntegrityError):
            self.conn.execute("UPDATE messages SET idempotency_key_hash = ? WHERE id = ?", ("short", message_id))


class TestAlignmentUploadAndLivestream(MigrationTestBase):
    def setUp(self) -> None:
        super().setUp()
        self.owner = self.add_account("media_owner")
        self.reporter = self.add_account("media_reporter")
        self.server = self.add_server(self.owner, "Media Server")
        self.add_membership(self.server, self.reporter)
        self.channel = self.add_channel(self.server, "stage")

    def _new_upload_session(self, total_bytes: int | None, *, status: str = "active", chunk_size: int = DEFAULT_CHUNK_BYTES) -> str:
        upload_id = self.next_id()
        total_chunks = None if total_bytes is None else (total_bytes + chunk_size - 1) // chunk_size
        self.conn.execute(
            """INSERT INTO upload_sessions
               (id, server_id, channel_id, uploader_account_id, total_size_bytes, chunk_size_bytes,
                total_chunks, uploaded_bytes, status, storage_key, created_at, updated_at, expires_at)
               VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)""",
            (
                upload_id, self.server, self.channel, self.owner, total_bytes, chunk_size,
                total_chunks, 0 if total_bytes is None else total_bytes, status,
                f"tmp-{upload_id}", T1, T1, T5,
            ),
        )
        return upload_id

    def test_c7_contract_enum_null_total_and_5gb_boundary(self) -> None:
        unknown = self._new_upload_session(None)
        self.assertEqual(
            self.conn.execute("SELECT status, total_size_bytes, total_chunks FROM upload_sessions WHERE id=?", (unknown,)).fetchone(),
            ("active", None, None),
        )
        for bad_status in ("initiated", "uploading", "finalizing", "committed"):
            with self.assertRaises(sqlite3.IntegrityError):
                self._new_upload_session(0, status=bad_status)
        with self.assertRaises(sqlite3.IntegrityError):
            self.conn.execute(
                """INSERT INTO upload_sessions
                   (id, server_id, channel_id, uploader_account_id, total_size_bytes, chunk_size_bytes,
                    total_chunks, storage_key, created_at, updated_at, expires_at)
                   VALUES (?, ?, ?, ?, NULL, ?, 1, 'tmp', ?, ?, ?)""",
                (self.next_id(), self.server, self.channel, self.owner, DEFAULT_CHUNK_BYTES, T1, T1, T5),
            )
        with self.assertRaises(sqlite3.IntegrityError):
            self._new_upload_session(MAX_ATTACHMENT_BYTES + 1)

        # Complete at exact 5 GB with 8 MiB chunks (total_chunks = 597, last index 596).
        attachment_id = self.next_id()
        self.conn.execute(
            """INSERT INTO attachment_metadata
               (id, server_id, channel_id, uploader_account_id, file_name, mime_type,
                size_bytes, sha256, storage_key, status, created_at, committed_at)
               VALUES (?, ?, ?, ?, 'huge.bin', 'application/octet-stream', ?, ?, ?, 'committed', ?, ?)""",
            (attachment_id, self.server, self.channel, self.owner, MAX_ATTACHMENT_BYTES, ZERO_HASH, "key", T1, T2),
        )
        session = self._new_upload_session(MAX_ATTACHMENT_BYTES)
        self.assertEqual(
            self.conn.execute("SELECT total_chunks FROM upload_sessions WHERE id=?", (session,)).fetchone()[0],
            597,
        )
        self.conn.execute(
            """INSERT INTO upload_chunks (upload_session_id, chunk_index, size_bytes, checksum_sha256, received_at)
               VALUES (?, 596, ?, ?, ?)""",
            (session, DEFAULT_CHUNK_BYTES, ZERO_HASH, T2),
        )
        with self.assertRaises(sqlite3.IntegrityError):
            self.conn.execute(
                """INSERT INTO upload_chunks (upload_session_id, chunk_index, size_bytes, checksum_sha256, received_at)
                   VALUES (?, 597, 1, ?, ?)""",
                (session, ZERO_HASH, T2),
            )
        with self.assertRaises(sqlite3.IntegrityError):
            self.conn.execute("UPDATE upload_sessions SET status = 'completed' WHERE id = ?", (unknown,))
        self.conn.execute(
            """UPDATE upload_sessions
               SET status = 'completed', committed_attachment_id = ?, committed_at = ?
               WHERE id = ?""",
            (attachment_id, T2, session),
        )
        self.assertEqual(
            self.conn.execute("SELECT status FROM upload_sessions WHERE id=?", (session,)).fetchone()[0],
            "completed",
        )

    def test_c9_livestream_requests_reports_and_composite_fks(self) -> None:
        owner_b = self.add_account("stream_owner_b")
        server_b = self.add_server(owner_b, "Server B")
        channel_b = self.add_channel(server_b, "stage-b")
        self.add_membership(server_b, self.reporter)

        request_id = self.next_id()
        self.conn.execute(
            """INSERT INTO livestream_requests
               (id, server_id, channel_id, applicant_account_id, title, status, created_at)
               VALUES (?, ?, ?, ?, 'Ask Live', 'pending', ?)""",
            (request_id, self.server, self.channel, self.owner, T1),
        )
        # Cross-server channel substitution on livestream_requests is rejected.
        with self.assertRaises(sqlite3.IntegrityError):
            self.conn.execute(
                """INSERT INTO livestream_requests
                   (id, server_id, channel_id, applicant_account_id, title, created_at)
                   VALUES (?, ?, ?, ?, 'Attack', ?)""",
                (self.next_id(), server_b, self.channel, self.reporter, T1),
            )
        # Cross-server applicant membership substitution is rejected.
        with self.assertRaises(sqlite3.IntegrityError):
            self.conn.execute(
                """INSERT INTO livestream_requests
                   (id, server_id, channel_id, applicant_account_id, title, created_at)
                   VALUES (?, ?, ?, ?, 'Attack', ?)""",
                (self.next_id(), self.server, self.channel, owner_b, T1),
            )
        self.conn.execute(
            """UPDATE livestream_requests
               SET status = 'approved', reviewed_by_account_id = ?, reviewed_at = ?
               WHERE id = ?""",
            (self.owner, T2, request_id),
        )
        # Decision requires a reviewer and review timestamp whenever status != 'pending'.
        pending_id = self.next_id()
        self.conn.execute(
            """INSERT INTO livestream_requests
               (id, server_id, channel_id, applicant_account_id, title, created_at)
               VALUES (?, ?, ?, ?, 'Pending Ask', ?)""",
            (pending_id, self.server, self.channel, self.owner, T1),
        )
        with self.assertRaises(sqlite3.IntegrityError):
            self.conn.execute("UPDATE livestream_requests SET status = 'approved' WHERE id = ?", (pending_id,))

        stream_id = self.next_id()
        self.conn.execute(
            """INSERT INTO live_streams
               (id, server_id, channel_id, request_id, title, state, approved_by_account_id, approved_at,
                heartbeat_at, expires_at, created_at, updated_at)
               VALUES (?, ?, ?, ?, 'Ask Live', 'live', ?, ?, ?, ?, ?, ?)""",
            (stream_id, self.server, self.channel, request_id, self.owner, T2, T3, T4, T1, T2),
        )
        # Cross-server request_id binding is rejected by composite FK (server_id, request_id).
        with self.assertRaises(sqlite3.IntegrityError):
            self.conn.execute(
                """INSERT INTO live_streams (id, server_id, channel_id, request_id, title, created_at, updated_at)
                   VALUES (?, ?, ?, ?, 'Attack', ?, ?)""",
                (self.next_id(), server_b, channel_b, request_id, T1, T1),
            )
        with self.assertRaises(sqlite3.IntegrityError):
            self.conn.execute("UPDATE live_streams SET state = 'invalid_state' WHERE id = ?", (stream_id,))

        self.conn.execute(
            """INSERT INTO livestream_reports (id, server_id, livestream_id, reporter_account_id, reason, created_at)
               VALUES (?, ?, ?, ?, 'spam', ?)""",
            (self.next_id(), self.server, stream_id, self.reporter, T2),
        )
        # Cross-server livestream report forgery is rejected by composite FK.
        with self.assertRaises(sqlite3.IntegrityError):
            self.conn.execute(
                """INSERT INTO livestream_reports (id, server_id, livestream_id, reporter_account_id, reason, created_at)
                   VALUES (?, ?, ?, ?, 'spam', ?)""",
                (self.next_id(), server_b, stream_id, self.reporter, T2),
            )
        # Duplicate report from same reporter is rejected; channel hard-delete cascades new tables too.
        with self.assertRaises(sqlite3.IntegrityError):
            self.conn.execute(
                """INSERT INTO livestream_reports (id, server_id, livestream_id, reporter_account_id, reason, created_at)
                   VALUES (?, ?, ?, ?, 'spam again', ?)""",
                (self.next_id(), self.server, stream_id, self.reporter, T3),
            )
        self.conn.execute("DELETE FROM channels WHERE id = ?", (self.channel,))
        for table in ("livestream_requests", "live_streams", "livestream_reports"):
            self.assertEqual(self.conn.execute(f"SELECT COUNT(*) FROM {table}").fetchone()[0], 0, table)
        self.assertEqual(self.conn.execute("PRAGMA foreign_key_check").fetchall(), [])


if __name__ == "__main__":
    unittest.main()
