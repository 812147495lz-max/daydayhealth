"""Tests for the atomic Key+provider config endpoint (whalebrain/ai_config.py).

One PUT updates the background API key AND the digest provider config in a
single transaction, bound to one version. Either both land or neither does.
"""

import hashlib
import os

import pytest

from .conftest import TOKEN_A, TOKEN_B, auth
from whalebrain import db

PATH = "/api/v1/ai-keys/background/config"
KEY_PATH = "/api/v1/ai-keys/background"
SETTINGS = "/api/v1/digest-settings"
KEY1 = "sk-test-aaa-111"
KEY2 = "sk-test-bbb-222"
FP1 = hashlib.sha256(KEY1.encode()).hexdigest()
FP2 = hashlib.sha256(KEY2.encode()).hexdigest()


@pytest.fixture(autouse=True)
def _master_key(monkeypatch, tmp_path):
    key_file = tmp_path / "ai_master.key"
    key_file.write_bytes(os.urandom(32))
    monkeypatch.setenv("AI_MASTER_KEY_FILE", str(key_file))


def _put(client, key=KEY1, version=1, fingerprint=FP1, token=TOKEN_A, **extra):
    body = {"key": key, "version": version, "fingerprint": fingerprint}
    body.update(extra)
    return client.put(PATH, json=body, headers=auth(token))


def test_atomic_update_stores_key_and_settings_together(client):
    r = _put(
        client, provider="deepseek",
        base_url="https://api.deepseek.com/v1", model="deepseek-chat",
    )
    assert r.status_code == 200
    body = r.json()
    assert body["has_key"] is True
    assert body["fingerprint"] == FP1
    assert body["version"] == 1
    assert body["provider"] == "deepseek"
    assert body["base_url"] == "https://api.deepseek.com/v1"
    assert body["model"] == "deepseek-chat"
    assert body["config_version"] == 1
    assert KEY1 not in r.text

    key_status = client.get(KEY_PATH, headers=auth(TOKEN_A)).json()
    assert key_status["fingerprint"] == FP1
    assert key_status["version"] == 1
    settings = client.get(SETTINGS, headers=auth(TOKEN_A)).json()
    assert settings["provider"] == "deepseek"
    assert settings["config_version"] == 1


def test_provider_only_autofills_base_url_and_model(client):
    r = _put(client, provider="deepseek")
    assert r.status_code == 200
    assert r.json()["base_url"] == "https://api.deepseek.com/v1"
    assert r.json()["model"] == "deepseek-chat"
    assert r.json()["config_version"] == 1


def test_stale_version_changes_nothing(client):
    assert _put(client, key=KEY2, version=2, fingerprint=FP2,
                 provider="deepseek").status_code == 200
    r = _put(client, key=KEY1, version=1, fingerprint=FP1,
             provider="openai", base_url="https://api.openai.com/v1",
             model="gpt-4o")
    assert r.status_code == 200
    # Stale upload returns the current (newer) state, does not overwrite.
    assert r.json()["version"] == 2
    assert r.json()["fingerprint"] == FP2
    assert r.json()["provider"] == "deepseek"
    assert r.json()["config_version"] == 2
    assert client.get(KEY_PATH, headers=auth(TOKEN_A)).json()["fingerprint"] == FP2
    assert client.get(SETTINGS, headers=auth(TOKEN_A)).json()["provider"] == "deepseek"


def test_bad_fingerprint_leaves_settings_untouched(client):
    assert _put(client, key=KEY2, version=2, fingerprint=FP2,
                 provider="deepseek").status_code == 200
    r = _put(client, key=KEY1, version=3, fingerprint=FP2, provider="openai")
    assert r.status_code == 400
    # Atomicity: the provider config was not changed either.
    assert client.get(SETTINGS, headers=auth(TOKEN_A)).json()["provider"] == "deepseek"
    assert client.get(KEY_PATH, headers=auth(TOKEN_A)).json()["version"] == 2


def test_http_base_url_leaves_key_untouched(client):
    r = _put(client, base_url="http://api.deepseek.com/v1", model="deepseek-chat")
    assert r.status_code == 400
    # Atomicity: the key was not stored either.
    assert client.get(KEY_PATH, headers=auth(TOKEN_A)).json()["has_key"] is False
    assert client.get(SETTINGS, headers=auth(TOKEN_A)).json()["provider"] == "openai"


def test_unknown_provider_leaves_key_untouched(client):
    r = _put(client, provider="not-a-provider")
    assert r.status_code == 400
    assert client.get(KEY_PATH, headers=auth(TOKEN_A)).json()["has_key"] is False


def test_hour_and_timezone_are_preserved(client):
    client.put(SETTINGS, headers=auth(TOKEN_A), json={
        "provider": "openai", "hour": 9, "timezone": "Asia/Shanghai",
        "enabled": True,
    })
    r = _put(client, provider="deepseek")
    assert r.status_code == 200
    settings = client.get(SETTINGS, headers=auth(TOKEN_A)).json()
    assert settings["hour"] == 9
    assert settings["timezone"] == "Asia/Shanghai"
    assert settings["provider"] == "deepseek"


def test_account_isolation(client):
    assert _put(client).status_code == 200
    assert client.get(KEY_PATH, headers=auth(TOKEN_B)).json()["has_key"] is False
    assert client.get(SETTINGS, headers=auth(TOKEN_B)).json()["provider"] == "openai"


def test_unauthenticated_401(client):
    assert _put(client, token="").status_code == 401


def test_missing_master_key_returns_503(client, monkeypatch, tmp_path):
    monkeypatch.setenv("AI_MASTER_KEY_FILE", str(tmp_path / "missing.key"))
    assert _put(client).status_code == 503
    # Nothing was written.
    assert client.get(SETTINGS, headers=auth(TOKEN_A)).json()["provider"] == "openai"
