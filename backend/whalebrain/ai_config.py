"""Atomic background AI config update: Key + provider config in one call.

Replaces the two separate uploads the app used to make (PUT
/api/v1/ai-keys/background for the Key, PUT /api/v1/digest-settings for the
provider/base_url/model). Two requests could land half-way: a new Key with
the old provider address. This endpoint stores both in a single
transaction, bound to one config version, so they succeed or fail
together. A stale version is a no-op returning the current state.
"""

from __future__ import annotations

import sqlite3

from fastapi import APIRouter, Depends, HTTPException, Response
from pydantic import BaseModel, Field

from . import ai_keys, db, digests


class AtomicConfigUpdate(BaseModel):
    key: str = Field(max_length=8192)
    version: int
    fingerprint: str
    provider: str | None = None
    base_url: str | None = None
    model: str | None = None


class AtomicConfigStatus(BaseModel):
    has_key: bool
    fingerprint: str | None = None
    version: int = 0
    stored_at: str | None = None
    provider: str
    base_url: str
    model: str
    config_version: int


def _combined_status(conn: sqlite3.Connection, user_id: str, key_info: dict) -> dict:
    settings = digests.effective_settings(conn, user_id)
    return {
        "has_key": key_info["has_key"],
        "fingerprint": key_info.get("fingerprint"),
        "version": key_info.get("version", 0),
        "stored_at": key_info.get("stored_at"),
        "provider": settings["provider"],
        "base_url": settings["base_url"],
        "model": settings["model"],
        "config_version": settings.get("config_version", 0),
    }


def atomic_update(
    conn: sqlite3.Connection, user_id: str, body: AtomicConfigUpdate, master_key: bytes
) -> dict:
    """Store a background Key and its provider config atomically.

    Validates everything before writing; then one transaction stores the
    key and the settings with the same version. If the version is stale
    (a key with this version or newer is already stored) nothing is
    written and the current state is returned.
    """
    # Validate the merged provider config first: provider/base_url/model
    # from the request override the stored ones; hour/timezone/enabled
    # stay as they are (this endpoint does not own scheduling).
    # When a new provider is given without base_url/model, leave them
    # empty so _validate_settings autofills them from the new provider's
    # preset (same as PUT /digest-settings); otherwise the old provider's
    # address would survive under the new provider's name.
    existing = digests.effective_settings(conn, user_id)
    merged = digests.DigestSettingsIn(
        provider=body.provider if body.provider is not None else existing["provider"],
        base_url=body.base_url if body.base_url is not None else (
            None if body.provider is not None else existing["base_url"]
        ),
        model=body.model if body.model is not None else (
            None if body.provider is not None else existing["model"]
        ),
        hour=existing["hour"],
        timezone=existing["timezone"],
        enabled=existing["enabled"],
    )
    values = digests._validate_settings(merged)
    with db.transaction(conn):
        key_info = ai_keys._store_key_in_txn(
            conn, user_id, ai_keys.SCOPE_BACKGROUND,
            body.key, body.version, body.fingerprint, master_key,
        )
        if key_info["version"] != body.version:
            # Stale upload: the key store wrote nothing; leave settings alone.
            return _combined_status(conn, user_id, key_info)
        settings = digests._save_settings_in_txn(
            conn, user_id, values, config_version=body.version
        )
        return {
            "has_key": True,
            "fingerprint": key_info["fingerprint"],
            "version": key_info["version"],
            "stored_at": key_info["stored_at"],
            "provider": settings["provider"],
            "base_url": settings["base_url"],
            "model": settings["model"],
            "config_version": settings.get("config_version", 0),
        }


def router(require_user, get_conn) -> APIRouter:
    routes = APIRouter(prefix="/api/v1/ai-keys", tags=["ai keys"])

    @routes.put("/background/config", response_model=AtomicConfigStatus)
    def put_background_config(
        body: AtomicConfigUpdate,
        response: Response,
        user: sqlite3.Row = Depends(require_user),
        conn: sqlite3.Connection = Depends(get_conn),
    ):
        response.headers.update(ai_keys.NO_STORE)
        try:
            master_key = ai_keys.load_master_key()
        except RuntimeError:
            raise HTTPException(503, "AI key storage is not configured") from None
        return AtomicConfigStatus(
            **atomic_update(conn, str(user["id"]), body, master_key)
        )

    return routes
