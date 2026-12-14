"""SQLite schema and small database helpers.

The database is intentionally the only state shared by the API and the sync
worker.  WAL mode lets the API read while the worker commits a workout.
"""

from __future__ import annotations

import contextlib
import datetime as _dt
import sqlite3
from pathlib import Path
from typing import Iterator

SCHEMA_VERSION = 8

SCHEMA = """
CREATE TABLE IF NOT EXISTS schema_meta (
    key   TEXT PRIMARY KEY,
    value TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS users (
    id            TEXT PRIMARY KEY,
    username      TEXT NOT NULL UNIQUE,
    created_at        TEXT NOT NULL,
    disabled          INTEGER NOT NULL DEFAULT 0,
    password_hash     TEXT,
    last_login_at     TEXT,
    last_login_ip     TEXT,
    previous_login_at TEXT,
    previous_login_ip TEXT,
    archived_at       TEXT,
    purge_after       TEXT,
    profile_dir       TEXT,
    must_change_password INTEGER NOT NULL DEFAULT 0
);

CREATE TABLE IF NOT EXISTS app_backups (
    user_id     TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    id          TEXT NOT NULL,
    created_at  TEXT NOT NULL,
    size        INTEGER NOT NULL CHECK (size > 0),
    payload     BLOB NOT NULL,
    PRIMARY KEY (user_id, id)
);

-- Encrypted BYOK keys for background AI tasks. The AES master key lives outside
-- the database (AI_MASTER_KEY_FILE), never in this table.
CREATE TABLE IF NOT EXISTS user_ai_keys (
    user_id     TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    scope       TEXT NOT NULL,
    ciphertext  BLOB NOT NULL,
    nonce       BLOB NOT NULL,
    version     INTEGER NOT NULL,
    fingerprint TEXT NOT NULL,
    created_at  TEXT NOT NULL,
    updated_at  TEXT NOT NULL,
    PRIMARY KEY (user_id, scope)
);

-- Daily AI digest configuration and generated reports.
-- config_version is the version of the last atomic Key+provider update
-- (PUT /api/v1/ai-keys/background/config); plain settings updates leave it.
CREATE TABLE IF NOT EXISTS digest_settings (
    user_id    TEXT PRIMARY KEY REFERENCES users(id) ON DELETE CASCADE,
    provider   TEXT NOT NULL DEFAULT 'openai',
    base_url   TEXT NOT NULL,
    model      TEXT NOT NULL,
    hour       INTEGER NOT NULL DEFAULT 6 CHECK(hour BETWEEN 0 AND 23),
    timezone   TEXT NOT NULL DEFAULT 'Asia/Shanghai',
    enabled    INTEGER NOT NULL DEFAULT 1,
    config_version INTEGER NOT NULL DEFAULT 0,
    created_at TEXT NOT NULL,
    updated_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS daily_digests (
    user_id         TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    digest_date     TEXT NOT NULL,
    status          TEXT NOT NULL,
    content         TEXT,
    error           TEXT,
    attempts        INTEGER NOT NULL DEFAULT 0,
    next_attempt_at TEXT,
    provider        TEXT,
    model           TEXT,
    created_at      TEXT NOT NULL,
    updated_at      TEXT NOT NULL,
    generated_at    TEXT,
    -- Atomic generation claim (one in-flight generation per user+date).
    -- claimed_by is a per-attempt owner id; only the owner may finalize.
    claimed_by      TEXT,
    claimed_at      TEXT,
    PRIMARY KEY (user_id, digest_date)
);
CREATE INDEX IF NOT EXISTS idx_daily_digests_user_date
    ON daily_digests(user_id, digest_date DESC);

CREATE TABLE IF NOT EXISTS api_tokens (
    id           INTEGER PRIMARY KEY AUTOINCREMENT,
    user_id      TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    token_hash   TEXT NOT NULL UNIQUE,
    label        TEXT,
    created_at   TEXT NOT NULL,
    last_used_at TEXT,
    revoked      INTEGER NOT NULL DEFAULT 0
);
CREATE INDEX IF NOT EXISTS idx_api_tokens_user ON api_tokens(user_id);

-- Password-login lockout, scoped to (username, client IP) so an attacker
-- cannot lock out an already authenticated device or another network.
CREATE TABLE IF NOT EXISTS login_attempts (
    key             TEXT PRIMARY KEY,
    username        TEXT NOT NULL,
    ip              TEXT NOT NULL,
    failures        INTEGER NOT NULL DEFAULT 0,
    locked_until    TEXT,
    last_attempt_at TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_login_attempts_user ON login_attempts(username);

-- Explicit, operator-managed mapping.  Only openGym user ids (from the state
-- file name) are mapped; nothing from openGym's auth database is imported.
CREATE TABLE IF NOT EXISTS opengym_user_map (
    opengym_user_id TEXT PRIMARY KEY,
    wb_user_id      TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    created_at      TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_opengym_map_user ON opengym_user_map(wb_user_id);

CREATE TABLE IF NOT EXISTS workouts (
    id                TEXT PRIMARY KEY,
    wb_user_id        TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    opengym_user_id   TEXT NOT NULL,
    source            TEXT NOT NULL,
    source_id         TEXT NOT NULL,
    date              TEXT,
    started_at        TEXT,
    ended_at          TEXT,
    name              TEXT,
    source_updated_at TEXT,
    content_hash      TEXT NOT NULL,
    list_seq          INTEGER NOT NULL,
    deleted_at        TEXT,
    created_at        TEXT NOT NULL,
    updated_at        TEXT NOT NULL,
    UNIQUE (wb_user_id, source, opengym_user_id, source_id)
);
CREATE INDEX IF NOT EXISTS idx_workouts_user_list
    ON workouts(wb_user_id, deleted_at, list_seq);
CREATE INDEX IF NOT EXISTS idx_workouts_user_source
    ON workouts(wb_user_id, source, opengym_user_id, source_id);

CREATE TABLE IF NOT EXISTS workout_exercises (
    id           INTEGER PRIMARY KEY AUTOINCREMENT,
    workout_id   TEXT NOT NULL REFERENCES workouts(id) ON DELETE CASCADE,
    position     INTEGER NOT NULL,
    exercise_id  TEXT NOT NULL,
    name         TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_exercises_workout ON workout_exercises(workout_id);

CREATE TABLE IF NOT EXISTS workout_sets (
    id                 INTEGER PRIMARY KEY AUTOINCREMENT,
    workout_id         TEXT NOT NULL REFERENCES workouts(id) ON DELETE CASCADE,
    exercise_position  INTEGER NOT NULL,
    ord                INTEGER NOT NULL,
    set_index          INTEGER NOT NULL,
    side               TEXT,
    weight_kg          REAL,
    reps               REAL,
    seconds            REAL,
    rpe                REAL,
    rir                REAL,
    warmup             INTEGER NOT NULL DEFAULT 0
);
CREATE INDEX IF NOT EXISTS idx_sets_workout ON workout_sets(workout_id);

-- Append-only change feed.  seq is global; the API filters by wb_user_id.
CREATE TABLE IF NOT EXISTS changes (
    seq         INTEGER PRIMARY KEY AUTOINCREMENT,
    wb_user_id  TEXT NOT NULL,
    workout_id  TEXT NOT NULL,
    op          TEXT NOT NULL CHECK (op IN ('upsert', 'delete')),
    changed_at  TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_changes_user_seq ON changes(wb_user_id, seq);
CREATE INDEX IF NOT EXISTS idx_changes_workout ON changes(workout_id);

CREATE TABLE IF NOT EXISTS sync_state (
    opengym_user_id TEXT PRIMARY KEY,
    last_attempt_at TEXT,
    last_success_at TEXT,
    last_error      TEXT,
    last_file_hash  TEXT,
    last_source_rev INTEGER,
    workouts_seen   INTEGER NOT NULL DEFAULT 0,
    updated_at      TEXT NOT NULL
);

-- Unified business incremental sync (POST /api/v1/app-sync/exchange).
-- One row per (user, kind, record_id); revision is per-record, server-assigned.
-- payload is the client's record JSON, stored as raw bytes (base64 on the wire).
CREATE TABLE IF NOT EXISTS app_sync_records (
    user_id     TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    kind        TEXT NOT NULL,
    record_id   TEXT NOT NULL,
    revision    INTEGER NOT NULL,
    deleted     INTEGER NOT NULL DEFAULT 0,
    payload     BLOB,
    device_id   TEXT NOT NULL DEFAULT '',
    updated_at  TEXT NOT NULL,
    PRIMARY KEY (user_id, kind, record_id)
);
CREATE INDEX IF NOT EXISTS idx_app_sync_records_user_updated
    ON app_sync_records(user_id, updated_at DESC);

-- Append-only change feed for app-sync records. seq is global; the API
-- filters by user_id. The client cursor is this seq, as a decimal string.
CREATE TABLE IF NOT EXISTS app_sync_changes (
    seq         INTEGER PRIMARY KEY AUTOINCREMENT,
    user_id     TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    kind        TEXT NOT NULL,
    record_id   TEXT NOT NULL,
    revision    INTEGER NOT NULL,
    changed_at  TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_app_sync_changes_user_seq
    ON app_sync_changes(user_id, seq);

-- Applied mutation ids, so a retried exchange never applies twice.
CREATE TABLE IF NOT EXISTS app_sync_mutations (
    user_id     TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    mutation_id TEXT NOT NULL,
    kind        TEXT NOT NULL,
    record_id   TEXT NOT NULL,
    revision    INTEGER NOT NULL,
    status      TEXT NOT NULL,
    PRIMARY KEY (user_id, mutation_id)
);

-- Health metric batch upload (POST /v1/health/sync/batch).
-- One row per (user, external_id); re-upload counts as updated,
-- deleted_ids write tombstones (deleted=1). A later sample revives the row.
CREATE TABLE IF NOT EXISTS health_sync_samples (
    user_id     TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    external_id TEXT NOT NULL,
    kind        TEXT NOT NULL,
    observed_at TEXT NOT NULL,
    value       REAL,
    unit        TEXT NOT NULL,
    source      TEXT NOT NULL DEFAULT '',
    deleted     INTEGER NOT NULL DEFAULT 0,
    deleted_at  TEXT,
    created_at  TEXT NOT NULL,
    updated_at  TEXT NOT NULL,
    PRIMARY KEY (user_id, external_id)
);
CREATE INDEX IF NOT EXISTS idx_health_sync_samples_user_kind
    ON health_sync_samples(user_id, kind, observed_at);

-- Idempotency receipts for POST /v1/health/sync/batch.
CREATE TABLE IF NOT EXISTS health_sync_batches (
    user_id     TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    batch_id    TEXT NOT NULL,
    source      TEXT NOT NULL,
    received_at TEXT NOT NULL,
    inserted    INTEGER NOT NULL,
    updated     INTEGER NOT NULL,
    deleted     INTEGER NOT NULL,
    received    INTEGER NOT NULL,
    PRIMARY KEY (user_id, batch_id)
);

CREATE TABLE IF NOT EXISTS sync_runs (
    id          INTEGER PRIMARY KEY AUTOINCREMENT,
    started_at  TEXT NOT NULL,
    finished_at TEXT,
    ok          INTEGER,
    error       TEXT,
    files_seen  INTEGER NOT NULL DEFAULT 0,
    files_ok    INTEGER NOT NULL DEFAULT 0,
    upserts     INTEGER NOT NULL DEFAULT 0,
    deletes     INTEGER NOT NULL DEFAULT 0,
    unchanged   INTEGER NOT NULL DEFAULT 0,
    failed      INTEGER NOT NULL DEFAULT 0
);

CREATE TABLE IF NOT EXISTS meta (
    key   TEXT PRIMARY KEY,
    value TEXT
);
"""


def utc_now() -> _dt.datetime:
    return _dt.datetime.now(_dt.timezone.utc)


def iso_z(dt: _dt.datetime) -> str:
    """UTC ISO-8601 with a literal Z suffix (second precision)."""
    return dt.astimezone(_dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def utc_now_iso() -> str:
    return iso_z(utc_now())


def ms_to_iso(value: object) -> str | None:
    """Convert openGym epoch milliseconds to UTC ISO-8601.

    Missing/invalid values stay None.  Sub-second precision is intentionally
    dropped to match the v1 contract examples.
    """
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        return None
    if value <= 0:
        return None
    try:
        dt = _dt.datetime.fromtimestamp(float(value) / 1000.0, _dt.timezone.utc)
    except (OverflowError, OSError, ValueError):
        return None
    return iso_z(dt)


def connect(path: str) -> sqlite3.Connection:
    parent = Path(path).parent
    parent.mkdir(parents=True, exist_ok=True)
    conn = sqlite3.connect(
        path,
        timeout=15.0,
        isolation_level=None,
        check_same_thread=False,
    )
    conn.row_factory = sqlite3.Row
    conn.execute("PRAGMA journal_mode=WAL")
    conn.execute("PRAGMA synchronous=NORMAL")
    conn.execute("PRAGMA foreign_keys=ON")
    conn.execute("PRAGMA busy_timeout=15000")
    return conn


def init_db(path: str) -> None:
    conn = connect(path)
    try:
        conn.executescript(SCHEMA)
        # Additive migration for databases created before password login.
        user_columns = {
            row["name"] for row in conn.execute("PRAGMA table_info(users)").fetchall()
        }
        for column, ddl in (
            ("password_hash", "ALTER TABLE users ADD COLUMN password_hash TEXT"),
            ("last_login_at", "ALTER TABLE users ADD COLUMN last_login_at TEXT"),
            ("last_login_ip", "ALTER TABLE users ADD COLUMN last_login_ip TEXT"),
            ("previous_login_at", "ALTER TABLE users ADD COLUMN previous_login_at TEXT"),
            ("previous_login_ip", "ALTER TABLE users ADD COLUMN previous_login_ip TEXT"),
            ("archived_at", "ALTER TABLE users ADD COLUMN archived_at TEXT"),
            ("purge_after", "ALTER TABLE users ADD COLUMN purge_after TEXT"),
            ("profile_dir", "ALTER TABLE users ADD COLUMN profile_dir TEXT"),
            (
                "must_change_password",
                "ALTER TABLE users ADD COLUMN must_change_password INTEGER NOT NULL DEFAULT 0",
            ),
        ):
            if column not in user_columns:
                conn.execute(ddl)
        conn.execute(
            "INSERT INTO schema_meta(key, value) VALUES('schema_version', ?) "
            "ON CONFLICT(key) DO UPDATE SET value=excluded.value",
            (str(SCHEMA_VERSION),),
        )
        # Additive migrations for databases created before schema v5.
        # Schema v6 only adds tables (app_sync_*), schema v7 only adds the
        # health_sync_samples table; both are covered by SCHEMA above.
        for table, column, ddl in (
            (
                "digest_settings",
                "config_version",
                "ALTER TABLE digest_settings ADD COLUMN config_version "
                "INTEGER NOT NULL DEFAULT 0",
            ),
            (
                "daily_digests",
                "claimed_by",
                "ALTER TABLE daily_digests ADD COLUMN claimed_by TEXT",
            ),
            (
                "daily_digests",
                "claimed_at",
                "ALTER TABLE daily_digests ADD COLUMN claimed_at TEXT",
            ),
            (
                "health_sync_samples",
                "source",
                "ALTER TABLE health_sync_samples ADD COLUMN source TEXT NOT NULL DEFAULT ''",
            ),
            (
                "health_sync_samples",
                "deleted_at",
                "ALTER TABLE health_sync_samples ADD COLUMN deleted_at TEXT",
            ),
        ):
            columns = {
                row["name"]
                for row in conn.execute(f"PRAGMA table_info({table})").fetchall()
            }
            if column not in columns:
                conn.execute(ddl)
    finally:
        conn.close()


@contextlib.contextmanager
def transaction(conn: sqlite3.Connection) -> Iterator[sqlite3.Connection]:
    """One explicit write transaction; rolls back on any exception."""
    conn.execute("BEGIN IMMEDIATE")
    try:
        yield conn
    except BaseException:
        conn.execute("ROLLBACK")
        raise
    else:
        conn.execute("COMMIT")


def max_change_seq(conn: sqlite3.Connection) -> int:
    row = conn.execute("SELECT COALESCE(MAX(seq), 0) AS m FROM changes").fetchone()
    return int(row["m"])


def next_list_seq(conn: sqlite3.Connection) -> int:
    """Ordering key for a newly created workout (creation order, immutable)."""
    return max_change_seq(conn) + 1


def record_change(
    conn: sqlite3.Connection,
    wb_user_id: str,
    workout_id: str,
    op: str,
    changed_at: str | None = None,
) -> int:
    cur = conn.execute(
        "INSERT INTO changes(wb_user_id, workout_id, op, changed_at) VALUES(?,?,?,?)",
        (wb_user_id, workout_id, op, changed_at or utc_now_iso()),
    )
    return int(cur.lastrowid)


def get_meta(conn: sqlite3.Connection, key: str) -> str | None:
    row = conn.execute("SELECT value FROM meta WHERE key=?", (key,)).fetchone()
    return None if row is None else row["value"]


def set_meta(conn: sqlite3.Connection, key: str, value: str) -> None:
    conn.execute(
        "INSERT INTO meta(key, value) VALUES(?,?) "
        "ON CONFLICT(key) DO UPDATE SET value=excluded.value",
        (key, value),
    )
