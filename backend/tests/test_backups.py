import gzip
import hashlib
import json
import plistlib
from datetime import datetime, timedelta, timezone

from .conftest import TOKEN_A, TOKEN_B, auth
from whalebrain import backups, db

PATH = "/api/v1/app-backups"


def make_backup(preferences=None, files=None, pad=0, deleted_topic_ids=None):
    files = dict(files or {})
    if pad:
        files["pad.bin"] = b"x" * pad
    data = {
        "version": 1,
        "account": "test-account-hash",
        "preferences": preferences if preferences is not None else {"a": 1},
        "files": files,
        "healthQueue": b"",
        "legacyHealthState": {},
    }
    if deleted_topic_ids is not None:
        data["deleted_topic_ids"] = deleted_topic_ids
    return plistlib.dumps(data, fmt=plistlib.FMT_BINARY)


def history(*dates):
    return json.dumps({"savedAt": 0, "data": [{"date": date} for date in dates]}).encode()


def history_with_ids(*items):
    return json.dumps({
        "savedAt": 0,
        "data": [{"id": item_id, "date": date} for item_id, date in items],
    }).encode()


def put(client, payload, token=TOKEN_A):
    return client.post(PATH, content=payload, headers={
        **auth(token), "Content-Type": "application/octet-stream",
    })


def test_backup_versions_round_trip_and_are_account_scoped(client):
    first = make_backup(pad=10)
    next_version = make_backup(
        preferences={"a": 1, "b": 2},
        files={"topic-coach-history.json": b"hello"},
        pad=100,
    )
    a = put(client, first)
    assert a.status_code == 200
    first_receipt = a.json()
    assert put(client, first).json() == first_receipt

    b = put(client, next_version)
    assert b.status_code == 200
    second_receipt = b.json()
    assert second_receipt["id"] != first_receipt["id"]
    assert second_receipt["id"] == hashlib.sha256(next_version).hexdigest()

    listing = client.get(PATH, headers=auth(TOKEN_A))
    assert listing.json() == [second_receipt, first_receipt]
    assert "no-store" in listing.headers["Cache-Control"]
    for receipt, payload in ((first_receipt, first), (second_receipt, next_version)):
        download = client.get(f"{PATH}/{receipt['id']}", headers=auth(TOKEN_A))
        assert download.content == payload
        assert download.headers["Content-Type"] == "application/octet-stream"
        assert "no-store" in download.headers["Cache-Control"]
        assert client.get(f"{PATH}/{receipt['id']}", headers=auth(TOKEN_B)).status_code == 404
    assert client.get(PATH, headers=auth(TOKEN_B)).json() == []
    assert client.get(PATH).status_code == 401


def test_empty_oversize_and_quota_failures_keep_previous(client, monkeypatch):
    saved = put(client, make_backup(pad=10)).json()
    assert put(client, b"").status_code == 400
    assert client.get(PATH, headers=auth(TOKEN_A)).json() == [saved]

    monkeypatch.setattr(backups, "MAX_BYTES", 10)
    assert put(client, b"x" * 11).status_code == 413


def test_quota_full_returns_507(client, monkeypatch):
    monkeypatch.setattr(backups, "ACCOUNT_BYTES", 1)
    assert put(client, make_backup(pad=100)).status_code == 507


def test_incremental_content_checks_by_business_id(client):
    old = make_backup(
        preferences={"a": 1, "b": 2},
        files={"keep-coach-history.json": history_with_ids(("m1", 100), ("m2", 200), ("m3", 300))},
        pad=500,
    )
    assert put(client, old).status_code == 200

    # missing preference is fine: a setting was removed, not data loss
    missing_pref = make_backup(
        preferences={"a": 1},
        files={"keep-coach-history.json": history_with_ids(("m1", 100), ("m2", 200), ("m3", 300))},
        pad=1000,
    )
    assert put(client, missing_pref).status_code == 200
    # middle message silently dropped: latest date still moved forward,
    # but business id m2 is gone
    middle_lost = make_backup(
        preferences={"a": 1, "b": 2},
        files={"keep-coach-history.json": history_with_ids(("m1", 100), ("m3", 300))},
        pad=1000,
    )
    assert put(client, middle_lost).status_code == 400
    # chat latest date went backwards
    backwards = make_backup(
        preferences={"a": 1, "b": 2},
        files={"keep-coach-history.json": history_with_ids(("m1", 100), ("m2", 150))},
        pad=1000,
    )
    assert put(client, backwards).status_code == 400
    # chat history cleared
    cleared = make_backup(
        preferences={"a": 1, "b": 2},
        files={"keep-coach-history.json": history()},
        pad=1000,
    )
    assert put(client, cleared).status_code == 400
    # whole session file deleted by the user is allowed
    session_deleted = make_backup(
        preferences={"a": 1, "b": 2},
        files={},
        pad=1000,
    )
    assert put(client, session_deleted).status_code == 200
    # smaller backup (photos/cache removed) but chat date moved forward is valid
    smaller_newer = make_backup(
        preferences={"a": 1, "b": 2},
        files={"keep-coach-history.json": history_with_ids(("m1", 100), ("m2", 200), ("m3", 300))},
        pad=0,
    )
    assert put(client, smaller_newer).status_code == 200


def test_incremental_content_checks_memory_ids(client):
    old = make_backup(
        files={"x-health-memory.json": history_with_ids(("mem1", 100), ("mem2", 200))},
        pad=500,
    )
    assert put(client, old).status_code == 200
    lost = make_backup(
        files={"x-health-memory.json": history_with_ids(("mem2", 200))},
        pad=1000,
    )
    assert put(client, lost).status_code == 400
    kept = make_backup(
        files={"x-health-memory.json": history_with_ids(("mem1", 100), ("mem2", 200), ("mem3", 300))},
        pad=1000,
    )
    assert put(client, kept).status_code == 200


def test_smaller_backup_without_chat_regression_is_accepted(client):
    first = make_backup(pad=1000)
    assert put(client, first).status_code == 200
    smaller = make_backup(pad=0)
    assert put(client, smaller).status_code == 200
    listing = client.get(PATH, headers=auth(TOKEN_A)).json()
    assert listing[0]["bytes"] == len(smaller)


def test_gzip_one_shot_and_chunked(client):
    raw = make_backup(pad=2 * 1024 * 1024 + 123)
    compressed = gzip.compress(raw)
    assert len(compressed) < len(raw)
    digest = hashlib.sha256(raw).hexdigest()

    # one-shot gzip
    r = put(client, compressed)
    assert r.status_code == 200
    receipt = r.json()
    assert receipt["id"] == digest
    assert receipt["bytes"] == len(raw)
    assert client.get(f"{PATH}/{digest}", headers=auth(TOKEN_A)).content == raw

    # chunked gzip: bytes = compressed length, sha256 = uncompressed plist
    init = client.post(PATH + "/uploads", headers=auth(TOKEN_A), json={
        "bytes": len(compressed), "sha256": digest,
    })
    upload_id = init.json()["upload_id"]
    chunk = backups.CHUNK_BYTES
    for index, offset in enumerate(range(0, len(compressed), chunk)):
        assert client.put(
            f"{PATH}/uploads/{upload_id}/chunks/{index}",
            content=compressed[offset:offset + chunk],
            headers={**auth(TOKEN_A), "Content-Type": "application/octet-stream"},
        ).status_code == 200
    done = client.post(f"{PATH}/uploads/{upload_id}/complete", headers=auth(TOKEN_A), json={})
    assert done.status_code == 200
    assert done.json()["id"] == digest
    assert done.json()["bytes"] == len(raw)


def test_bad_gzip_is_400(client):
    assert put(client, b"\x1f\x8bnot-a-gzip-stream").status_code == 400


def test_chunked_upload_round_trip_and_progress(client):
    payload = make_backup(pad=2 * 1024 * 1024 + 123)
    digest = hashlib.sha256(payload).hexdigest()
    init = client.post(PATH + "/uploads", headers=auth(TOKEN_A), json={
        "bytes": len(payload), "sha256": digest,
    })
    assert init.status_code == 200
    upload_id = init.json()["upload_id"]

    chunk = backups.CHUNK_BYTES
    for index, offset in enumerate(range(0, len(payload), chunk)):
        part = payload[offset:offset + chunk]
        r = client.put(f"{PATH}/uploads/{upload_id}/chunks/{index}", content=part, headers={
            **auth(TOKEN_A), "Content-Type": "application/octet-stream",
        })
        assert r.status_code == 200
        assert r.json() == {"index": index, "received": len(part)}

    progress = client.get(f"{PATH}/uploads/{upload_id}", headers=auth(TOKEN_A))
    assert progress.status_code == 200
    assert progress.json()["received"] == list(range((len(payload) + chunk - 1) // chunk))

    done = client.post(f"{PATH}/uploads/{upload_id}/complete", headers=auth(TOKEN_A), json={})
    assert done.status_code == 200
    receipt = done.json()
    assert receipt["id"] == digest
    assert receipt["bytes"] == len(payload)
    assert client.get(f"{PATH}/{digest}", headers=auth(TOKEN_A)).content == payload
    # temp directory is removed
    assert client.get(f"{PATH}/uploads/{upload_id}", headers=auth(TOKEN_A)).status_code == 404


def test_chunked_upload_errors_and_account_isolation(client):
    payload = make_backup(pad=2 * 1024 * 1024 + 123)
    digest = hashlib.sha256(payload).hexdigest()
    assert client.post(PATH + "/uploads", headers=auth(TOKEN_A), json={
        "bytes": 0, "sha256": digest,
    }).status_code == 400
    assert client.post(PATH + "/uploads", headers=auth(TOKEN_A), json={
        "bytes": len(payload), "sha256": "not-a-digest",
    }).status_code == 400

    init = client.post(PATH + "/uploads", headers=auth(TOKEN_A), json={
        "bytes": len(payload), "sha256": digest,
    })
    upload_id = init.json()["upload_id"]
    assert client.get(f"{PATH}/uploads/{upload_id}", headers=auth(TOKEN_B)).status_code == 404
    assert client.put(f"{PATH}/uploads/{upload_id}/chunks/0", content=b"x", headers={
        **auth(TOKEN_B), "Content-Type": "application/octet-stream",
    }).status_code == 404

    # missing chunk
    missing = client.post(f"{PATH}/uploads/{upload_id}/complete", headers=auth(TOKEN_A), json={})
    assert missing.status_code == 400

    # wrong size for a non-final chunk
    bad = client.put(f"{PATH}/uploads/{upload_id}/chunks/0", content=b"x", headers={
        **auth(TOKEN_A), "Content-Type": "application/octet-stream",
    })
    assert bad.status_code == 400

    # upload whole payload, then checksum mismatch resets the upload
    small = make_backup(pad=100)
    bad_digest = "f" * 64
    init2 = client.post(PATH + "/uploads", headers=auth(TOKEN_A), json={
        "bytes": len(small), "sha256": bad_digest,
    })
    upload_id2 = init2.json()["upload_id"]
    assert client.put(f"{PATH}/uploads/{upload_id2}/chunks/0", content=small, headers={
        **auth(TOKEN_A), "Content-Type": "application/octet-stream",
    }).status_code == 200
    checksum = client.post(f"{PATH}/uploads/{upload_id2}/complete", headers=auth(TOKEN_A), json={})
    assert checksum.status_code == 400
    assert client.get(f"{PATH}/uploads/{upload_id2}", headers=auth(TOKEN_A)).status_code == 404


def test_prune_keeps_recent_and_drops_old(env):
    conn = db.connect(env.db_path)
    now = datetime.now(timezone.utc)
    rows = [
        ("a" * 64, now - timedelta(days=1)),
        ("b" * 64, now - timedelta(days=8)),
        ("c" * 64, now - timedelta(days=40)),
    ]
    try:
        with db.transaction(conn):
            for digest, created in rows:
                conn.execute(
                    "INSERT INTO app_backups(user_id,id,created_at,size,payload) "
                    "VALUES(?,?,?,?,?)",
                    (env.wb_a, digest, db.iso_z(created), 1, b"x"),
                )
        backups._prune_backups(conn, env.wb_a)
        left = {row["id"] for row in conn.execute(
            "SELECT id FROM app_backups WHERE user_id=?", (env.wb_a,)
        )}
        assert "a" * 64 in left
        assert "b" * 64 in left
        assert "c" * 64 not in left
    finally:
        conn.close()


def test_prune_keeps_newest_per_iso_week_for_7_to_30_days(env):
    conn = db.connect(env.db_path)
    now = datetime.now(timezone.utc)
    monday = (now - timedelta(days=14))
    monday = (monday - timedelta(days=monday.weekday())).replace(
        hour=12, minute=0, second=0, microsecond=0
    )
    same_week = [monday, monday + timedelta(days=2), monday + timedelta(days=4)]
    digests = [f"{index:064x}" for index in range(1, 4)]
    try:
        with db.transaction(conn):
            for digest, created in zip(digests, same_week):
                conn.execute(
                    "INSERT INTO app_backups(user_id,id,created_at,size,payload) "
                    "VALUES(?,?,?,?,?)",
                    (env.wb_a, digest, db.iso_z(created), 1, b"x"),
                )
        backups._prune_backups(conn, env.wb_a)
        left = {row["id"] for row in conn.execute(
            "SELECT id FROM app_backups WHERE user_id=?", (env.wb_a,)
        )}
        # The two newest are never deleted, even in the same ISO week;
        # only the oldest in the week is pruned.
        assert digests[2] in left
        assert digests[1] in left
        assert digests[0] not in left
    finally:
        conn.close()


def test_prune_keeps_latest_two_forever(env):
    conn = db.connect(env.db_path)
    now = datetime.now(timezone.utc)
    rows = [
        ("a" * 64, now - timedelta(days=40)),
        ("b" * 64, now - timedelta(days=60)),
        ("c" * 64, now - timedelta(days=90)),
    ]
    try:
        with db.transaction(conn):
            for digest, created in rows:
                conn.execute(
                    "INSERT INTO app_backups(user_id,id,created_at,size,payload) "
                    "VALUES(?,?,?,?,?)",
                    (env.wb_a, digest, db.iso_z(created), 1, b"x"),
                )
        backups._prune_backups(conn, env.wb_a)
        left = {row["id"] for row in conn.execute(
            "SELECT id FROM app_backups WHERE user_id=?", (env.wb_a,)
        )}
        assert "a" * 64 in left
        assert "b" * 64 in left
        assert "c" * 64 not in left
    finally:
        conn.close()


# --- Streaming gunzip with an output cap ---

def test_gunzip_bomb_is_rejected_without_inflating():
    import pytest as _pytest
    from fastapi import HTTPException as _HTTPException
    # 200 MB of zeros compresses to ~200 KB; must be rejected at the 64 MB cap.
    bomb = gzip.compress(b"\0" * (200 * 1024 * 1024))
    assert len(bomb) < 1024 * 1024
    with _pytest.raises(_HTTPException) as excinfo:
        backups._maybe_gunzip(bomb)
    assert excinfo.value.status_code == 400


def test_gunzip_round_trip_at_limit_and_over():
    raw = bytes(1024)
    assert backups._maybe_gunzip(gzip.compress(raw)) == raw
    at_limit = b"\0" * backups.MAX_BYTES
    assert backups._maybe_gunzip(gzip.compress(at_limit)) == at_limit
    import pytest as _pytest
    from fastapi import HTTPException as _HTTPException
    over = b"\0" * (backups.MAX_BYTES + 1)
    with _pytest.raises(_HTTPException) as excinfo:
        backups._maybe_gunzip(gzip.compress(over))
    assert excinfo.value.status_code == 400


def test_gunzip_truncated_and_trailing_data_are_400():
    import pytest as _pytest
    from fastapi import HTTPException as _HTTPException
    good = gzip.compress(b"hello world")
    with _pytest.raises(_HTTPException):
        backups._maybe_gunzip(good[:-5])
    with _pytest.raises(_HTTPException):
        backups._maybe_gunzip(good + b"trailing-garbage")
    # Non-gzip payloads pass through untouched.
    assert backups._maybe_gunzip(b"plain-bytes") == b"plain-bytes"


def test_deleted_topic_ids_allow_explicit_session_deletion(client):
    files = {
        "topic-a-coach-history.json": history_with_ids(("m1", 100)),
        "topic-b-health-memory.json": history_with_ids(("mem1", 100)),
    }
    assert put(client, make_backup(files=files, pad=1)).status_code == 200

    # No tombstone list: old-client behaviour stays permissive.
    assert put(client, make_backup(files={}, pad=2)).status_code == 200

    # Establish a fresh two-session baseline (different hash from pad=1).
    assert put(client, make_backup(files=files, pad=3)).status_code == 200
    assert put(client, make_backup(files={}, deleted_topic_ids=[])).status_code == 400

    # Both explicitly deleted sessions are allowed.
    allowed = make_backup(files={}, deleted_topic_ids=["topic-a", "topic-b"])
    assert put(client, allowed).status_code == 200

    # A session that remains but is not listed is still checked normally.
    assert put(client, make_backup(files=files, pad=4)).status_code == 200
    kept_a = make_backup(
        files={"topic-b-health-memory.json": history_with_ids(("mem1", 100))},
        deleted_topic_ids=["topic-b"],
    )
    assert put(client, kept_a).status_code == 400
