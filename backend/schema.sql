BEGIN TRANSACTION;
CREATE TABLE api_tokens (
    id           INTEGER PRIMARY KEY AUTOINCREMENT,
    user_id      TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    token_hash   TEXT NOT NULL UNIQUE,
    label        TEXT,
    created_at   TEXT NOT NULL,
    last_used_at TEXT,
    revoked      INTEGER NOT NULL DEFAULT 0
);
CREATE TABLE app_backups (
    user_id     TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    id          TEXT NOT NULL,
    created_at  TEXT NOT NULL,
    size        INTEGER NOT NULL CHECK (size > 0),
    payload     BLOB NOT NULL,
    PRIMARY KEY (user_id, id)
);
CREATE TABLE changes (
    seq         INTEGER PRIMARY KEY AUTOINCREMENT,
    wb_user_id  TEXT NOT NULL,
    workout_id  TEXT NOT NULL,
    op          TEXT NOT NULL CHECK (op IN ('upsert', 'delete')),
    changed_at  TEXT NOT NULL
);
CREATE TABLE daily_digests (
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
    claimed_by      TEXT,
    claimed_at      TEXT,
    PRIMARY KEY (user_id, digest_date)
);
CREATE TABLE digest_settings (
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
CREATE TABLE login_attempts (
    key             TEXT PRIMARY KEY,
    username        TEXT NOT NULL,
    ip              TEXT NOT NULL,
    failures        INTEGER NOT NULL DEFAULT 0,
    locked_until    TEXT,
    last_attempt_at TEXT NOT NULL
);
CREATE TABLE meta (
    key   TEXT PRIMARY KEY,
    value TEXT
);
CREATE TABLE opengym_user_map (
    opengym_user_id TEXT PRIMARY KEY,
    wb_user_id      TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    created_at      TEXT NOT NULL
);
CREATE TABLE schema_meta (
    key   TEXT PRIMARY KEY,
    value TEXT NOT NULL
);
INSERT INTO "schema_meta" VALUES('schema_version','7');
CREATE TABLE sync_runs (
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
CREATE TABLE sync_state (
    opengym_user_id TEXT PRIMARY KEY,
    last_attempt_at TEXT,
    last_success_at TEXT,
    last_error      TEXT,
    last_file_hash  TEXT,
    last_source_rev INTEGER,
    workouts_seen   INTEGER NOT NULL DEFAULT 0,
    updated_at      TEXT NOT NULL
);
CREATE TABLE app_sync_records (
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
CREATE INDEX idx_app_sync_records_user_updated
    ON app_sync_records(user_id, updated_at DESC);
CREATE TABLE app_sync_changes (
    seq         INTEGER PRIMARY KEY AUTOINCREMENT,
    user_id     TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    kind        TEXT NOT NULL,
    record_id   TEXT NOT NULL,
    revision    INTEGER NOT NULL,
    changed_at  TEXT NOT NULL
);
CREATE INDEX idx_app_sync_changes_user_seq
    ON app_sync_changes(user_id, seq);
CREATE TABLE app_sync_mutations (
    user_id     TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    mutation_id TEXT NOT NULL,
    kind        TEXT NOT NULL,
    record_id   TEXT NOT NULL,
    revision    INTEGER NOT NULL,
    status      TEXT NOT NULL,
    PRIMARY KEY (user_id, mutation_id)
);
CREATE TABLE health_sync_samples (
    user_id     TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    external_id TEXT NOT NULL,
    kind        TEXT NOT NULL,
    observed_at TEXT NOT NULL,
    value       REAL,
    unit        TEXT NOT NULL,
    deleted     INTEGER NOT NULL DEFAULT 0,
    created_at  TEXT NOT NULL,
    updated_at  TEXT NOT NULL,
    PRIMARY KEY (user_id, external_id)
);
CREATE INDEX idx_health_sync_samples_user_kind
    ON health_sync_samples(user_id, kind, observed_at);
CREATE TABLE user_ai_keys (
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
CREATE TABLE users (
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
CREATE TABLE workout_exercises (
    id           INTEGER PRIMARY KEY AUTOINCREMENT,
    workout_id   TEXT NOT NULL REFERENCES workouts(id) ON DELETE CASCADE,
    position     INTEGER NOT NULL,
    exercise_id  TEXT NOT NULL,
    name         TEXT NOT NULL
);
CREATE TABLE workout_sets (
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
CREATE TABLE workouts (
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
CREATE INDEX idx_daily_digests_user_date
    ON daily_digests(user_id, digest_date DESC);
CREATE INDEX idx_api_tokens_user ON api_tokens(user_id);
CREATE INDEX idx_login_attempts_user ON login_attempts(username);
CREATE INDEX idx_opengym_map_user ON opengym_user_map(wb_user_id);
CREATE INDEX idx_workouts_user_list
    ON workouts(wb_user_id, deleted_at, list_seq);
CREATE INDEX idx_workouts_user_source
    ON workouts(wb_user_id, source, opengym_user_id, source_id);
CREATE INDEX idx_exercises_workout ON workout_exercises(workout_id);
CREATE INDEX idx_sets_workout ON workout_sets(workout_id);
CREATE INDEX idx_changes_user_seq ON changes(wb_user_id, seq);
CREATE INDEX idx_changes_workout ON changes(workout_id);
DELETE FROM "sqlite_sequence";
COMMIT;
