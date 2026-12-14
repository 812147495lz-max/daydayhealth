from __future__ import annotations

import gzip
import json

from .conftest import TOKEN_A, auth
from .test_app_sync import b64, mutation

EXCHANGE = "/api/v1/app-sync/exchange"
VERIFY = "/api/v1/app-sync/verify"


def gzip_body(payload: dict) -> bytes:
    return gzip.compress(json.dumps(payload, ensure_ascii=False).encode(), compresslevel=3)


def post_gzip(client, path, payload, token=TOKEN_A):
    return client.post(
        path,
        content=gzip_body(payload),
        headers={
            **auth(token),
            "Content-Type": "application/json",
            "Content-Encoding": "gzip",
        },
    )


def test_gzip_exchange_matches_plain(client):
    body = {
        "schema_version": 1,
        "device_id": "gzip-device",
        "mutations": [
            mutation("g-m-1", "meal", "g-meal-1", payload=b64({"id": "g-meal-1"})),
        ],
    }
    plain = client.post(EXCHANGE, json=body, headers=auth(TOKEN_A))
    packed = post_gzip(client, EXCHANGE, body)
    assert plain.status_code == 200, plain.text
    assert packed.status_code == 200, packed.text
    assert plain.json() == packed.json()


def test_gzip_verify_matches_plain(client):
    body = {
        "device_id": "gzip-device",
        "kinds": {"meal": ["g-meal-1", "g-meal-2"]},
    }
    plain = client.post(VERIFY, json=body, headers=auth(TOKEN_A))
    packed = post_gzip(client, VERIFY, body)
    assert plain.status_code == 200, plain.text
    assert packed.status_code == 200, packed.text
    assert plain.json() == packed.json()


def test_plain_json_still_works(client):
    body = {"device_id": "plain-device", "kinds": {}}
    assert client.post(VERIFY, json=body, headers=auth(TOKEN_A)).status_code == 200


def test_bad_gzip_returns_400(client):
    r = client.post(
        VERIFY,
        content=b"not-a-gzip-stream",
        headers={**auth(TOKEN_A), "Content-Encoding": "gzip"},
    )
    assert r.status_code == 400


def test_unsupported_encoding_returns_415(client):
    r = client.post(
        VERIFY,
        content=b"{}",
        headers={**auth(TOKEN_A), "Content-Encoding": "br"},
    )
    assert r.status_code == 415


def test_decompressed_limit_returns_413(client, monkeypatch):
    from whalebrain import app_sync

    monkeypatch.setattr(app_sync, "MAX_DECOMPRESSED", 10)
    r = client.post(
        VERIFY,
        content=gzip.compress(b'{"x":"' + b"x" * 100 + b'"}'),
        headers={**auth(TOKEN_A), "Content-Encoding": "gzip"},
    )
    assert r.status_code == 413


def test_compressed_limit_returns_413(client, monkeypatch):
    from whalebrain import app_sync

    monkeypatch.setattr(app_sync, "MAX_COMPRESSED", 10)
    r = client.post(
        VERIFY,
        content=b"x" * 11,
        headers={**auth(TOKEN_A), "Content-Encoding": "gzip"},
    )
    assert r.status_code == 413
