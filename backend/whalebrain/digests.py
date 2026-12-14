"""Daily AI digest: configuration, context collection, provider call, storage."""

from __future__ import annotations

import base64
import ipaddress
import json
import logging
import os
import plistlib
import re
import socket
import sqlite3
import urllib.error
import urllib.parse
import urllib.request
import uuid
from datetime import datetime, timedelta, timezone
from pathlib import Path
from typing import Any
from zoneinfo import ZoneInfo

from fastapi import APIRouter, Depends, HTTPException, Query, Request, Response
from pydantic import BaseModel
from starlette.concurrency import run_in_threadpool

from . import ai_keys, db

logger = logging.getLogger("whalebrain.digests")

DEFAULT_PROVIDER = "openai"
DEFAULT_BASE_URL = "https://api.openai.com/v1"
DEFAULT_MODEL = "gpt-4o-mini"
DEFAULT_HOUR = 6
DEFAULT_TIMEZONE = "Asia/Shanghai"
MAX_ATTEMPTS = max(1, int(os.environ.get("AI_DIGEST_MAX_ATTEMPTS", "4")))
# A 'generating' row older than this may be reclaimed: its owner is gone.
STALE_GENERATING = timedelta(minutes=15)
MAX_CONTEXT_CHARS = max(4000, int(os.environ.get("AI_DIGEST_MAX_CONTEXT_CHARS", "120000")))
PROVIDER_TIMEOUT = float(os.environ.get("AI_DIGEST_TIMEOUT_SECONDS", "120"))
MAX_TOKENS = max(128, int(os.environ.get("AI_DIGEST_MAX_TOKENS", "1200")))

# Explicit health aggregation rules (#28). Unknown types fall back to latest.
CUMULATIVE_HEALTH = {
    "StepCount", "DistanceWalkingRunning", "DistanceCycling", "FlightsClimbed",
    "ActiveEnergyBurned", "BasalEnergyBurned", "AppleExerciseTime",
    "AppleStandTime", "TimeInDaylight",
}
INSTANT_HEALTH = {
    "BodyMass", "BodyFatPercentage", "BodyMassIndex", "HeartRate",
    "RestingHeartRate", "WalkingHeartRateAverage", "HeartRateVariabilitySDNN",
    "OxygenSaturation", "RespiratoryRate", "BloodPressureSystolic",
    "BloodPressureDiastolic", "BloodGlucose", "BodyTemperature",
    "AppleSleepingWristTemperature",
}
SLEEP_HEALTH = {"SleepAnalysis"}
HEALTH_ALIASES = {
    "bodymass": "BodyMass", "bodyfat": "BodyFatPercentage",
    "bodyfatpercentage": "BodyFatPercentage", "bmi": "BodyMassIndex",
    "heartrate": "HeartRate", "restingheartrate": "RestingHeartRate",
    "hrv": "HeartRateVariabilitySDNN",
    "heartratevariabilitysdnn": "HeartRateVariabilitySDNN",
    "oxygensaturation": "OxygenSaturation", "bloodoxygen": "OxygenSaturation",
    "bloodpressuresystolic": "BloodPressureSystolic",
    "bloodpressurediastolic": "BloodPressureDiastolic",
    "bloodglucose": "BloodGlucose", "bodytemperature": "BodyTemperature",
    "stepcount": "StepCount", "steps": "StepCount",
    "distancewalkingrunning": "DistanceWalkingRunning",
    "activeenergyburned": "ActiveEnergyBurned",
    "basalenergyburned": "BasalEnergyBurned",
    "appleexercisetime": "AppleExerciseTime", "sleepanalysis": "SleepAnalysis",
    "sleep": "SleepAnalysis",
}

PROVIDERS: dict[str, dict[str, Any]] = {
    "openai": {
        "name": "OpenAI",
        "base_url": "https://api.openai.com/v1",
        "model": "gpt-4o-mini",
        "models": ["gpt-4o-mini", "gpt-4o", "gpt-4.1-mini", "gpt-4.1"],
        "notes": "官方 OpenAI；也可用兼容代理改 base_url。",
    },
    "deepseek": {
        "name": "DeepSeek",
        "base_url": "https://api.deepseek.com/v1",
        "model": "deepseek-chat",
        "models": ["deepseek-chat", "deepseek-reasoner"],
        "notes": "DeepSeek 官方 OpenAI 兼容接口。",
    },
    "moonshot": {
        "name": "Moonshot / Kimi",
        "base_url": "https://api.moonshot.cn/v1",
        "model": "moonshot-v1-8k",
        "models": ["moonshot-v1-8k", "moonshot-v1-32k", "moonshot-v1-128k"],
        "notes": "月之暗面 Kimi 官方接口。",
    },
    "siliconflow": {
        "name": "SiliconFlow 硅基流动",
        "base_url": "https://api.siliconflow.cn/v1",
        "model": "Qwen/Qwen2.5-7B-Instruct",
        "models": [
            "Qwen/Qwen2.5-7B-Instruct",
            "Qwen/Qwen2.5-72B-Instruct",
            "deepseek-ai/DeepSeek-V3",
            "deepseek-ai/DeepSeek-R1",
        ],
        "notes": "聚合多家开源模型，模型名按控制台填写。",
    },
    "dashscope": {
        "name": "阿里云百炼 / Qwen",
        "base_url": "https://dashscope.aliyuncs.com/compatible-mode/v1",
        "model": "qwen-plus",
        "models": ["qwen-plus", "qwen-turbo", "qwen-max", "qwen-long"],
        "notes": "DashScope OpenAI 兼容模式。",
    },
    "zhipu": {
        "name": "智谱 GLM",
        "base_url": "https://open.bigmodel.cn/api/paas/v4",
        "model": "glm-4-flash",
        "models": ["glm-4-flash", "glm-4-air", "glm-4-plus", "glm-4-long"],
        "notes": "智谱开放平台 OpenAI 兼容接口。",
    },
    "doubao": {
        "name": "字节豆包 / 火山方舟",
        "base_url": "https://ark.cn-beijing.volces.com/api/v3",
        "model": "doubao-1-5-lite-32k-250115",
        "models": [
            "doubao-1-5-lite-32k-250115",
            "doubao-1-5-pro-32k-250115",
            "doubao-pro-32k",
        ],
        "notes": "方舟通常要填推理接入点 ID；可手动改成控制台的 model/endpoint。",
    },
    "qianfan": {
        "name": "百度千帆 / 文心",
        "base_url": "https://qianfan.baidubce.com/v2",
        "model": "ernie-4.5-8k-preview",
        "models": ["ernie-4.5-8k-preview", "ernie-4.0-8k", "ernie-speed-8k"],
        "notes": "千帆 v2 OpenAI 兼容接口；模型名以控制台为准。",
    },
    "hunyuan": {
        "name": "腾讯混元",
        "base_url": "https://api.hunyuan.cloud.tencent.com/v1",
        "model": "hunyuan-lite",
        "models": ["hunyuan-lite", "hunyuan-standard", "hunyuan-pro"],
        "notes": "混元 OpenAI 兼容接口。",
    },
    "xai": {
        "name": "xAI Grok",
        "base_url": "https://api.x.ai/v1",
        "model": "grok-3-mini",
        "models": ["grok-3-mini", "grok-3", "grok-2-latest"],
        "notes": "xAI 官方接口。",
    },
    "mistral": {
        "name": "Mistral AI",
        "base_url": "https://api.mistral.ai/v1",
        "model": "mistral-small-latest",
        "models": ["mistral-small-latest", "mistral-medium-latest", "mistral-large-latest"],
        "notes": "Mistral 官方接口。",
    },
    "groq": {
        "name": "Groq",
        "base_url": "https://api.groq.com/openai/v1",
        "model": "llama-3.3-70b-versatile",
        "models": ["llama-3.3-70b-versatile", "llama-3.1-8b-instant", "mixtral-8x7b-32768"],
        "notes": "Groq 高速推理，OpenAI 兼容。",
    },
    "openrouter": {
        "name": "OpenRouter",
        "base_url": "https://openrouter.ai/api/v1",
        "model": "openai/gpt-4o-mini",
        "models": [
            "openai/gpt-4o-mini",
            "anthropic/claude-3.5-sonnet",
            "google/gemini-2.0-flash-001",
            "deepseek/deepseek-chat",
        ],
        "notes": "一个 Key 路由多家模型；Anthropic/Claude 可走这里。",
    },
    "gemini": {
        "name": "Google Gemini",
        "base_url": "https://generativelanguage.googleapis.com/v1beta/openai",
        "model": "gemini-2.0-flash",
        "models": ["gemini-2.0-flash", "gemini-1.5-pro", "gemini-1.5-flash"],
        "notes": "Gemini OpenAI 兼容端点。",
    },
    "together": {
        "name": "Together AI",
        "base_url": "https://api.together.xyz/v1",
        "model": "meta-llama/Llama-3.3-70B-Instruct-Turbo",
        "models": ["meta-llama/Llama-3.3-70B-Instruct-Turbo", "Qwen/Qwen2.5-72B-Instruct-Turbo"],
        "notes": "Together 托管开源模型。",
    },
    "fireworks": {
        "name": "Fireworks AI",
        "base_url": "https://api.fireworks.ai/inference/v1",
        "model": "accounts/fireworks/models/llama-v3p3-70b-instruct",
        "models": ["accounts/fireworks/models/llama-v3p3-70b-instruct"],
        "notes": "Fireworks 模型路径按控制台填写。",
    },
    "perplexity": {
        "name": "Perplexity",
        "base_url": "https://api.perplexity.ai",
        "model": "sonar",
        "models": ["sonar", "sonar-pro"],
        "notes": "Perplexity Sonar，OpenAI 兼容。",
    },
    "minimax": {
        "name": "MiniMax",
        "base_url": "https://api.minimax.chat/v1",
        "model": "MiniMax-Text-01",
        "models": ["MiniMax-Text-01", "abab6.5s-chat"],
        "notes": "MiniMax 官方接口，模型名以控制台为准。",
    },
    "stepfun": {
        "name": "阶跃星辰 StepFun",
        "base_url": "https://api.stepfun.com/v1",
        "model": "step-1-8k",
        "models": ["step-1-8k", "step-1-32k", "step-2-16k"],
        "notes": "StepFun OpenAI 兼容接口。",
    },
    "spark": {
        "name": "讯飞星火",
        "base_url": "https://spark-api-open.xf-yun.com/v1",
        "model": "generalv3.5",
        "models": ["generalv3.5", "generalv3", "4.0Ultra"],
        "notes": "星火 OpenAI 兼容接口。",
    },
    "baichuan": {
        "name": "百川智能",
        "base_url": "https://api.baichuan-ai.com/v1",
        "model": "Baichuan4",
        "models": ["Baichuan4", "Baichuan3-Turbo"],
        "notes": "百川 OpenAI 兼容接口。",
    },
    "custom": {
        "name": "自定义 OpenAI 兼容接口",
        "base_url": "",
        "model": "",
        "models": [],
        "notes": "必须手动填 base_url 和 model，接口需兼容 /chat/completions。",
    },
}


class DigestSettingsIn(BaseModel):
    provider: str | None = None
    base_url: str | None = None
    model: str | None = None
    hour: int = DEFAULT_HOUR
    timezone: str = DEFAULT_TIMEZONE
    enabled: bool = True


class ProviderError(Exception):
    def __init__(self, status: int, message: str, retryable: bool):
        super().__init__(message)
        self.status = status
        self.message = message
        self.retryable = retryable


def _utcnow() -> datetime:
    return datetime.now(timezone.utc)


def _iso(value: datetime) -> str:
    return value.astimezone(timezone.utc).isoformat().replace("+00:00", "Z")


def _tz(name: str) -> ZoneInfo:
    try:
        return ZoneInfo(name)
    except Exception:
        raise HTTPException(400, "Invalid timezone") from None


def default_settings() -> dict[str, Any]:
    return {
        "provider": DEFAULT_PROVIDER,
        "base_url": DEFAULT_BASE_URL,
        "model": DEFAULT_MODEL,
        "hour": DEFAULT_HOUR,
        "timezone": DEFAULT_TIMEZONE,
        "enabled": True,
        "config_version": 0,
        "created_at": None,
        "updated_at": None,
    }


def _settings_from_row(row: sqlite3.Row) -> dict[str, Any]:
    return {
        "provider": str(row["provider"]),
        "base_url": str(row["base_url"]),
        "model": str(row["model"]),
        "hour": int(row["hour"]),
        "timezone": str(row["timezone"]),
        "enabled": bool(row["enabled"]),
        "config_version": int(row["config_version"]) if "config_version" in row.keys() else 0,
        "created_at": str(row["created_at"]),
        "updated_at": str(row["updated_at"]),
    }


def effective_settings(conn: sqlite3.Connection, user_id: str) -> dict[str, Any]:
    row = conn.execute(
        "SELECT provider, base_url, model, hour, timezone, enabled, config_version, created_at, updated_at "
        "FROM digest_settings WHERE user_id=?",
        (user_id,),
    ).fetchone()
    return _settings_from_row(row) if row else default_settings()


def _clean_base(value: str | None) -> str:
    return (value or "").strip().rstrip("/")


def _infer_provider(base_url: str) -> str:
    for key, item in PROVIDERS.items():
        if item.get("base_url") and _clean_base(item["base_url"]) == base_url:
            return key
    return "custom"


def _validate_settings(payload: DigestSettingsIn) -> dict[str, Any]:
    """Resolve provider defaults and allow explicit manual overrides.

    Frontend may send only ``provider`` (server fills base_url/model), only
    ``base_url`` (server infers provider), or any explicit combination.
    """
    raw_provider = (payload.provider or "").strip().lower()
    raw_base = _clean_base(payload.base_url)
    raw_model = (payload.model or "").strip()

    if raw_provider:
        provider = raw_provider
        if provider not in PROVIDERS:
            raise HTTPException(400, "Unknown provider")
    else:
        provider = _infer_provider(raw_base) if raw_base else DEFAULT_PROVIDER

    preset = PROVIDERS[provider]
    base_url = raw_base or _clean_base(str(preset.get("base_url") or ""))
    model = raw_model or str(preset.get("model") or "")
    # HTTPS only: a custom base_url must never carry the API key and personal
    # data in cleartext. All built-in presets are https.
    if not base_url.startswith("https://") or len(base_url) > 500:
        raise HTTPException(400, "Invalid base_url: https only")
    if not model or len(model) > 200:
        raise HTTPException(400, "Invalid model")
    if isinstance(payload.hour, bool) or not 0 <= payload.hour <= 23:
        raise HTTPException(400, "hour must be 0-23")
    _tz(payload.timezone)
    return {
        "provider": provider,
        "base_url": base_url,
        "model": model,
        "hour": int(payload.hour),
        "timezone": payload.timezone,
        "enabled": bool(payload.enabled),
    }


def _save_settings_in_txn(
    conn: sqlite3.Connection,
    user_id: str,
    values: dict[str, Any],
    config_version: int | None = None,
) -> dict[str, Any]:
    """Write digest settings inside an already-open transaction.

    ``config_version`` is only set by the atomic Key+config endpoint; a plain
    settings update leaves the stored version untouched.
    """
    now = _iso(_utcnow())
    if config_version is None:
        config_version = effective_settings(conn, user_id).get("config_version", 0)
    conn.execute(
        """INSERT INTO digest_settings(
             user_id, provider, base_url, model, hour, timezone, enabled,
             config_version, created_at, updated_at)
           VALUES(?,?,?,?,?,?,?,?,?,?)
           ON CONFLICT(user_id) DO UPDATE SET
             provider=excluded.provider,
             base_url=excluded.base_url,
             model=excluded.model,
             hour=excluded.hour,
             timezone=excluded.timezone,
             enabled=excluded.enabled,
             config_version=excluded.config_version,
             updated_at=excluded.updated_at""",
        (
            user_id,
            values["provider"],
            values["base_url"],
            values["model"],
            values["hour"],
            values["timezone"],
            1 if values["enabled"] else 0,
            int(config_version),
            now,
            now,
        ),
    )
    return effective_settings(conn, user_id)


def save_settings(conn: sqlite3.Connection, user_id: str, values: dict[str, Any]) -> dict[str, Any]:
    with db.transaction(conn):
        return _save_settings_in_txn(conn, user_id, values)


def _digest_dict(row: sqlite3.Row) -> dict[str, Any]:
    return {
        "digest_date": str(row["digest_date"]),
        "status": str(row["status"]),
        "content": row["content"],
        "error": row["error"],
        "attempts": int(row["attempts"]),
        "next_attempt_at": row["next_attempt_at"],
        "provider": row["provider"],
        "model": row["model"],
        "created_at": str(row["created_at"]),
        "updated_at": str(row["updated_at"]),
        "generated_at": row["generated_at"],
    }


def get_digest(conn: sqlite3.Connection, user_id: str, digest_date: str) -> dict[str, Any] | None:
    row = conn.execute(
        "SELECT * FROM daily_digests WHERE user_id=? AND digest_date=?",
        (user_id, digest_date),
    ).fetchone()
    return _digest_dict(row) if row else None


def _upsert_digest(
    conn: sqlite3.Connection,
    user_id: str,
    digest_date: str,
    *,
    status: str,
    content: str | None = None,
    error: str | None = None,
    attempts: int = 0,
    next_attempt_at: str | None = None,
    provider: str | None = None,
    model: str | None = None,
    generated_at: str | None = None,
    owner: str | None = None,
) -> dict[str, Any] | None:
    """Write a digest row.

    With ``owner`` set, only the generation that owns the claim may
    finalize: if the claim was lost to another generation the update
    affects zero rows and this returns None, so the stale result is
    discarded instead of clobbering the new owner's row.
    """
    now = _iso(_utcnow())
    with db.transaction(conn):
        if owner is not None:
            cur = conn.execute(
                """UPDATE daily_digests SET
                     status=?, content=?, error=?, attempts=?,
                     next_attempt_at=?, provider=?, model=?,
                     updated_at=?, generated_at=?,
                     claimed_by=NULL, claimed_at=NULL
                   WHERE user_id=? AND digest_date=? AND claimed_by=?""",
                (
                    status, content, error, attempts,
                    next_attempt_at, provider, model, now, generated_at,
                    user_id, digest_date, owner,
                ),
            )
            if cur.rowcount == 0:
                return None
        else:
            conn.execute(
                """INSERT INTO daily_digests(
                     user_id, digest_date, status, content, error, attempts,
                     next_attempt_at, provider, model, created_at, updated_at, generated_at)
                   VALUES(?,?,?,?,?,?,?,?,?,?,?,?)
                   ON CONFLICT(user_id, digest_date) DO UPDATE SET
                     status=excluded.status,
                     content=excluded.content,
                     error=excluded.error,
                     attempts=excluded.attempts,
                     next_attempt_at=excluded.next_attempt_at,
                     provider=excluded.provider,
                     model=excluded.model,
                     updated_at=excluded.updated_at,
                     generated_at=excluded.generated_at""",
                (
                    user_id, digest_date, status, content, error, attempts,
                    next_attempt_at, provider, model, now, now, generated_at,
                ),
            )
    return get_digest(conn, user_id, digest_date) or {}


def claim_digest(
    conn: sqlite3.Connection,
    user_id: str,
    digest_date: str,
    owner: str,
    now: datetime,
    *,
    force: bool = False,
    provider: str | None = None,
    model: str | None = None,
) -> bool:
    """Atomically claim the (user, date) digest generation.

    At most one generation runs at a time: a manual generate and the
    scheduled worker serialize on this claim instead of both calling the
    paid provider API. A stale 'generating' row (older than
    STALE_GENERATING) may be reclaimed; a fresh one blocks. 'ready' may
    only be reclaimed with force=True. Returns True when this caller owns
    the generation. The BEGIN IMMEDIATE transaction makes the check and
    the claim one atomic step across processes.
    """
    stamp = _iso(now)
    with db.transaction(conn):
        row = conn.execute(
            "SELECT status, updated_at FROM daily_digests WHERE user_id=? AND digest_date=?",
            (user_id, digest_date),
        ).fetchone()
        if row is None:
            conn.execute(
                """INSERT INTO daily_digests(
                     user_id, digest_date, status, content, error, attempts,
                     next_attempt_at, provider, model, created_at, updated_at,
                     generated_at, claimed_by, claimed_at)
                   VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?)""",
                (
                    user_id, digest_date, "generating", None, None, 0, None,
                    provider, model, stamp, stamp, None, owner, stamp,
                ),
            )
            return True
        status = str(row["status"])
        if status == "ready" and not force:
            return False
        if status == "generating":
            try:
                updated = datetime.fromisoformat(str(row["updated_at"]).replace("Z", "+00:00"))
            except ValueError:
                updated = now
            if (now - updated) < STALE_GENERATING:
                return False
        conn.execute(
            "UPDATE daily_digests SET status='generating', claimed_by=?, claimed_at=?, "
            "updated_at=? WHERE user_id=? AND digest_date=?",
            (owner, stamp, stamp, user_id, digest_date),
        )
        return True


def _local_date(values: dict[str, Any], now: datetime) -> tuple[str, datetime]:
    local = now.astimezone(_tz(values["timezone"]))
    return local.date().isoformat(), local


def _has_key(conn: sqlite3.Connection, user_id: str) -> bool:
    return conn.execute(
        "SELECT 1 FROM user_ai_keys WHERE user_id=? AND scope=?",
        (user_id, ai_keys.SCOPE_BACKGROUND),
    ).fetchone() is not None


def _decode(value: Any, limit: int = 20000) -> str | None:
    if isinstance(value, str):
        return value[:limit]
    if not isinstance(value, (bytes, bytearray)):
        return None
    for encoding in ("utf-8", "utf-16"):
        try:
            return bytes(value).decode(encoding)[:limit]
        except UnicodeDecodeError:
            continue
    return None


def _decode_json(value: Any) -> Any:
    text = _decode(value)
    if text is None:
        return None
    try:
        return json.loads(text)
    except (ValueError, RecursionError):
        return None


def _compact(value: Any, limit: int) -> str:
    try:
        text = json.dumps(value, ensure_ascii=False, separators=(",", ":"))
    except (TypeError, ValueError):
        text = str(value)
    return text[:limit]


def _sync_parts(conn: sqlite3.Connection, user_id: str, budget: int) -> list[str]:
    """Digest context from the incremental-sync store, not the backup bplist.

    Reads the structured app-sync records (meals, chat messages, summaries,
    long-term memories, synced preferences, past digest reports). Each kind
    is capped like the old backup reader was (last 40 meals/messages/
    memories, last 10 summaries, last 3 reports).
    """
    kinds = ("meal", "message", "summary", "memory", "preference", "digest")
    by_kind: dict[str, list[dict]] = {}
    for kind in kinds:
        rows = conn.execute(
            "SELECT payload FROM app_sync_records "
            "WHERE user_id=? AND deleted=0 AND kind=? "
            "ORDER BY updated_at DESC, rowid DESC LIMIT 50",
            (user_id, kind),
        ).fetchall()
        decoded = []
        for row in rows:
            item = _decode_json(row["payload"])
            if isinstance(item, dict):
                decoded.append(item)
        decoded.reverse()  # Newest-first query result back to chronological.
        by_kind[kind] = decoded
    if not any(by_kind.values()):
        return ["暂无增量同步的业务数据。"]
    parts: list[str] = []
    used = 0

    def add(label: str, text: str | None, limit: int = 12000) -> None:
        nonlocal used
        if not text or used >= budget:
            return
        text = text[: min(limit, budget - used)]
        parts.append(f"{label}:\n{text}")
        used += len(label) + len(text) + 2

    meals = by_kind["meal"][-40:]
    if meals:
        slim = [
            {key: meal.get(key) for key in ("date", "food", "calories", "occasion") if key in meal}
            for meal in meals
        ]
        add("饮食", _compact(slim, 12000))
    lines = []
    for item in by_kind["message"][-40:]:
        message = item.get("message") if isinstance(item.get("message"), dict) else item
        if isinstance(message, dict):
            lines.append({
                key: message.get(key)
                for key in ("role", "date", "content")
                if key in message
            })
    if lines:
        add("聊天", _compact(lines, 12000))
    for item in by_kind["summary"][-10:]:
        summary = item.get("summary") if isinstance(item.get("summary"), dict) else item
        add("摘要", _compact(summary, 4000))
    memories = by_kind["memory"][-40:]
    if memories:
        slim = [
            {key: memory.get(key) for key in ("id", "topicID", "text", "day", "kind", "sensitive", "sources") if key in memory}
            for memory in memories
        ]
        add("AI 记忆", _compact(slim, 12000))
    for pref in by_kind["preference"]:
        key = pref.get("key")
        if isinstance(key, str):
            add(f"偏好 {key}", _compact(pref, 2000))
    for report in by_kind["digest"][-3:]:
        content = report.get("content")
        if isinstance(content, str) and content:
            add(f"历史日报 {report.get('date', '')}", content[:1200])
    return parts or ["增量同步没有可读的业务数据。"]


def _workout_parts(conn: sqlite3.Connection, user_id: str) -> list[str]:
    rows = conn.execute(
        "SELECT date, started_at, ended_at, name, source FROM workouts "
        "WHERE wb_user_id=? AND deleted_at IS NULL "
        "ORDER BY coalesce(date, started_at) DESC LIMIT 60",
        (user_id,),
    ).fetchall()
    if not rows:
        return ["无训练记录。"]
    return [_compact([dict(row) for row in rows], 16000)]


def _canonical_health_type(raw: Any) -> str:
    text = str(raw or "")
    for prefix in ("HKQuantityTypeIdentifier", "HKCategoryTypeIdentifier"):
        if text.startswith(prefix):
            text = text[len(prefix):]
    key = re.sub(r"[^a-z0-9]", "", text.lower())
    return HEALTH_ALIASES.get(key, text or "Unknown")


def _archive_time(payload: bytes) -> datetime | None:
    """Read fields.end (base64 Unix seconds) without decoding the sample bplist."""
    try:
        data = json.loads(bytes(payload))
        raw = (data.get("fields") or {}).get("end")
        if not isinstance(raw, str):
            return None
        return datetime.fromtimestamp(float(base64.b64decode(raw).decode()), timezone.utc)
    except Exception:
        return None


def _archive_sample(payload: bytes, record_type: str) -> tuple[datetime, float, str, str] | None:
    """Decode one HealthKit archive record into (time, value, unit, external_id)."""
    try:
        data = json.loads(bytes(payload))
        fields = data.get("fields") or {}
        sample = plistlib.loads(base64.b64decode(fields["sample"]))
        objects = sample.get("$objects") or []
        root = objects[1] if len(objects) > 1 and isinstance(objects[1], dict) else {}
        started = root.get("StartTS")
        if not isinstance(started, (int, float)):
            return None
        when = datetime(2001, 1, 1, tzinfo=timezone.utc) + timedelta(seconds=float(started))
        external_id = str(data.get("id") or "")
        quantity_uid = root.get("Quantity")
        if quantity_uid is not None:
            quantity = objects[quantity_uid.data] if hasattr(quantity_uid, "data") else None
            if isinstance(quantity, dict) and isinstance(quantity.get("ValueKey"), (int, float)):
                unit_uid = quantity.get("UnitKey")
                unit_obj = objects[unit_uid.data] if hasattr(unit_uid, "data") else {}
                unit_key = unit_obj.get("HKUnitStringKey") if isinstance(unit_obj, dict) else None
                unit = objects[unit_key.data] if hasattr(unit_key, "data") and unit_key.data < len(objects) else ""
                return when, float(quantity["ValueKey"]), str(unit or ""), external_id
        # Sleep stages are categories; use their start/end duration.
        if "SleepAnalysis" in str(record_type):
            ended = root.get("EndTS")
            if isinstance(ended, (int, float)):
                return when, max(0.0, (float(ended) - float(started)) / 3600.0), "h", external_id
    except Exception:
        return None
    return None


def _read_archive_health(path: Path, user_id: str) -> tuple[list[dict[str, Any]], dict[str, int]]:
    try:
        conn = sqlite3.connect(f"file:{path}?mode=ro", uri=True, timeout=5)
        conn.row_factory = sqlite3.Row
    except sqlite3.Error:
        return [], {}
    try:
        raw_counts = conn.execute(
            "SELECT type, count(*) FROM records WHERE owner=? AND payload IS NOT NULL "
            "GROUP BY type",
            (user_id,),
        ).fetchall()
        counts: dict[str, int] = {}
        for raw_type, count in raw_counts:
            canonical = _canonical_health_type(raw_type)
            counts[canonical] = counts.get(canonical, 0) + int(count)
        samples: list[dict[str, Any]] = []
        cutoff = datetime.now(timezone.utc) - timedelta(days=7)
        # One newest row per type: this is what keeps a low-frequency metric
        # (weight/blood pressure) even when its last value is months old.
        # A single grouped scan avoids one full table scan per type.
        latest_rows = conn.execute(
            "SELECT r.type, r.payload FROM records r "
            "JOIN (SELECT type, MAX(rowid) AS rid FROM records "
            "      WHERE owner=? AND payload IS NOT NULL GROUP BY type) latest "
            "ON r.rowid=latest.rid WHERE r.owner=?",
            (user_id, user_id),
        ).fetchall()
        for row in latest_rows:
            item = _archive_sample(row["payload"], row["type"])
            if item is not None:
                when, value, unit, external_id = item
                samples.append({
                    "type": _canonical_health_type(row["type"]), "when": when,
                    "value": value, "unit": unit, "external_id": external_id,
                    "source": "archive",
                })
        # A bounded global recent window supplies daily sums/ranges. Cheap
        # fields.end timestamps drop old rows before decoding the sample bplist.
        rows = conn.execute(
            "SELECT type, payload FROM records WHERE owner=? AND payload IS NOT NULL "
            "ORDER BY rowid DESC LIMIT 1500",
            (user_id,),
        ).fetchall()
        for row in rows:
            light_time = _archive_time(row["payload"])
            if light_time is not None and light_time < cutoff:
                continue
            raw_type = row["type"]
            item = _archive_sample(row["payload"], raw_type)
            if item is not None:
                when, value, unit, external_id = item
                samples.append({
                    "type": _canonical_health_type(raw_type), "when": when,
                    "value": value, "unit": unit, "external_id": external_id,
                    "source": "archive",
                })
        return samples, counts
    except sqlite3.Error:
        return [], {}
    finally:
        conn.close()


def _db_health_samples(conn: sqlite3.Connection, user_id: str) -> list[dict[str, Any]]:
    rows = conn.execute(
        "SELECT external_id, kind, observed_at, value, unit, source "
        "FROM health_sync_samples WHERE user_id=? AND deleted=0",
        (user_id,),
    ).fetchall()
    out: list[dict[str, Any]] = []
    for row in rows:
        try:
            when = datetime.fromisoformat(str(row["observed_at"]).replace("Z", "+00:00"))
            if when.tzinfo is None:
                when = when.replace(tzinfo=timezone.utc)
            else:
                when = when.astimezone(timezone.utc)
        except (TypeError, ValueError):
            continue
        value = row["value"]
        if not isinstance(value, (int, float)):
            continue
        out.append({
            "type": _canonical_health_type(row["kind"]),
            "when": when, "value": float(value), "unit": str(row["unit"] or ""),
            "external_id": str(row["external_id"] or ""),
            "source": str(row["source"] or "health_sync"),
        })
    return out


def _health_summary(samples: list[dict[str, Any]]) -> list[dict[str, Any]]:
    grouped: dict[str, list[dict[str, Any]]] = {}
    seen_external: set[str] = set()
    for sample in samples:
        external_id = sample.get("external_id") or ""
        if external_id and external_id in seen_external:
            continue
        if external_id:
            seen_external.add(external_id)
        grouped.setdefault(str(sample["type"]), []).append(sample)
    window_start = datetime.now(timezone.utc) - timedelta(days=7)
    result: list[dict[str, Any]] = []
    def priority(item: tuple[str, list[dict[str, Any]]]) -> tuple[int, int]:
        kind, rows = item
        # Always keep low-frequency latest values; cumulative types fill the
        # remaining slots by sample count.
        return (0 if kind in INSTANT_HEALTH or kind in SLEEP_HEALTH else 1, -len(rows))

    for kind, items in sorted(grouped.items(), key=priority)[:40]:
        items.sort(key=lambda item: item["when"])
        latest = items[-1]
        window = [item for item in items if item["when"] >= window_start]
        entry: dict[str, Any] = {
            "type": kind,
            "samples": len(items),
            "latest": latest["value"],
            "latest_unit": latest["unit"],
            "latest_at": latest["when"].date().isoformat(),
            "mode": "latest",
        }
        if kind in CUMULATIVE_HEALTH or kind in SLEEP_HEALTH:
            entry["mode"] = "daily_sum" if kind in CUMULATIVE_HEALTH else "sleep_sum"
            daily: dict[str, float] = {}
            for item in window:
                day = item["when"].date().isoformat()
                daily[day] = daily.get(day, 0.0) + float(item["value"])
            entry["daily"] = [
                {"date": day, "sum": round(total, 3)}
                for day, total in sorted(daily.items())[-7:]
            ]
        elif kind in INSTANT_HEALTH:
            entry["mode"] = "latest_range"
            if window:
                values = [float(item["value"]) for item in window]
                entry["range"] = {
                    "min": min(values), "max": max(values),
                    "avg": round(sum(values) / len(values), 3),
                    "count": len(values),
                }
        result.append(entry)
    return result


def _health_parts(settings: Any, user_id: str, conn: sqlite3.Connection) -> list[str]:
    path = Path(settings.db_path).parent / "healthkit" / "records.sqlite3"
    archive_samples, counts = _read_archive_health(path, user_id) if path.is_file() else ([], {})
    db_samples = _db_health_samples(conn, user_id)
    samples = archive_samples + db_samples
    if not samples and not counts:
        return ["无健康数据。"]
    summary = _health_summary(samples)
    return [_compact({
        "archive_counts": counts,
        "health_sync_samples": sum(1 for item in db_samples if item.get("source") != "archive"),
        "summary": summary,
    }, 16000)]


def collect_context(conn: sqlite3.Connection, settings: Any, user_id: str) -> str:
    parts: list[str] = []
    parts.extend(_workout_parts(conn, user_id))
    parts.extend(_health_parts(settings, user_id, conn))
    remaining = max(4000, MAX_CONTEXT_CHARS - sum(len(part) for part in parts))
    parts.extend(_sync_parts(conn, user_id, remaining))
    text = "\n\n".join(parts)
    return text[:MAX_CONTEXT_CHARS]


SYSTEM_PROMPT = (
    "你是健康管家的日报助手。只依据用户提供的 App 数据、训练、健康归档和聊天记忆写日报，"
    "不要编造缺失数据。用中文输出，分成：今日概览、训练与活动、饮食与体重、健康指标、"
    "情绪与记忆、明天建议。简洁具体，不要诊断疾病，不要给药物建议。"
)


def _provider_url(base_url: str) -> str:
    base = base_url.rstrip("/")
    if base.endswith("/chat/completions"):
        return base
    return base + "/chat/completions"


def _check_provider_url(base_url: str) -> None:
    """SSRF guard for a user-supplied AI base URL.

    Raises ProviderError when the URL is not a plain public https endpoint:
    wrong scheme, embedded credentials, or a host that resolves to a
    non-public address (loopback, private LAN, link-local incl. cloud
    metadata 169.254.169.254, reserved, multicast). DNS is resolved here,
    at call time, so a record that later flips to an internal address is
    still caught on the next call.
    """
    try:
        parsed = urllib.parse.urlparse(base_url)
    except ValueError:
        raise ProviderError(0, "invalid provider URL", False) from None
    if parsed.scheme != "https" or not parsed.hostname:
        raise ProviderError(0, "provider URL must be https with a host", False)
    if parsed.username or parsed.password:
        raise ProviderError(0, "provider URL must not contain credentials", False)
    host = parsed.hostname
    try:
        infos = socket.getaddrinfo(host, 443, proto=socket.IPPROTO_TCP)
    except socket.gaierror:
        raise ProviderError(0, f"provider host does not resolve: {host}", True) from None
    if not infos:
        raise ProviderError(0, f"provider host does not resolve: {host}", True)
    for info in infos:
        sockaddr = info[4]
        if not sockaddr:
            continue
        try:
            address = ipaddress.ip_address(sockaddr[0])
        except ValueError:
            raise ProviderError(0, f"provider host resolves oddly: {host}", False) from None
        if not address.is_global:
            raise ProviderError(
                0, f"provider host resolves to a non-public address: {host}", False
            )


class _NoRedirectHandler(urllib.request.HTTPRedirectHandler):
    """Refuse redirects: a provider must not bounce the key to another host."""

    def redirect_request(self, req, fp, code, msg, headers, newurl):  # noqa: D102
        raise ProviderError(0, f"provider redirected (HTTP {code}); refusing", False)


def _provider_opener() -> urllib.request.OpenerDirector:
    return urllib.request.build_opener(_NoRedirectHandler())


def call_provider(values: dict[str, Any], api_key: str, context: str) -> str:
    _check_provider_url(values["base_url"])
    payload = {
        "model": values["model"],
        "temperature": 0.4,
        "max_tokens": MAX_TOKENS,
        "messages": [
            {"role": "system", "content": SYSTEM_PROMPT},
            {"role": "user", "content": f"日期：{values.get('_date', '')}\n\n{context}"},
        ],
    }
    request = urllib.request.Request(
        _provider_url(values["base_url"]),
        data=json.dumps(payload, ensure_ascii=False).encode("utf-8"),
        headers={
            "Authorization": f"Bearer {api_key}",
            "Content-Type": "application/json",
        },
        method="POST",
    )
    try:
        with _provider_opener().open(request, timeout=PROVIDER_TIMEOUT) as response:
            body = response.read().decode("utf-8", "replace")
    except ProviderError:
        raise
    except urllib.error.HTTPError as exc:
        detail = exc.read().decode("utf-8", "replace")[:300]
        retryable = exc.code in (408, 429) or exc.code >= 500
        raise ProviderError(exc.code, f"HTTP {exc.code}: {detail}", retryable) from None
    except (urllib.error.URLError, TimeoutError, OSError) as exc:
        raise ProviderError(0, f"network: {exc}", True) from None
    try:
        data = json.loads(body)
        content = data["choices"][0]["message"]["content"]
    except (ValueError, KeyError, IndexError, TypeError):
        raise ProviderError(0, "provider returned an invalid response", True) from None
    if not isinstance(content, str) or not content.strip():
        raise ProviderError(0, "provider returned empty content", True)
    return content.strip()


def generate_for_user(
    conn: sqlite3.Connection,
    app_settings: Any,
    user_id: str,
    *,
    force: bool = False,
    now: datetime | None = None,
) -> dict[str, Any]:
    now = now or _utcnow()
    settings = effective_settings(conn, user_id)
    digest_date, _ = _local_date(settings, now)
    current = get_digest(conn, user_id, digest_date)
    if current and current["status"] == "ready" and not force:
        return current
    if current and current["status"] == "generating" and not force:
        return current

    # Atomic claim: if another generation (manual or scheduled) already owns
    # this (user, date), return its row instead of calling the provider twice.
    owner = uuid.uuid4().hex
    if not claim_digest(
        conn, user_id, digest_date, owner, now, force=force,
        provider=settings["provider"], model=settings["model"],
    ):
        fresh = get_digest(conn, user_id, digest_date)
        return fresh or current or {}

    def _finalize(result: dict[str, Any] | None) -> dict[str, Any]:
        # Claim lost mid-flight (e.g. a stale reclaim took over): discard
        # this result and report the row the new owner wrote.
        return result or get_digest(conn, user_id, digest_date) or {}

    try:
        key = ai_keys.load_background_key(conn, user_id)
    except Exception:
        key = None
        decrypt_error = True
    else:
        decrypt_error = False

    if not key:
        content = "未配置后台 Key" if not decrypt_error else "生成失败"
        error = None if not decrypt_error else "后台 Key 无法解密，请重新保存"
        return _finalize(_upsert_digest(
            conn, user_id, digest_date, status="no_key" if not decrypt_error else "failed",
            content=content, error=error, attempts=0, provider=settings["provider"],
            model=settings["model"], owner=owner,
        ))

    attempts = (current["attempts"] if current else 0) + 1
    try:
        context = collect_context(conn, app_settings, user_id)
        values = dict(settings)
        values["_date"] = digest_date
        content = call_provider(values, key, context)
    except ProviderError as exc:
        next_at = None
        if exc.retryable and attempts < MAX_ATTEMPTS:
            next_at = _iso(now + timedelta(minutes=5 * attempts))
        return _finalize(_upsert_digest(
            conn, user_id, digest_date, status="failed", content="生成失败",
            error=exc.message[:500], attempts=attempts, next_attempt_at=next_at,
            provider=settings["provider"], model=settings["model"], owner=owner,
        ))
    except Exception as exc:  # noqa: BLE001
        logger.exception("digest.generate_failed user_id=%s", user_id)
        next_at = _iso(now + timedelta(minutes=5 * attempts)) if attempts < MAX_ATTEMPTS else None
        return _finalize(_upsert_digest(
            conn, user_id, digest_date, status="failed", content="生成失败",
            error=f"{type(exc).__name__}: {exc}"[:500], attempts=attempts,
            next_attempt_at=next_at, provider=settings["provider"], model=settings["model"],
            owner=owner,
        ))
    return _finalize(_upsert_digest(
        conn, user_id, digest_date, status="ready", content=content, error=None,
        attempts=attempts, provider=settings["provider"], model=settings["model"],
        generated_at=_iso(_utcnow()), owner=owner,
    ))


def run_due(app_settings: Any, now: datetime | None = None) -> dict[str, int]:
    now = now or _utcnow()
    conn = db.connect(app_settings.db_path)
    checked = generated = skipped = 0
    try:
        users = conn.execute(
            "SELECT id FROM users WHERE disabled=0 AND archived_at IS NULL"
        ).fetchall()
        for user in users:
            user_id = str(user["id"])
            settings = effective_settings(conn, user_id)
            if not settings["enabled"]:
                skipped += 1
                continue
            digest_date, local_now = _local_date(settings, now)
            if local_now.hour < settings["hour"]:
                skipped += 1
                continue
            current = get_digest(conn, user_id, digest_date)
            checked += 1
            if current:
                if current["status"] == "ready":
                    skipped += 1
                    continue
                if current["status"] == "generating":
                    try:
                        updated = datetime.fromisoformat(
                            str(current["updated_at"]).replace("Z", "+00:00")
                        )
                    except ValueError:
                        updated = now
                    if (now - updated) < timedelta(minutes=15):
                        skipped += 1
                        continue
                    generate_for_user(conn, app_settings, user_id, force=True, now=now)
                    generated += 1
                    continue
                if current["status"] == "no_key" and not _has_key(conn, user_id):
                    skipped += 1
                    continue
                if current["status"] == "failed":
                    # No next_attempt_at means terminal: non-retryable error,
                    # exhausted retries, or a key that cannot be decrypted.
                    if current["next_attempt_at"] is None:
                        skipped += 1
                        continue
                    if current["attempts"] >= MAX_ATTEMPTS:
                        skipped += 1
                        continue
                    try:
                        retry_at = datetime.fromisoformat(
                            str(current["next_attempt_at"]).replace("Z", "+00:00")
                        )
                    except ValueError:
                        retry_at = now
                    if retry_at > now:
                        skipped += 1
                        continue
            generate_for_user(conn, app_settings, user_id, now=now)
            generated += 1
    finally:
        conn.close()
    logger.info("digest.due checked=%s generated=%s skipped=%s", checked, generated, skipped)
    return {"checked": checked, "generated": generated, "skipped": skipped}


def _latest_placeholder(conn: sqlite3.Connection, user_id: str, settings: dict[str, Any], now: datetime) -> dict[str, Any]:
    digest_date, _ = _local_date(settings, now)
    return {
        "digest_date": digest_date,
        "status": "pending",
        "content": None,
        "error": None,
        "attempts": 0,
        "next_attempt_at": None,
        "provider": settings["provider"],
        "model": settings["model"],
        "created_at": None,
        "updated_at": None,
        "generated_at": None,
    }


def router(require_user, get_conn) -> APIRouter:
    routes = APIRouter(prefix="/api/v1", tags=["daily digest"])

    @routes.get("/digest-settings/providers")
    def providers(response: Response):
        response.headers.update({"Cache-Control": "private, no-store"})
        return [
            {
                "id": key,
                "name": value["name"],
                "base_url": value["base_url"],
                "model": value["model"],
                "default_model": value["model"],
                "models": value.get("models") or ([value["model"]] if value["model"] else []),
                "notes": value.get("notes", ""),
                "openai_compatible": True,
            }
            for key, value in PROVIDERS.items()
        ]

    @routes.get("/digest-settings")
    def get_settings(response: Response, user=Depends(require_user), conn=Depends(get_conn)):
        response.headers.update({"Cache-Control": "private, no-store"})
        return effective_settings(conn, str(user["id"]))

    @routes.put("/digest-settings")
    def put_settings(
        payload: DigestSettingsIn,
        response: Response,
        user=Depends(require_user),
        conn=Depends(get_conn),
    ):
        values = _validate_settings(payload)
        response.headers.update({"Cache-Control": "private, no-store"})
        return save_settings(conn, str(user["id"]), values)

    @routes.get("/daily-digests/latest")
    def latest_digest(response: Response, user=Depends(require_user), conn=Depends(get_conn)):
        response.headers.update({"Cache-Control": "private, no-store"})
        settings = effective_settings(conn, str(user["id"]))
        digest_date, _ = _local_date(settings, _utcnow())
        row = get_digest(conn, str(user["id"]), digest_date)
        return row or _latest_placeholder(conn, str(user["id"]), settings, _utcnow())

    @routes.get("/daily-digests")
    def list_digests(
        response: Response,
        limit: int = Query(default=30, ge=1, le=100),
        user=Depends(require_user),
        conn=Depends(get_conn),
    ):
        response.headers.update({"Cache-Control": "private, no-store"})
        rows = conn.execute(
            "SELECT * FROM daily_digests WHERE user_id=? ORDER BY digest_date DESC LIMIT ?",
            (str(user["id"]), limit),
        ).fetchall()
        return [_digest_dict(row) for row in rows]

    @routes.get("/daily-digests/{digest_date}")
    def get_one(
        digest_date: str,
        response: Response,
        user=Depends(require_user),
        conn=Depends(get_conn),
    ):
        try:
            datetime.strptime(digest_date, "%Y-%m-%d")
        except ValueError:
            raise HTTPException(400, "Invalid date") from None
        row = get_digest(conn, str(user["id"]), digest_date)
        if row is None:
            raise HTTPException(404, "Digest not found")
        response.headers.update({"Cache-Control": "private, no-store"})
        return row

    @routes.post("/daily-digests/generate")
    async def generate_now(
        request: Request,
        response: Response,
        force: bool = Query(default=False),
        user=Depends(require_user),
        conn=Depends(get_conn),
    ):
        response.headers.update({"Cache-Control": "private, no-store"})
        return await run_in_threadpool(
            generate_for_user, conn, request.app.state.settings, str(user["id"]),
            force=force,
        )

    return routes
