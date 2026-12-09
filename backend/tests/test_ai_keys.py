"""Tests for the background API key endpoints (whalebrain/ai_keys.py).

Assumes the same conftest as test_backups.py: a `client` TestClient fixture,
an `env` fixture (env.db_path, env.wb_a), and auth()/TOKEN_A/TOKEN_B helpers.
The ai_keys router must be mounted in the test app — mount it in main.py the
same way as the backups router (see README.md in this package).

Run: pytest tests/test_ai_keys.py
"""

import hashlib
import os

import pytest

from .conftest import TOKEN_A, TOKEN_B, auth
from whalebrain import ai_keys, db

PATH = "/api/v1/ai-keys/background"
KEY1 = "sk-test-aaa-111"
KEY2 = "sk-test-bbb-222"
FP1 = hashlib.sha256(KEY1.encode()).hexdigest()
FP2 = hashlib.sha256(KEY2.encode()).hexdigest()


def _fingerprint(key: str) -> str:
    return hashlib.sha256(key.encode()).hexdigest()


@pytest.fixture(autouse=True)
def _master_key_and_schema(monkeypatch, tmp_path, env):
    """Temp master key file + user_ai_keys table in the test DB."""
    key_file = tmp_path / "ai_master.key"
    key_file.write_bytes(os.urandom(32))
    monkeypatch.setenv("AI_MASTER_KEY_FILE", str(key_file))
    conn = db.connect(env.db_path)
    try:
        ai_keys.ensure_schema(conn)
    finally:
        conn.close()


def _put(client, key=KEY1, version=1, fingerprint=FP1, token=TOKEN_A):
    return client.put(
        PATH,
        json={"key": key, "version": version, "fingerprint": fingerprint},
        headers=auth(token),
    )


def test_put_then_get_status(client):
    r = _put(client)
    assert r.status_code == 200
    body = r.json()
    assert body["has_key"] is True
    assert body["fingerprint"] == FP1
    assert body["version"] == 1
    assert body["stored_at"]
    assert "no-store" in r.headers["Cache-Control"]
    # The key itself is never returned.
    assert KEY1 not in r.text

    s = client.get(PATH, headers=auth(TOKEN_A))
    assert s.status_code == 200
    assert s.json()["has_key"] is True
    assert s.json()["fingerprint"] == FP1
    assert KEY1 not in s.text


def test_put_same_version_is_idempotent(client):
    a = _put(client)
    b = _put(client)
    assert a.json() == b.json()


def test_put_newer_version_replaces(client):
    assert _put(client).status_code == 200
    r = _put(client, key=KEY2, version=2, fingerprint=FP2)
    assert r.status_code == 200
    assert r.json()["version"] == 2
    assert r.json()["fingerprint"] == FP2
    assert client.get(PATH, headers=auth(TOKEN_A)).json()["fingerprint"] == FP2


def test_put_older_version_does_not_overwrite(client):
    assert _put(client, key=KEY2, version=2, fingerprint=FP2).status_code == 200
    r = _put(client, key=KEY1, version=1, fingerprint=FP1)
    assert r.status_code == 200
    # Stale upload returns the current (newer) state, does not overwrite.
    assert r.json()["version"] == 2
    assert r.json()["fingerprint"] == FP2


def test_put_bad_fingerprint_400(client):
    r = _put(client, key=KEY1, version=3, fingerprint=FP2)
    assert r.status_code == 400


def test_put_empty_key_400(client):
    r = _put(client, key="", version=3, fingerprint=FP1)
    assert r.status_code == 400


def test_put_version_zero_400(client):
    r = _put(client, key=KEY1, version=0, fingerprint=FP1)
    assert r.status_code == 400


def test_get_empty_status(client):
    s = client.get(PATH, headers=auth(TOKEN_A))
    assert s.status_code == 200
    assert s.json() == {"has_key": False, "fingerprint": None, "version": 0, "stored_at": None}


def test_delete_removes_key_and_is_idempotent(client):
    assert _put(client).status_code == 200
    d = client.delete(PATH, headers=auth(TOKEN_A))
    assert d.status_code == 204
    assert client.get(PATH, headers=auth(TOKEN_A)).json()["has_key"] is False
    # Deleting again is still a success.
    assert client.delete(PATH, headers=auth(TOKEN_A)).status_code == 204


def test_account_isolation(client):
    assert _put(client, token=TOKEN_A).status_code == 200
    # Another account sees no key and cannot delete this account's key.
    assert client.get(PATH, headers=auth(TOKEN_B)).json()["has_key"] is False
    assert client.delete(PATH, headers=auth(TOKEN_B)).status_code == 204
    assert client.get(PATH, headers=auth(TOKEN_A)).json()["has_key"] is True


def test_unauthenticated_401(client):
    assert _put(client, token="").status_code == 401
    assert client.get(PATH).status_code == 401
    assert client.delete(PATH).status_code == 401


def test_worker_round_trip(env):
    """PUT a key, then decrypt it through load_background_key (worker path)."""
    # The autouse fixture sets the master key file; put via direct store here.
    conn = db.connect(env.db_path)
    try:
        master_key = ai_keys.load_master_key()
        info = ai_keys._store_key(conn, env.wb_a, "background", KEY1, 1, FP1, master_key)
        assert info["version"] == 1
        assert ai_keys.load_background_key(conn, env.wb_a) == KEY1
        assert ai_keys.load_background_key(conn, "no-such-user") is None
    finally:
        conn.close()


def test_long_key_is_rejected_4xx(client):
    long_key = "sk-" + "x" * 9000
    r = _put(client, key=long_key, version=1, fingerprint=_fingerprint(long_key))
    assert r.status_code in (400, 422)


def test_missing_master_key_returns_503(client, monkeypatch, tmp_path):
    monkeypatch.setenv("AI_MASTER_KEY_FILE", str(tmp_path / "missing.key"))
    r = _put(client)
    assert r.status_code == 503
