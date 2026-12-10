import base64
import json

from whalebrain import db

from .conftest import TOKEN_A, TOKEN_B, auth

PATH = "/api/v1/app-sync/exchange"


def b64(payload):
    return base64.b64encode(json.dumps(payload, ensure_ascii=False).encode()).decode()


def mutation(mutation_id, kind, record_id, base_revision=0, deleted=False, payload=None):
    return {
        "mutation_id": mutation_id,
        "kind": kind,
        "record_id": record_id,
        "base_revision": base_revision,
        "deleted": deleted,
        "payload": payload,
    }


def exchange(client, token, mutations=None, cursor=None, device_id="device-1", schema_version=1):
    body = {"schema_version": schema_version, "device_id": device_id, "mutations": mutations or []}
    if cursor is not None:
        body["cursor"] = cursor
    return client.post(PATH, json=body, headers=auth(token))


def test_requires_auth(client):
    assert client.post(PATH, json={"schema_version": 1, "device_id": "d"}).status_code == 401


def test_exchange_applies_and_returns_changes(client):
    meal = {"id": "meal-1", "date": "2026-12-10", "food": "米饭", "calories": 500}
    r = exchange(client, TOKEN_A, [mutation("m-1", "meal", "meal-1", payload=b64(meal))])
    assert r.status_code == 200, r.text
    body = r.json()
    assert body["schema_version"] == 1
    assert body["outcomes"] == [{
        "mutation_id": "m-1",
        "status": "applied",
        "record": {
            "kind": "meal", "record_id": "meal-1", "revision": 1,
            "deleted": False, "payload": b64(meal), "device_id": "device-1",
        },
    }]
    assert body["changes"] == [body["outcomes"][0]["record"]]
    assert body["changes"][0]["revision"] == 1
    assert body["next_cursor"] != "0"
    assert body["has_more"] is False

    # Pulling again from the start returns the record; pulling from the
    # returned cursor returns nothing.
    again = exchange(client, TOKEN_A, cursor="0")
    assert [c["record_id"] for c in again.json()["changes"]] == ["meal-1"]
    caught_up = exchange(client, TOKEN_A, cursor=body["next_cursor"])
    assert caught_up.json()["changes"] == []
    assert caught_up.json()["has_more"] is False


def test_conflict_on_stale_base_revision(client):
    meal = {"id": "meal-1", "food": "米饭"}
    assert exchange(client, TOKEN_A, [
        mutation("m-1", "meal", "meal-1", payload=b64(meal)),
    ]).json()["outcomes"][0]["status"] == "applied"
    # Stale writer still on base 0: conflict, server record wins.
    stale = exchange(client, TOKEN_A, [
        mutation("m-2", "meal", "meal-1", base_revision=0, payload=b64({**meal, "food": "面条"})),
    ]).json()
    assert stale["outcomes"][0]["status"] == "conflict"
    assert stale["outcomes"][0]["record"]["revision"] == 1
    assert json.loads(base64.b64decode(stale["outcomes"][0]["record"]["payload"])) == meal
    # Caught-up writer applies on top.
    fresh = exchange(client, TOKEN_A, [
        mutation("m-3", "meal", "meal-1", base_revision=1, payload=b64({**meal, "food": "面条"})),
    ]).json()
    assert fresh["outcomes"][0]["status"] == "applied"
    assert fresh["outcomes"][0]["record"]["revision"] == 2


def test_retried_mutation_applies_once(client, env):
    meal = {"id": "meal-1", "food": "米饭"}
    first = exchange(client, TOKEN_A, [mutation("m-1", "meal", "meal-1", payload=b64(meal))]).json()
    assert first["outcomes"][0]["record"]["revision"] == 1
    second = exchange(client, TOKEN_A, [mutation("m-1", "meal", "meal-1", payload=b64(meal))]).json()
    assert second["outcomes"][0]["status"] == "applied"
    assert second["outcomes"][0]["record"]["revision"] == 1
    rows = db.connect(env.db_path).execute(
        "SELECT COUNT(*) FROM app_sync_changes WHERE user_id=?", (env.wb_a,)
    ).fetchone()[0]
    assert rows == 1


def test_delete_tombstone(client):
    meal = {"id": "meal-1", "food": "米饭"}
    exchange(client, TOKEN_A, [mutation("m-1", "meal", "meal-1", payload=b64(meal))])
    deleted = exchange(client, TOKEN_A, [
        mutation("m-2", "meal", "meal-1", base_revision=1, deleted=True),
    ]).json()
    assert deleted["outcomes"][0]["status"] == "applied"
    record = deleted["outcomes"][0]["record"]
    assert record["revision"] == 2
    assert record["deleted"] is True
    assert record["payload"] is None
    pulled = exchange(client, TOKEN_A, cursor="0").json()
    assert pulled["changes"][0]["deleted"] is True


def test_two_mutations_same_record_deduped_in_changes(client):
    meal = {"id": "meal-1", "food": "米饭"}
    body = exchange(client, TOKEN_A, [
        mutation("m-1", "meal", "meal-1", payload=b64(meal)),
        mutation("m-2", "meal", "meal-1", base_revision=1, payload=b64({**meal, "food": "面条"})),
    ]).json()
    assert [o["record"]["revision"] for o in body["outcomes"]] == [1, 2]
    assert len(body["changes"]) == 1
    assert body["changes"][0]["revision"] == 2


def test_rejects_bad_requests(client):
    meal = {"id": "meal-1", "food": "米饭"}
    assert exchange(client, TOKEN_A, schema_version=2).status_code == 400
    assert exchange(client, TOKEN_A, cursor="abc").status_code == 400
    assert exchange(client, TOKEN_A, [
        mutation("m-1", "meal", "meal-1", payload="!!!not-base64!!!"),
    ]).status_code == 400
    assert exchange(client, TOKEN_A, [
        mutation("m-1", "meal", "meal-1", deleted=True, payload=b64(meal)),
    ]).status_code == 400
    assert exchange(client, TOKEN_A, [mutation("m-1", "meal", "meal-1")]).status_code == 400
    assert exchange(client, TOKEN_A, [mutation("m-1", "", "meal-1", payload=b64(meal))]).status_code == 400
    assert exchange(client, TOKEN_A, [mutation("m-1", "meal", "meal-1", base_revision=-1, payload=b64(meal))]).status_code == 400
    assert client.post(PATH, json={"schema_version": 1, "mutations": []}, headers=auth(TOKEN_A)).status_code == 422
    too_many = [mutation(f"m-{i}", "meal", f"meal-{i}", payload=b64(meal)) for i in range(101)]
    assert exchange(client, TOKEN_A, too_many).status_code == 400


def test_account_isolation(client):
    meal = {"id": "meal-1", "food": "米饭"}
    exchange(client, TOKEN_A, [mutation("m-1", "meal", "meal-1", payload=b64(meal))])
    other = exchange(client, TOKEN_B, cursor="0").json()
    assert other["changes"] == []
    assert other["outcomes"] == []
    assert other["next_cursor"] == "0"


def test_changes_pagination(client, env):
    conn = db.connect(env.db_path)
    try:
        with db.transaction(conn):
            for index in range(101):
                conn.execute(
                    "INSERT INTO app_sync_records"
                    "(user_id, kind, record_id, revision, deleted, payload, device_id, updated_at) "
                    "VALUES(?,?,?,?,?,?,?,?)",
                    (env.wb_a, "meal", f"meal-{index}", 1, 0, b"{}", "device-1", db.utc_now_iso()),
                )
                conn.execute(
                    "INSERT INTO app_sync_changes(user_id, kind, record_id, revision, changed_at) "
                    "VALUES(?,?,?,?,?)",
                    (env.wb_a, "meal", f"meal-{index}", 1, db.utc_now_iso()),
                )
    finally:
        conn.close()
    first = exchange(client, TOKEN_A, cursor="0").json()
    assert len(first["changes"]) == 100
    assert first["has_more"] is True
    second = exchange(client, TOKEN_A, cursor=first["next_cursor"]).json()
    assert len(second["changes"]) == 1
    assert second["has_more"] is False
    assert {c["record_id"] for c in first["changes"]} | {c["record_id"] for c in second["changes"]} == {
        f"meal-{index}" for index in range(101)
    }
