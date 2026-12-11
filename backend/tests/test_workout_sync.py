from __future__ import annotations

from datetime import datetime, timedelta, timezone

from .conftest import TOKEN_A, TOKEN_B, WB_A, auth, rows

ROOT = "/v1/workouts"


def payload(external_id="apple-w-1", kind="Running", start="2026-11-04T10:00:00Z",
            end="2026-11-04T11:00:00Z", source="apple_health_workout"):
    return {
        "source": source,
        "external_id": external_id,
        "kind": kind,
        "started_at": start,
        "ended_at": end,
    }


def upload(client, token=TOKEN_A, **overrides):
    return client.post(ROOT, headers=auth(token), json=payload(**overrides))


def delete(client, token=TOKEN_A, **overrides):
    body = payload(**overrides)
    return client.post(
        ROOT + "/delete",
        headers=auth(token),
        json={"source": body["source"], "external_id": body["external_id"]},
    )


def query(client, token=TOKEN_A, **params):
    return client.get(ROOT, headers=auth(token), params=params)


def test_upload_creates_integer_id_and_stores_row(client, env):
    response = upload(client)
    assert response.status_code == 200
    body = response.json()
    assert isinstance(body["id"], int) and body["id"] > 0
    assert body["created"] is True
    assert "no-store" in response.headers["Cache-Control"]

    stored = rows(env, "SELECT rowid, * FROM workouts")
    assert len(stored) == 1
    row = stored[0]
    assert row["rowid"] == body["id"]
    assert row["wb_user_id"] == WB_A
    assert row["opengym_user_id"] == WB_A
    assert row["source"] == "apple_health_workout"
    assert row["source_id"] == "apple-w-1"
    assert row["name"] == "Running"
    assert row["started_at"] == "2026-11-04T10:00:00Z"
    assert row["ended_at"] == "2026-11-04T11:00:00Z"
    assert row["deleted_at"] is None


def test_reupload_is_idempotent_update(client, env):
    first = upload(client).json()
    second = upload(
        client,
        kind="Trail Running",
        start="2026-11-04T10:30:00Z",
        end="2026-11-04T11:30:00Z",
    )
    assert second.status_code == 200
    body = second.json()
    assert body["id"] == first["id"]
    assert body["created"] is False
    stored = rows(env, "SELECT * FROM workouts")
    assert len(stored) == 1
    assert stored[0]["name"] == "Trail Running"
    assert stored[0]["started_at"] == "2026-11-04T10:30:00Z"


def test_delete_is_soft_and_reupload_revives_same_row(client, env):
    created = upload(client).json()
    deleted = delete(client)
    assert deleted.status_code == 200
    assert deleted.json() == {"deleted": True}
    row = rows(env, "SELECT * FROM workouts")[0]
    assert row["deleted_at"] is not None
    assert query(client).json() == []

    # Delete is idempotent.
    assert delete(client).status_code == 200
    assert delete(client).json() == {"deleted": True}

    revived = upload(client).json()
    assert revived["id"] == created["id"]
    assert revived["created"] is False
    row = rows(env, "SELECT * FROM workouts")[0]
    assert row["deleted_at"] is None
    items = query(client).json()
    assert [item["id"] for item in items] == [created["id"]]
    assert items[0]["sets"] == []


def test_query_order_pagination_and_sets_empty(client):
    created = []
    for index in range(5):
        start = datetime(2026, 11, 4, 10 + index, tzinfo=timezone.utc)
        response = upload(
            client,
            external_id=f"apple-page-{index}",
            start=start.isoformat().replace("+00:00", "Z"),
            end=(start + timedelta(hours=1)).isoformat().replace("+00:00", "Z"),
        )
        created.append(response.json()["id"])

    first = query(client, limit=2).json()
    assert [item["id"] for item in first] == [created[4], created[3]]
    assert all(item["sets"] == [] for item in first)
    assert first[0]["started_epoch"] == int(
        datetime(2026, 11, 4, 14, tzinfo=timezone.utc).timestamp()
    )

    cursor = first[-1]
    second = query(
        client, limit=2,
        before_epoch=cursor["started_epoch"], before_id=cursor["id"],
    ).json()
    assert [item["id"] for item in second] == [created[2], created[1]]
    cursor = second[-1]
    third = query(
        client, limit=2,
        before_epoch=cursor["started_epoch"], before_id=cursor["id"],
    ).json()
    assert [item["id"] for item in third] == [created[0]]

    # Account isolation.
    assert query(client, token=TOKEN_B).json() == []


def test_auth_bad_requests_and_cursor_validation(client, env):
    assert client.post(ROOT, json=payload()).status_code == 401
    assert client.get(ROOT).status_code == 401

    assert client.post(ROOT, headers=auth(TOKEN_A), json={"source": "x"}).status_code == 422
    assert upload(client, start="2026-11-04T10:00:00").status_code == 400  # naive
    assert upload(
        client, start="2026-11-04T12:00:00Z", end="2026-11-04T11:00:00Z"
    ).status_code == 400
    assert upload(client, source="").status_code == 422

    assert query(client, before_epoch=123).status_code == 400
    assert query(client, before_id=1).status_code == 400
    assert query(client, limit=0).status_code == 422
    assert query(client, limit=501).status_code == 422

    # Deleting an unknown workout is idempotent success, not an error.
    assert delete(client, external_id="does-not-exist").json() == {"deleted": True}
    assert rows(env, "SELECT * FROM workouts") == []


def test_must_change_password_blocks_workout_sync(client, env):
    from whalebrain import db

    conn = db.connect(env.db_path)
    try:
        conn.execute("UPDATE users SET must_change_password=1 WHERE id=?", (WB_A,))
        conn.commit()
    finally:
        conn.close()
    assert client.post(ROOT, headers=auth(TOKEN_A), json=payload()).status_code == 403
    assert client.get(ROOT, headers=auth(TOKEN_A)).status_code == 403


def test_pagination_same_epoch_uses_id_tiebreaker(client):
    first = upload(client, external_id="same-epoch-a").json()
    second = upload(client, external_id="same-epoch-b").json()
    assert first["id"] != second["id"]

    page1 = query(client, limit=1).json()
    assert len(page1) == 1
    assert page1[0]["id"] == max(first["id"], second["id"])
    page2 = query(
        client, limit=1,
        before_epoch=page1[0]["started_epoch"], before_id=page1[0]["id"],
    ).json()
    assert len(page2) == 1
    assert page2[0]["id"] == min(first["id"], second["id"])


def test_query_skips_unparseable_started_at_rows(client, env):
    from whalebrain import db

    now = "2026-11-04T10:00:00Z"
    conn = db.connect(env.db_path)
    try:
        conn.execute(
            "INSERT INTO workouts(id, wb_user_id, opengym_user_id, source, source_id, "
            "date, started_at, ended_at, name, source_updated_at, content_hash, "
            "list_seq, deleted_at, created_at, updated_at) "
            "VALUES(?,?,?,?,?,?,?,?,?,?,?,?,NULL,?,?)",
            ("wb_bad_time", env.wb_a, env.wb_a, "apple_health_workout", "bad-time",
             "2026-11-04", "not-a-date", now, "Bad", now, "hash", 999, now, now),
        )
        conn.commit()
    finally:
        conn.close()
    assert query(client).status_code == 200
    assert query(client).json() == []
