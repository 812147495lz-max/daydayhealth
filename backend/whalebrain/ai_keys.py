"""Account-scoped API keys for background AI tasks (BYOK).

Design (user-confirmed 2026-12-07):
- The user enters the API key ONCE in the app. The phone keeps it in
  Keystore/Keychain for direct chat and never uploads the chat key.
- The same key may be authorized for background use. The backend stores
  only the encrypted background copy (AES-256-GCM, master key outside the DB).
- The phone is the source of truth. Key upload is a durable outbox item:
  persistent, auto-retried, server-confirmed. The user never re-enters the
  key because an upload failed.
- The backend key is never sent back down to the phone.
- No token budgets, no cost caps, no admin API fallback (V1.3).

Drop-in: copy this file to ``whalebrain/ai_keys.py``, add SCHEMA to ``db.py``
(or call ``ensure_schema`` once at startup), mount the router in ``main.py``,
add ``cryptography`` to requirements, and create the master key file.
See README.md in this package.

Requires: cryptography (AESGCM). Install before mounting the router,
otherwise the app fails to start with ModuleNotFoundError.
"""

from __future__ import annotations

import hashlib
import os
import re
import sqlite3
from datetime import datetime, timezone
from pathlib import Path

from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from fastapi import APIRouter, Depends, HTTPException, Response
from pydantic import BaseModel, Field

from . import db

SCOPE_BACKGROUND = "background"
MAX_KEY_BYTES = 8 * 1024
NO_STORE = {"Cache-Control": "private, no-store"}
FINGERPRINT_RE = re.compile(r"[0-9a-f]{64}")
DEFAULT_MASTER_KEY_FILE = "/var/lib/whalebrain/secrets/ai_master.key"

SCHEMA = """
CREATE TABLE IF NOT EXISTS user_ai_keys (
    user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    scope TEXT NOT NULL,
    ciphertext BLOB NOT NULL,
    nonce BLOB NOT NULL,
    version INTEGER NOT NULL,
    fingerprint TEXT NOT NULL,
    created_at TEXT NOT NULL,
    updated_at TEXT NOT NULL,
    PRIMARY KEY (user_id, scope)
)
"""


def ensure_schema(conn: sqlite3.Connection) -> None:
    """Create the user_ai_keys table. Call once at startup, or add SCHEMA to db.py."""
    conn.execute(SCHEMA)
    conn.commit()


def load_master_key() -> bytes:
    """Load the 32-byte AES master key from its file (outside the DB).

    Path comes from the AI_MASTER_KEY_FILE env var, else DEFAULT_MASTER_KEY_FILE.
    Raises RuntimeError if the file is missing or not 32 bytes.
    Generate once with:
        python -c "import secrets; open('/var/lib/whalebrain/secrets/ai_master.key','wb').write(secrets.token_bytes(32))"
    then chmod 0600 the file and chown it to the service user.
    """
    path = Path(os.environ.get("AI_MASTER_KEY_FILE", DEFAULT_MASTER_KEY_FILE))
    try:
        raw = path.read_bytes()
    except FileNotFoundError:
        raise RuntimeError(
            f"AI master key file not found: {path}. Generate it once and chmod 0600 it."
        ) from None
    if len(raw) != 32:
        raise RuntimeError(f"AI master key must be 32 bytes, got {len(raw)}: {path}")
    return raw


def _aad(user_id: str, scope: str) -> bytes:
    return f"{user_id}:{scope}".encode("utf-8")


def _encrypt(master_key: bytes, user_id: str, scope: str, plaintext: str) -> tuple[bytes, bytes]:
    nonce = os.urandom(12)
    ciphertext = AESGCM(master_key).encrypt(
        nonce, plaintext.encode("utf-8"), _aad(user_id, scope)
    )
    return nonce, ciphertext


def _decrypt(master_key: bytes, user_id: str, scope: str, nonce: bytes, ciphertext: bytes) -> str:
    plaintext = AESGCM(master_key).decrypt(nonce, ciphertext, _aad(user_id, scope))
    return plaintext.decode("utf-8")


def fingerprint_of(key: str) -> str:
    """SHA256 hex of the key. Safe to log and display; reveals nothing about the key."""
    return hashlib.sha256(key.encode("utf-8")).hexdigest()


def _utcnow() -> str:
    return datetime.now(timezone.utc).isoformat().replace("+00:00", "Z")


def _store_key_in_txn(
    conn: sqlite3.Connection,
    user_id: str,
    scope: str,
    key: str,
    version: int,
    fingerprint: str,
    master_key: bytes,
) -> dict:
    """Store/refresh a key inside an already-open transaction.

    Only accepts a version newer than the stored one. Returns the stored row
    info (has_key/fingerprint/version/stored_at). Raises HTTPException(400)
    on bad input. Never logs the key. Use :func:`_store_key` for the
    standalone call; the atomic Key+config endpoint calls this directly so
    the key write and the settings write commit or roll back together.
    """
    if not key or len(key.encode("utf-8")) > MAX_KEY_BYTES:
        raise HTTPException(400, "API key is empty or too long")
    if not isinstance(version, int) or isinstance(version, bool) or version < 1:
        raise HTTPException(400, "version must be a positive integer")
    if not FINGERPRINT_RE.fullmatch(fingerprint or ""):
        raise HTTPException(400, "fingerprint must be a 64-char lowercase hex SHA256")
    if fingerprint_of(key) != fingerprint:
        raise HTTPException(400, "fingerprint does not match the key")
    now = _utcnow()
    row = conn.execute(
        "SELECT version, fingerprint, updated_at AS stored_at FROM user_ai_keys "
        "WHERE user_id=? AND scope=?",
        (user_id, scope),
    ).fetchone()
    if row is not None and version <= int(row["version"]):
        # Stale or duplicate upload: do not overwrite. Return current state.
        return {
            "has_key": True,
            "fingerprint": str(row["fingerprint"]),
            "version": int(row["version"]),
            "stored_at": str(row["stored_at"]),
        }
    nonce, ciphertext = _encrypt(master_key, user_id, scope, key)
    if row is None:
        conn.execute(
            "INSERT INTO user_ai_keys(user_id, scope, ciphertext, nonce, version, fingerprint, created_at, updated_at) "
            "VALUES(?,?,?,?,?,?,?,?)",
            (user_id, scope, ciphertext, nonce, version, fingerprint, now, now),
        )
    else:
        conn.execute(
            "UPDATE user_ai_keys SET ciphertext=?, nonce=?, version=?, fingerprint=?, updated_at=? "
            "WHERE user_id=? AND scope=?",
            (ciphertext, nonce, version, fingerprint, now, user_id, scope),
        )
    return {"has_key": True, "fingerprint": fingerprint, "version": version, "stored_at": now}


def _store_key(
    conn: sqlite3.Connection,
    user_id: str,
    scope: str,
    key: str,
    version: int,
    fingerprint: str,
    master_key: bytes,
) -> dict:
    """Store/refresh a key. Only accepts a version newer than the stored one.

    Returns the stored row info (has_key/fingerprint/version/stored_at).
    Raises HTTPException(400) on bad input. Never logs the key.
    """
    with db.transaction(conn):
        return _store_key_in_txn(conn, user_id, scope, key, version, fingerprint, master_key)


def load_background_key(conn: sqlite3.Connection, user_id: str) -> str | None:
    """Load and decrypt the background key for a worker. Returns None if absent.

    Raises ValueError if decryption fails (wrong master key / tampered data).
    Never logs the key. The caller must discard the returned key after use.
    """
    row = conn.execute(
        "SELECT ciphertext, nonce FROM user_ai_keys WHERE user_id=? AND scope=?",
        (user_id, SCOPE_BACKGROUND),
    ).fetchone()
    if row is None:
        return None
    master_key = load_master_key()
    try:
        return _decrypt(
            master_key, user_id, SCOPE_BACKGROUND, bytes(row["nonce"]), bytes(row["ciphertext"])
        )
    except Exception:
        raise ValueError("background key decrypt failed") from None


class KeyUpsert(BaseModel):
    key: str = Field(max_length=8192)
    version: int
    fingerprint: str


class KeyStatus(BaseModel):
    has_key: bool
    fingerprint: str | None = None
    version: int = 0
    stored_at: str | None = None


def router(require_user, get_conn) -> APIRouter:
    routes = APIRouter(prefix="/api/v1/ai-keys", tags=["ai keys"])

    @routes.put("/background", response_model=KeyStatus)
    def put_background_key(
        body: KeyUpsert,
        response: Response,
        user: sqlite3.Row = Depends(require_user),
        conn: sqlite3.Connection = Depends(get_conn),
    ):
        response.headers.update(NO_STORE)
        try:
            master_key = load_master_key()
        except RuntimeError:
            raise HTTPException(503, "AI key storage is not configured") from None
        info = _store_key(
            conn,
            str(user["id"]),
            SCOPE_BACKGROUND,
            body.key,
            body.version,
            body.fingerprint,
            master_key,
        )
        return KeyStatus(**info)

    @routes.get("/background", response_model=KeyStatus)
    def get_background_key_status(
        response: Response,
        user: sqlite3.Row = Depends(require_user),
        conn: sqlite3.Connection = Depends(get_conn),
    ):
        response.headers.update(NO_STORE)
        row = conn.execute(
            "SELECT fingerprint, version, updated_at AS stored_at FROM user_ai_keys "
            "WHERE user_id=? AND scope=?",
            (str(user["id"]), SCOPE_BACKGROUND),
        ).fetchone()
        if row is None:
            return KeyStatus(has_key=False)
        return KeyStatus(
            has_key=True,
            fingerprint=str(row["fingerprint"]),
            version=int(row["version"]),
            stored_at=str(row["stored_at"]),
        )

    @routes.delete("/background")
    def delete_background_key(
        user: sqlite3.Row = Depends(require_user),
        conn: sqlite3.Connection = Depends(get_conn),
    ):
        with db.transaction(conn):
            conn.execute(
                "DELETE FROM user_ai_keys WHERE user_id=? AND scope=?",
                (str(user["id"]), SCOPE_BACKGROUND),
            )
        return Response(status_code=204, headers=dict(NO_STORE))

    return routes
