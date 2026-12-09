import hashlib
import os
from datetime import datetime
from zoneinfo import ZoneInfo

import pytest

from .conftest import TOKEN_A, TOKEN_B, auth
from whalebrain import ai_keys, db, digests

SETTINGS = "/api/v1/digest-settings"
LATEST = "/api/v1/daily-digests/latest"
GENERATE = "/api/v1/daily-digests/generate"


@pytest.fixture(autouse=True)
def _master_key(monkeypatch, tmp_path):
    key_file = tmp_path / "ai_master.key"
    key_file.write_bytes(os.urandom(32))
    monkeypatch.setenv("AI_MASTER_KEY_FILE", str(key_file))


def _store_key(env, key="sk-digest-test", user_id=None):
    conn = db.connect(env.db_path)
    try:
        ai_keys.ensure_schema(conn)
        fingerprint = hashlib.sha256(key.encode()).hexdigest()
        ai_keys._store_key(
            conn, user_id or env.wb_a, ai_keys.SCOPE_BACKGROUND, key, 1, fingerprint,
            ai_keys.load_master_key(),
        )
    finally:
        conn.close()


def _settings(client, **overrides):
    body = {
        "provider": "deepseek",
        "base_url": "https://api.deepseek.com/v1",
        "model": "deepseek-chat",
        "hour": 6,
        "timezone": "Asia/Shanghai",
        "enabled": True,
    }
    body.update(overrides)
    return client.put(SETTINGS, headers=auth(TOKEN_A), json=body)


def test_providers_defaults_and_settings_validation(client):
    providers = client.get(SETTINGS + "/providers")
    assert providers.status_code == 200
    ids = {item["id"] for item in providers.json()}
    assert {"openai", "deepseek", "moonshot", "siliconflow", "custom"} <= ids

    defaults = client.get(SETTINGS, headers=auth(TOKEN_A))
    assert defaults.status_code == 200
    assert defaults.json()["hour"] == 6
    assert defaults.json()["timezone"] == "Asia/Shanghai"

    assert _settings(client, hour=7).json()["hour"] == 7
    assert _settings(client, provider="unknown").status_code == 400
    assert _settings(client, hour=24).status_code == 400
    assert _settings(client, timezone="No/Such_Zone").status_code == 400
    assert _settings(client, base_url="ftp://bad").status_code == 400


def test_no_key_generate_creates_placeholder(client):
    r = client.post(GENERATE, headers=auth(TOKEN_A))
    assert r.status_code == 200
    body = r.json()
    assert body["status"] == "no_key"
    assert body["content"] == "未配置后台 Key"
    assert body["attempts"] == 0

    latest = client.get(LATEST, headers=auth(TOKEN_A)).json()
    assert latest["status"] == "no_key"
    assert latest["content"] == "未配置后台 Key"


def test_successful_generation_and_account_isolation(client, env, monkeypatch):
    _store_key(env)
    _settings(client)

    monkeypatch.setattr(
        digests, "call_provider",
        lambda values, key, context: "# 今日日报\n今天状态不错。",
    )
    r = client.post(GENERATE, headers=auth(TOKEN_A))
    assert r.status_code == 200
    body = r.json()
    assert body["status"] == "ready"
    assert "今日日报" in body["content"]
    assert body["attempts"] == 1

    latest = client.get(LATEST, headers=auth(TOKEN_A)).json()
    assert latest["status"] == "ready"
    other = client.get(LATEST, headers=auth(TOKEN_B)).json()
    assert other["status"] == "pending"
    listed = client.get("/api/v1/daily-digests", headers=auth(TOKEN_A)).json()
    assert listed[0]["status"] == "ready"


def test_retry_three_times_then_stop(env, monkeypatch):
    _store_key(env)
    monkeypatch.setattr(
        digests, "call_provider",
        lambda *args, **kwargs: (_ for _ in ()).throw(
            digests.ProviderError(500, "upstream down", True)
        ),
    )
    now = datetime(2026, 12, 8, 6, 0, tzinfo=ZoneInfo("Asia/Shanghai"))
    conn = db.connect(env.db_path)
    try:
        rows = [digests.generate_for_user(conn, env.settings, env.wb_a, now=now) for _ in range(4)]
    finally:
        conn.close()
    assert [row["attempts"] for row in rows] == [1, 2, 3, 4]
    assert all(row["status"] == "failed" for row in rows)
    assert all(row["content"] == "生成失败" for row in rows)
    assert rows[0]["next_attempt_at"]
    assert rows[-1]["next_attempt_at"] is None


def test_non_retryable_provider_error_has_no_retry(env, monkeypatch):
    _store_key(env)
    monkeypatch.setattr(
        digests, "call_provider",
        lambda *args, **kwargs: (_ for _ in ()).throw(
            digests.ProviderError(401, "invalid key", False)
        ),
    )
    now = datetime(2026, 12, 8, 6, 0, tzinfo=ZoneInfo("Asia/Shanghai"))
    conn = db.connect(env.db_path)
    try:
        row = digests.generate_for_user(conn, env.settings, env.wb_a, now=now)
    finally:
        conn.close()
    assert row["status"] == "failed"
    assert row["attempts"] == 1
    assert row["next_attempt_at"] is None


def test_schedule_waits_until_configured_hour(env):
    before = datetime(2026, 12, 8, 5, 0, tzinfo=ZoneInfo("Asia/Shanghai"))
    result = digests.run_due(env.settings, now=before)
    assert result["generated"] == 0
    conn = db.connect(env.db_path)
    try:
        assert conn.execute("SELECT count(*) FROM daily_digests").fetchone()[0] == 0
    finally:
        conn.close()

    at_six = datetime(2026, 12, 8, 6, 0, tzinfo=ZoneInfo("Asia/Shanghai"))
    result = digests.run_due(env.settings, now=at_six)
    assert result["generated"] == 2
    conn = db.connect(env.db_path)
    try:
        rows = conn.execute("SELECT status FROM daily_digests ORDER BY user_id").fetchall()
        assert [row[0] for row in rows] == ["no_key", "no_key"]
    finally:
        conn.close()


def test_digest_requires_active_user(client, env):
    conn = db.connect(env.db_path)
    try:
        conn.execute("UPDATE users SET must_change_password=1 WHERE id=?", (env.wb_a,))
    finally:
        conn.close()
    assert client.get(LATEST, headers=auth(TOKEN_A)).status_code == 403
    assert client.post(GENERATE, headers=auth(TOKEN_A)).status_code == 403


def test_run_due_skips_terminal_failure(env, monkeypatch):
    _store_key(env)
    calls = []
    def fail(*args, **kwargs):
        calls.append(1)
        raise digests.ProviderError(401, "invalid key", False)
    monkeypatch.setattr(digests, "call_provider", fail)
    now = datetime(2026, 12, 8, 6, 0, tzinfo=ZoneInfo("Asia/Shanghai"))
    conn = db.connect(env.db_path)
    try:
        digests.generate_for_user(conn, env.settings, env.wb_a, now=now)
    finally:
        conn.close()
    digests.run_due(env.settings, now=now + __import__("datetime").timedelta(minutes=5))
    assert len(calls) == 1
    conn = db.connect(env.db_path)
    try:
        row = digests.get_digest(conn, env.wb_a, "2026-12-08")
    finally:
        conn.close()
    assert row["attempts"] == 1
    assert row["status"] == "failed"


def test_provider_autofill_and_manual_override(client):
    # Provider only: server fills base_url + default model.
    r = client.put(SETTINGS, headers=auth(TOKEN_A), json={"provider": "deepseek"})
    assert r.status_code == 200
    assert r.json()["base_url"] == "https://api.deepseek.com/v1"
    assert r.json()["model"] == "deepseek-chat"

    # Provider + explicit model: base_url still auto-filled.
    r = client.put(SETTINGS, headers=auth(TOKEN_A),
                   json={"provider": "deepseek", "model": "deepseek-reasoner"})
    assert r.json()["base_url"] == "https://api.deepseek.com/v1"
    assert r.json()["model"] == "deepseek-reasoner"

    # base_url only: provider inferred from the preset.
    r = client.put(SETTINGS, headers=auth(TOKEN_A),
                   json={"base_url": "https://api.moonshot.cn/v1", "model": "moonshot-v1-32k"})
    assert r.json()["provider"] == "moonshot"
    assert r.json()["base_url"] == "https://api.moonshot.cn/v1"

    # Unknown base_url: inferred as custom.
    r = client.put(SETTINGS, headers=auth(TOKEN_A),
                   json={"base_url": "https://proxy.example/v1", "model": "my-model"})
    assert r.json()["provider"] == "custom"
    assert r.json()["model"] == "my-model"

    # Explicit manual override is preserved.
    r = client.put(SETTINGS, headers=auth(TOKEN_A), json={
        "provider": "deepseek",
        "base_url": "https://my-proxy.example/v1",
        "model": "my-deepseek-model",
    })
    assert r.json()["provider"] == "deepseek"
    assert r.json()["base_url"] == "https://my-proxy.example/v1"
    assert r.json()["model"] == "my-deepseek-model"
