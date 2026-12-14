import hashlib
import os
from datetime import datetime, timedelta, timezone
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


# --- HTTPS-only base_url + SSRF guard ---

def test_http_base_url_is_rejected(client):
    assert _settings(client, base_url="http://api.deepseek.com/v1").status_code == 400
    assert _settings(client, provider="custom",
                      base_url="http://proxy.example/v1",
                      model="m").status_code == 400
    # https custom still works.
    assert _settings(client, provider="custom",
                      base_url="https://proxy.example/v1",
                      model="m").status_code == 200


def test_ssrf_guard_rejects_non_public_hosts():
    for url in (
        "https://127.0.0.1/v1",
        "https://10.0.0.5/v1",
        "https://192.168.1.1/v1",
        "https://172.16.0.9/v1",
        "https://169.254.169.254/latest/meta-data/",
        "https://[::1]/v1",
        "http://api.openai.com/v1",
        "https://user:pass@api.openai.com/v1",
        "https://",
    ):
        with pytest.raises(digests.ProviderError):
            digests._check_provider_url(url)


def test_ssrf_guard_allows_public_ip_literal():
    # Literal public IPs need no DNS and pass.
    digests._check_provider_url("https://8.8.8.8/v1")


def test_ssrf_guard_uses_dns_result(monkeypatch):
    real_getaddrinfo = __import__("socket").getaddrinfo

    def private_host(host, port, *args, **kwargs):
        return [(2, 1, 6, "", ("10.1.2.3", port))]

    def public_host(host, port, *args, **kwargs):
        return [(2, 1, 6, "", ("93.184.216.34", port))]

    monkeypatch.setattr("socket.getaddrinfo", private_host)
    with pytest.raises(digests.ProviderError):
        digests._check_provider_url("https://provider.example/v1")

    monkeypatch.setattr("socket.getaddrinfo", public_host)
    digests._check_provider_url("https://provider.example/v1")

    def unresolvable(host, port, *args, **kwargs):
        import socket as _socket
        raise _socket.gaierror("no such host")

    monkeypatch.setattr("socket.getaddrinfo", unresolvable)
    with pytest.raises(digests.ProviderError) as excinfo:
        digests._check_provider_url("https://missing.example/v1")
    assert excinfo.value.retryable is True
    monkeypatch.setattr("socket.getaddrinfo", real_getaddrinfo)


def test_redirects_are_refused():
    handler = digests._NoRedirectHandler()
    with pytest.raises(digests.ProviderError):
        handler.redirect_request(None, None, 302, "Found", {}, "https://evil.example/")


# --- Atomic digest task claim ---

def _insert_digest(env, user_id, digest_date, status, updated_at, attempts=0):
    conn = db.connect(env.db_path)
    try:
        conn.execute(
            "INSERT INTO daily_digests(user_id, digest_date, status, content, error,"
            " attempts, next_attempt_at, provider, model, created_at, updated_at,"
            " generated_at) VALUES(?,?,?,?,?,?,?,?,?,?,?,?)",
            (user_id, digest_date, status, None, None, attempts, None,
             "openai", "gpt-4o-mini", updated_at, updated_at, None),
        )
    finally:
        conn.close()


def test_claim_first_wins_and_stale_is_reclaimable(env):
    from datetime import timedelta
    now = datetime(2026, 12, 8, 6, 0, tzinfo=ZoneInfo("Asia/Shanghai"))
    conn = db.connect(env.db_path)
    try:
        assert digests.claim_digest(conn, env.wb_a, "2026-12-08", "owner-1", now)
        # Second claim while the first is fresh: refused.
        assert not digests.claim_digest(conn, env.wb_a, "2026-12-08", "owner-2", now)
        # Ready + no force: refused. Ready + force: allowed.
        conn.execute(
            "UPDATE daily_digests SET status='ready', claimed_by=NULL, claimed_at=NULL,"
            " updated_at=? WHERE user_id=? AND digest_date=?",
            (digests._iso(now), env.wb_a, "2026-12-08"),
        )
        assert not digests.claim_digest(conn, env.wb_a, "2026-12-08", "owner-3", now)
        assert digests.claim_digest(
            conn, env.wb_a, "2026-12-08", "owner-3", now, force=True
        )
        # Stale generating: reclaimable after 15 minutes.
        stale = now - timedelta(minutes=16)
        conn.execute(
            "UPDATE daily_digests SET status='generating', updated_at=?",
            (digests._iso(stale),),
        )
        assert digests.claim_digest(conn, env.wb_a, "2026-12-08", "owner-4", now)
        # Fresh generating again: refused.
        assert not digests.claim_digest(conn, env.wb_a, "2026-12-08", "owner-5", now)
    finally:
        conn.close()


def test_concurrent_generate_calls_provider_once(env, monkeypatch):
    import threading
    import time

    _store_key(env)
    calls = []

    def slow_provider(values, key, context):
        calls.append(1)
        time.sleep(0.3)
        return "# 今日日报\n并发只调一次。"

    monkeypatch.setattr(digests, "call_provider", slow_provider)
    now = datetime(2026, 12, 8, 6, 0, tzinfo=ZoneInfo("Asia/Shanghai"))
    results = []

    def run():
        conn = db.connect(env.db_path)
        try:
            results.append(digests.generate_for_user(conn, env.settings, env.wb_a, now=now))
        finally:
            conn.close()

    first = threading.Thread(target=run)
    first.start()
    time.sleep(0.05)  # let the first thread claim, then start the second
    second = threading.Thread(target=run)
    second.start()
    first.join(timeout=10)
    second.join(timeout=10)
    assert len(calls) == 1
    assert len(results) == 2
    assert any(r["status"] == "ready" for r in results)
    conn = db.connect(env.db_path)
    try:
        row = digests.get_digest(conn, env.wb_a, "2026-12-08")
    finally:
        conn.close()
    assert row["status"] == "ready"
    assert row["attempts"] == 1
    assert "并发只调一次" in row["content"]


# --- Digest context from incremental sync (no backup bplist) ---

def _seed_sync_record(env, kind, record_id, payload, deleted=0):
    import json as _json

    conn = db.connect(env.db_path)
    try:
        with db.transaction(conn):
            conn.execute(
                "INSERT INTO app_sync_records"
                "(user_id, kind, record_id, revision, deleted, payload, device_id, updated_at) "
                "VALUES(?,?,?,?,?,?,?,?)",
                (
                    env.wb_a, kind, record_id, 1, deleted,
                    _json.dumps(payload, ensure_ascii=False).encode(),
                    "device-1", db.utc_now_iso(),
                ),
            )
    finally:
        conn.close()


def test_collect_context_uses_sync_records_not_backup(env):
    conn = db.connect(env.db_path)
    try:
        # No app_backups rows at all: context must come from sync records.
        assert digests.collect_context(conn, env.settings, env.wb_a) is not None
        context = digests.collect_context(conn, env.settings, env.wb_a)
        assert "暂无增量同步的业务数据" in context
    finally:
        conn.close()
    _seed_sync_record(env, "meal", "meal-1", {
        "id": "meal-1", "date": "2026-12-10", "food": "米饭", "calories": 500,
    })
    _seed_sync_record(env, "message", "t1:m1", {
        "topicID": "t1",
        "message": {"role": "user", "date": "2026-12-10", "content": "今天跑了5公里"},
    })
    _seed_sync_record(env, "summary", "t1:s1", {
        "topicID": "t1",
        "summary": {"id": "s1", "text": "本周坚持跑步"},
    })
    _seed_sync_record(env, "memory", "mem-1", {
        "id": "mem-1", "text": "喜欢晨跑", "day": "2026-12-09", "kind": "habit",
    })
    _seed_sync_record(env, "preference", "goal-weight", {
        "key": "wbGoalWeight", "number": 70.5,
    })
    _seed_sync_record(env, "meal", "meal-2", {
        "id": "meal-2", "date": "2026-12-10", "food": "面条", "calories": 600,
    }, deleted=1)
    conn = db.connect(env.db_path)
    try:
        context = digests.collect_context(conn, env.settings, env.wb_a)
    finally:
        conn.close()
    assert "饮食" in context and "米饭" in context
    assert "面条" not in context  # deleted record is excluded
    assert "聊天" in context and "今天跑了5公里" in context
    assert "摘要" in context and "本周坚持跑步" in context
    assert "AI 记忆" in context and "喜欢晨跑" in context
    assert "偏好 wbGoalWeight" in context


def test_generate_uses_sync_context(env, monkeypatch):
    _store_key(env)
    _seed_sync_record(env, "meal", "meal-1", {
        "id": "meal-1", "date": "2026-12-10", "food": "米饭", "calories": 500,
    })
    seen = {}

    def fake_provider(values, key, context):
        seen["context"] = context
        return "# 今日日报\n吃了米饭。"

    monkeypatch.setattr(digests, "call_provider", fake_provider)
    conn = db.connect(env.db_path)
    try:
        row = digests.generate_for_user(conn, env.settings, env.wb_a)
    finally:
        conn.close()
    assert row["status"] == "ready"
    assert "米饭" in seen["context"]
    assert "App 快照" not in seen["context"]


def test_delete_key_revokes_generation_but_keeps_provider_settings(client, env):
    from whalebrain import ai_worker

    _store_key(env)
    _settings(client, provider="deepseek", model="deepseek-chat")
    conn = db.connect(env.db_path)
    try:
        assert ai_worker.check_keys(conn)["readable"] == 1
    finally:
        conn.close()

    response = client.delete("/api/v1/ai-keys/background", headers=auth(TOKEN_A))
    assert response.status_code == 204

    conn = db.connect(env.db_path)
    try:
        assert conn.execute(
            "SELECT count(*) FROM user_ai_keys WHERE user_id=?", (env.wb_a,)
        ).fetchone()[0] == 0
        assert ai_worker.check_keys(conn)["configured"] == 0
    finally:
        conn.close()

    settings = client.get(SETTINGS, headers=auth(TOKEN_A)).json()
    assert settings["provider"] == "deepseek"
    assert settings["model"] == "deepseek-chat"

    generated = client.post(GENERATE, headers=auth(TOKEN_A))
    assert generated.status_code == 200
    assert generated.json()["status"] == "no_key"
    assert generated.json()["content"] == "未配置后台 Key"


def test_health_summary_keeps_old_low_frequency_and_daily_sums():
    now = datetime.now(timezone.utc)
    old = now - timedelta(days=30)
    samples = [
        {"type": "BodyMass", "when": old, "value": 70.5, "unit": "kg",
         "external_id": "weight-old", "source": "archive"},
        {"type": "StepCount", "when": now - timedelta(hours=2), "value": 1000,
         "unit": "count", "external_id": "step-1", "source": "archive"},
        {"type": "StepCount", "when": now - timedelta(hours=1), "value": 2500,
         "unit": "count", "external_id": "step-2", "source": "archive"},
    ]
    summary = {item["type"]: item for item in digests._health_summary(samples)}
    assert summary["BodyMass"]["latest"] == 70.5
    assert summary["BodyMass"]["latest_at"] == old.date().isoformat()
    assert "range" not in summary["BodyMass"]
    assert summary["StepCount"]["mode"] == "daily_sum"
    assert summary["StepCount"]["daily"][-1]["sum"] == 3500


def test_health_sync_samples_are_in_digest_context(client, env):
    from whalebrain import db

    conn = db.connect(env.db_path)
    try:
        conn.execute(
            "INSERT INTO health_sync_samples(user_id, external_id, kind, observed_at, "
            "value, unit, source, deleted, deleted_at, created_at, updated_at) "
            "VALUES(?,?,?,?,?,?,?,?,?,?,?)",
            (env.wb_a, "sync-weight-1", "body_mass", "2026-12-10T06:30:00Z",
             64.2, "kg", "apple_health", 0, None, "2026-12-10T06:30:00Z",
             "2026-12-10T06:30:00Z"),
        )
        conn.commit()
        context = digests._health_parts(env.settings, env.wb_a, conn)
    finally:
        conn.close()
    import json as _json
    payload = _json.loads(context[0])
    body = {item["type"]: item for item in payload["summary"]}["BodyMass"]
    assert body["latest"] == 64.2
    assert payload["health_sync_samples"] == 1


def _archive_payload(external_id, start_ts, value, unit):
    import base64, json as _json, plistlib
    sample = {
        "$version": 100000,
        "$archiver": "NSKeyedArchiver",
        "$top": {"root": plistlib.UID(1)},
        "$objects": [
            "$null",
            {"StartTS": start_ts, "EndTS": start_ts, "Quantity": plistlib.UID(2)},
            {"ValueKey": value, "UnitKey": plistlib.UID(3)},
            {"HKUnitStringKey": plistlib.UID(4)},
            unit,
        ],
    }
    return _json.dumps({
        "id": external_id,
        "fields": {"sample": base64.b64encode(plistlib.dumps(sample, fmt=plistlib.FMT_BINARY)).decode()},
    }).encode()


def test_health_archive_low_frequency_latest_outside_window(client, env):
    import sqlite3
    archive_dir = __import__("pathlib").Path(env.settings.db_path).parent / "healthkit"
    archive_dir.mkdir(parents=True, exist_ok=True)
    conn = sqlite3.connect(archive_dir / "records.sqlite3")
    try:
        conn.execute(
            "CREATE TABLE records(owner TEXT, id TEXT, type TEXT, revision REAL, payload BLOB)"
        )
        # 2025-06-01, far outside the 7-day window.
        old_ts = 771000000.0
        conn.execute(
            "INSERT INTO records(owner,id,type,revision,payload) VALUES(?,?,?,?,?)",
            (env.wb_a, "old-weight", "HKQuantityTypeIdentifierBodyMass", 1,
             _archive_payload("old-weight", old_ts, 69.8, "kg")),
        )
        conn.commit()
    finally:
        conn.close()
    conn = db.connect(env.db_path)
    try:
        context = digests._health_parts(env.settings, env.wb_a, conn)
    finally:
        conn.close()
    payload = __import__("json").loads(context[0])
    body = {item["type"]: item for item in payload["summary"]}["BodyMass"]
    assert body["latest"] == 69.8
    assert body["latest_at"] == "2025-06-07"
