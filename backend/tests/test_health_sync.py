from __future__ import annotations

from whalebrain import db

from .conftest import TOKEN_A, TOKEN_B, auth

PATH = "/v1/health/sync/batch"


def sample(external_id, **overrides):
    data = {
        "external_id": external_id,
        "kind": "body_mass",
        "observed_at": "2026-12-10T06:30:00Z",
        "value": 62.5,
        "unit": "kg",
    }
    data.update(overrides)
    return data


def post(client, token, samples=None, deleted_ids=None, **overrides):
    body = {
        "batch_id": "batch-1",
        "source": "apple_health",
        "samples": samples if samples is not None else [],
        "deleted_ids": deleted_ids if deleted_ids is not None else [],
    }
    body.update(overrides)
    return client.post(PATH, json=body, headers=auth(token))


def rows(env, user_id):
    return db.connect(env.db_path).execute(
        "SELECT external_id, kind, observed_at, value, unit, deleted "
        "FROM health_sync_samples WHERE user_id=? ORDER BY external_id",
        (user_id,),
    ).fetchall()


def test_requires_auth(client):
    assert post(client, "bad-token").status_code == 401
    assert client.post(PATH, json={
        "batch_id": "b", "source": "s", "samples": [], "deleted_ids": [],
    }).status_code == 401


def test_upload_inserts_and_counts(client, env):
    r = post(client, TOKEN_A, [sample("uuid-1"), sample("uuid-2", kind="body_fat", value=18.2, unit="%")])
    assert r.status_code == 200, r.text
    assert r.json() == {"inserted": 2, "updated": 0, "deleted": 0, "received": 2}
    stored = rows(env, env.wb_a)
    assert len(stored) == 2
    first = stored[0]
    assert first["external_id"] == "uuid-1"
    assert first["kind"] == "body_mass"
    assert first["value"] == 62.5
    assert first["unit"] == "kg"
    assert first["deleted"] == 0


def test_repeat_upload_is_update_not_insert(client, env):
    assert post(client, TOKEN_A, [sample("uuid-1")]).json()["inserted"] == 1
    again = post(client, TOKEN_A, [sample("uuid-1", value=63.0)])
    assert again.status_code == 200, again.text
    assert again.json() == {"inserted": 0, "updated": 1, "deleted": 0, "received": 1}
    stored = rows(env, env.wb_a)
    assert len(stored) == 1
    assert stored[0]["value"] == 63.0


def test_delete_marks_tombstone_and_reupload_revives(client, env):
    post(client, TOKEN_A, [sample("uuid-1"), sample("uuid-2")])
    deleted = post(client, TOKEN_A, deleted_ids=["uuid-1"])
    assert deleted.status_code == 200, deleted.text
    assert deleted.json() == {"inserted": 0, "updated": 0, "deleted": 1, "received": 1}
    stored = {row["external_id"]: row for row in rows(env, env.wb_a)}
    assert stored["uuid-1"]["deleted"] == 1
    assert stored["uuid-2"]["deleted"] == 0
    # Deleting an already-deleted id is idempotent.
    assert post(client, TOKEN_A, deleted_ids=["uuid-1"]).json()["deleted"] == 1
    # A later sample with the same external_id revives the row.
    revived = post(client, TOKEN_A, [sample("uuid-1", value=62.8)])
    assert revived.json() == {"inserted": 0, "updated": 1, "deleted": 0, "received": 1}
    assert rows(env, env.wb_a)[0]["deleted"] == 0


def test_delete_unknown_id_writes_tombstone(client, env):
    r = post(client, TOKEN_A, deleted_ids=["never-seen"])
    assert r.status_code == 200, r.text
    assert r.json()["deleted"] == 1
    stored = rows(env, env.wb_a)
    assert len(stored) == 1
    assert stored[0]["external_id"] == "never-seen"
    assert stored[0]["deleted"] == 1


def test_account_isolation(client, env):
    assert post(client, TOKEN_A, [sample("uuid-1")]).json()["inserted"] == 1
    # Same external_id from another account is a separate row, not an update.
    assert post(client, TOKEN_B, [sample("uuid-1", value=70.0)]).json() == {
        "inserted": 1, "updated": 0, "deleted": 0, "received": 1,
    }
    assert len(rows(env, env.wb_a)) == 1
    assert len(rows(env, env.wb_b)) == 1
    assert rows(env, env.wb_b)[0]["value"] == 70.0
    assert rows(env, env.wb_a)[0]["value"] == 62.5


def test_rejects_bad_requests(client):
    assert post(client, TOKEN_A, samples=[{"kind": "body_mass"}]).status_code == 422
    assert post(client, TOKEN_A, samples=[sample("uuid-1", observed_at="not-a-date")]).status_code == 422
    assert post(client, TOKEN_A, samples=[sample("")]).status_code == 422
    assert post(client, TOKEN_A, samples=[sample("uuid-1", value="heavy")]).status_code == 422
    assert client.post(PATH, json={"source": "apple_health", "samples": []},
                       headers=auth(TOKEN_A)).status_code == 422
    too_many = [sample(f"uuid-{i}") for i in range(1001)]
    assert post(client, TOKEN_A, samples=too_many).status_code == 422
    assert post(client, TOKEN_A, deleted_ids=["x"] * 1001).status_code == 422
