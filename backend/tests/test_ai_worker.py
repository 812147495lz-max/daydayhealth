import hashlib
import os

import pytest

from whalebrain import ai_keys, ai_worker, db


@pytest.fixture(autouse=True)
def _master_key(monkeypatch, tmp_path):
    key_file = tmp_path / "ai_master.key"
    key_file.write_bytes(os.urandom(32))
    monkeypatch.setenv("AI_MASTER_KEY_FILE", str(key_file))


def _store(env, user_id: str, key: str, version: int = 1):
    conn = db.connect(env.db_path)
    try:
        ai_keys.ensure_schema(conn)
        fingerprint = hashlib.sha256(key.encode()).hexdigest()
        return ai_keys._store_key(
            conn, user_id, ai_keys.SCOPE_BACKGROUND, key, version, fingerprint,
            ai_keys.load_master_key(),
        )
    finally:
        conn.close()


def test_no_keys_is_not_an_error(env):
    conn = db.connect(env.db_path)
    try:
        status = ai_worker.check_keys(conn)
    finally:
        conn.close()
    assert status["configured"] == 0
    assert status["readable"] == 0
    assert status["unreadable"] == 0
    assert status["users"] == 2


def test_readable_and_tampered_keys(env):
    _store(env, env.wb_a, "sk-readable-111")
    conn = db.connect(env.db_path)
    try:
        ai_keys.ensure_schema(conn)
        with db.transaction(conn):
            conn.execute(
                "INSERT INTO user_ai_keys(user_id,scope,ciphertext,nonce,version,"
                "fingerprint,created_at,updated_at) VALUES(?,?,?,?,?,?,?,?)",
                (env.wb_b, ai_keys.SCOPE_BACKGROUND, b"bad-cipher", b"bad-nonce",
                 1, "f" * 64, db.utc_now_iso(), db.utc_now_iso()),
            )
        status = ai_worker.check_keys(conn)
    finally:
        conn.close()
    assert status["configured"] == 2
    assert status["readable"] == 1
    assert status["unreadable"] == 1


def test_cycle_writes_status_meta(env):
    _store(env, env.wb_a, "sk-readable-222")
    status = ai_worker.run_cycle(env.settings)
    assert status["configured"] == 1
    assert status["readable"] == 1
    conn = db.connect(env.db_path)
    try:
        assert db.get_meta(conn, ai_worker.META_CHECKED_AT) == status["checked_at"]
        assert db.get_meta(conn, ai_worker.META_STATUS)
    finally:
        conn.close()
