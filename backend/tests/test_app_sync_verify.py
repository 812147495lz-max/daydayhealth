import base64
import hashlib
import json

from .conftest import TOKEN_A, TOKEN_B, auth
from .test_app_sync import b64, exchange, mutation

PATH = "/api/v1/app-sync/verify"
EXCHANGE = "/api/v1/app-sync/exchange"


def verify(client, token, kinds=None, device_id="device-1"):
    body = {"device_id": device_id, "kinds": kinds if kinds is not None else {}}
    return client.post(PATH, json=body, headers=auth(token))


def seed(client, token, records):
    """records: list of (kind, record_id, payload dict, deleted)."""
    mutations = []
    for index, (kind, record_id, payload, deleted) in enumerate(records):
        mutations.append(mutation(
            f"m-{kind}-{record_id}", kind, record_id,
            base_revision=0, deleted=deleted,
            payload=None if deleted else b64(payload),
        ))
    r = exchange(client, token, mutations)
    assert r.status_code == 200, r.text
    return r.json()


def test_requires_auth(client):
    assert client.post(PATH, json={"device_id": "d", "kinds": {}}).status_code == 401


def test_both_sides_agree(client):
    meal = {"id": "meal-1", "food": "米饭"}
    seed(client, TOKEN_A, [("meal", "meal-1", meal, False)])
    r = verify(client, TOKEN_A, {"meal": ["meal-1"]})
    assert r.status_code == 200, r.text
    assert r.json() == {"server_missing": [], "client_missing": [],
                        "content_mismatch": [], "state_mismatch": []}


def test_client_has_extra(client):
    meal = {"id": "meal-1", "food": "米饭"}
    seed(client, TOKEN_A, [("meal", "meal-1", meal, False)])
    r = verify(client, TOKEN_A, {"meal": ["meal-1", "meal-2"]})
    assert r.status_code == 200, r.text
    assert r.json() == {
        "server_missing": [{"kind": "meal", "record_id": "meal-2"}],
        "client_missing": [], "content_mismatch": [], "state_mismatch": [],
    }


def test_server_has_extra(client):
    meal = {"id": "meal-1", "food": "米饭"}
    seed(client, TOKEN_A, [
        ("meal", "meal-1", meal, False),
        ("meal", "meal-2", {**meal, "id": "meal-2"}, False),
    ])
    r = verify(client, TOKEN_A, {"meal": ["meal-1"]})
    assert r.status_code == 200, r.text
    assert r.json() == {
        "server_missing": [],
        "client_missing": [{"kind": "meal", "record_id": "meal-2"}],
        "content_mismatch": [], "state_mismatch": [],
    }


def test_deleted_records_count_as_present_on_server(client):
    meal = {"id": "meal-1", "food": "米饭"}
    seed(client, TOKEN_A, [("meal", "meal-1", meal, False)])
    # Delete it on the server (tombstone, revision 2).
    r = exchange(client, TOKEN_A, [
        mutation("m-del", "meal", "meal-1", base_revision=1, deleted=True),
    ])
    assert r.json()["outcomes"][0]["record"]["deleted"] is True
    # Client still lists it: the server has it (as a tombstone), so it is
    # not server-missing; the client must not re-upload it.
    r = verify(client, TOKEN_A, {"meal": ["meal-1"]})
    assert r.json() == {"server_missing": [], "client_missing": [],
                        "content_mismatch": [], "state_mismatch": []}
    # Client does not list it: the tombstone is client-missing, so the
    # client pulls the deletion instead of resurrecting the record.
    r = verify(client, TOKEN_A, {"meal": []})
    assert r.json() == {
        "server_missing": [],
        "client_missing": [{"kind": "meal", "record_id": "meal-1"}],
        "content_mismatch": [], "state_mismatch": [],
    }


def test_empty_kinds_verifies_nothing(client):
    meal = {"id": "meal-1", "food": "米饭"}
    seed(client, TOKEN_A, [("meal", "meal-1", meal, False)])
    # Kinds the client omits are not verified.
    r = verify(client, TOKEN_A, {})
    assert r.json() == {"server_missing": [], "client_missing": [],
                        "content_mismatch": [], "state_mismatch": []}
    r = verify(client, TOKEN_A, {"topic": []})
    assert r.json() == {"server_missing": [], "client_missing": [],
                        "content_mismatch": [], "state_mismatch": []}


def test_account_isolation(client):
    meal = {"id": "meal-1", "food": "米饭"}
    seed(client, TOKEN_A, [("meal", "meal-1", meal, False)])
    # Another account's server has nothing: everything the client lists
    # is server-missing, nothing is client-missing.
    r = verify(client, TOKEN_B, {"meal": ["meal-1"]})
    assert r.json() == {
        "server_missing": [{"kind": "meal", "record_id": "meal-1"}],
        "client_missing": [], "content_mismatch": [], "state_mismatch": [],
    }


def test_rejects_too_many_total_records(client):
    ids = [f"meal-{i}" for i in range(20001)]
    assert verify(client, TOKEN_A, {"meal": ids}).status_code == 400
    assert verify(client, TOKEN_A, {"meal": ids[:20000]}).status_code == 200


def test_rejects_bad_requests(client):
    assert verify(client, TOKEN_A, {"meal": ["meal-1"]}, device_id="").status_code == 400
    assert verify(client, TOKEN_A, {"": ["meal-1"]}).status_code == 400
    assert verify(client, TOKEN_A, {"meal": [""]}).status_code == 400
    assert client.post(PATH, json={"kinds": {}}, headers=auth(TOKEN_A)).status_code == 422
    assert client.post(PATH, json={"device_id": "d", "kinds": {"meal": "meal-1"}},
                       headers=auth(TOKEN_A)).status_code == 422


def verify_new(client, token, kinds, device_id="device-1"):
    return client.post(PATH, json={"device_id": device_id, "kinds": kinds}, headers=auth(token))


def _hash(payload):
    return hashlib.sha256(json.dumps(payload, ensure_ascii=False).encode()).hexdigest()


def test_new_format_content_and_state_mismatch(client):
    meal = {"id": "meal-1", "food": "米饭"}
    seed(client, TOKEN_A, [("meal", "meal-1", meal, False)])
    good = {"complete": True, "records": [{
        "record_id": "meal-1", "revision": 1, "deleted": False,
        "hash": _hash(meal),
    }]}
    body = verify_new(client, TOKEN_A, {"meal": good}).json()
    assert body == {"server_missing": [], "client_missing": [],
                    "content_mismatch": [], "state_mismatch": []}

    wrong_hash = {"complete": True, "records": [{
        "record_id": "meal-1", "revision": 1, "deleted": False, "hash": "0" * 64,
    }]}
    body = verify_new(client, TOKEN_A, {"meal": wrong_hash}).json()
    assert body["content_mismatch"] == [
        {"kind": "meal", "record_id": "meal-1", "server_revision": 1}
    ]
    assert body["state_mismatch"] == []

    stale_revision = {"complete": True, "records": [{
        "record_id": "meal-1", "revision": 0, "deleted": False,
        "hash": _hash(meal),
    }]}
    body = verify_new(client, TOKEN_A, {"meal": stale_revision}).json()
    assert body["state_mismatch"] == [{
        "kind": "meal", "record_id": "meal-1",
        "server_revision": 1, "server_deleted": False,
    }]

    # Server tombstone, client still thinks it is live.
    exchange(client, TOKEN_A, [
        mutation("m-del", "meal", "meal-1", base_revision=1, deleted=True),
    ])
    client_live = {"complete": True, "records": [{
        "record_id": "meal-1", "revision": 2, "deleted": False,
        "hash": _hash(meal),
    }]}
    body = verify_new(client, TOKEN_A, {"meal": client_live}).json()
    assert body["state_mismatch"] == [{
        "kind": "meal", "record_id": "meal-1",
        "server_revision": 2, "server_deleted": True,
    }]


def test_partial_kind_does_not_report_client_missing(client):
    seed(client, TOKEN_A, [
        ("meal", "meal-1", {"id": "meal-1"}, False),
        ("meal", "meal-2", {"id": "meal-2"}, False),
    ])
    shard = {"complete": False, "records": [{
        "record_id": "meal-1", "revision": 1, "deleted": False,
        "hash": _hash({"id": "meal-1"}),
    }]}
    body = verify_new(client, TOKEN_A, {"meal": shard}).json()
    assert body["server_missing"] == []
    assert body["client_missing"] == []
    assert body["content_mismatch"] == []
    assert body["state_mismatch"] == []

    shard_extra = {"complete": False, "records": [
        {"record_id": "meal-1", "revision": 1, "deleted": False,
         "hash": _hash({"id": "meal-1"})},
        {"record_id": "meal-3", "revision": 1, "deleted": False,
         "hash": "a" * 64},
    ]}
    body = verify_new(client, TOKEN_A, {"meal": shard_extra}).json()
    assert body["server_missing"] == [{"kind": "meal", "record_id": "meal-3"}]
    assert body["client_missing"] == []


def test_new_format_hash_validation(client):
    bad_hash = {"complete": True, "records": [{
        "record_id": "meal-1", "revision": 1, "deleted": False, "hash": "short",
    }]}
    assert verify_new(client, TOKEN_A, {"meal": bad_hash}).status_code == 400
    deleted_nonempty = {"complete": True, "records": [{
        "record_id": "meal-1", "revision": 1, "deleted": True, "hash": "0" * 64,
    }]}
    assert verify_new(client, TOKEN_A, {"meal": deleted_nonempty}).status_code == 400
