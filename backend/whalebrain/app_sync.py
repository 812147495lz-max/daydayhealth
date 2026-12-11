"""Unified business incremental sync (POST /api/v1/app-sync/exchange).

Protocol, matching the Android AccountSync client (schema_version 1):
  request  {schema_version: 1, device_id, cursor, mutations[]}
  mutation {mutation_id, kind, record_id, base_revision, deleted, payload}
  response {schema_version: 1, outcomes[], changes[], next_cursor, has_more}
  outcome  {mutation_id, status: applied|conflict, record}
  record   {kind, record_id, revision, deleted, payload, device_id}

payload is base64 on the wire (the client's record JSON) and stored as raw
bytes. Revision is per-record and server-assigned: a mutation applies only
when its base_revision is at least the record's current revision, otherwise
the server answers "conflict" with the current record and the client keeps
a local copy. Applied mutation ids are remembered, so a retried exchange
never applies twice. The cursor is the app_sync_changes seq, as a string.

Kinds are the client's record kinds (meal, topic, message, summary, memory,
digest, preference, health_window). Ordinary settings are not synced: the
client only sends its small preference allow-list, the server stores what
it is sent.
"""

from __future__ import annotations

import base64
import binascii
import sqlite3

from fastapi import APIRouter, Depends, HTTPException, Response
from pydantic import BaseModel

from . import db

NO_STORE = {"Cache-Control": "private, no-store"}
MAX_MUTATIONS = 100
MAX_CHANGES = 100
MAX_PAYLOAD_BYTES = 4 * 1024 * 1024
MAX_KIND_LEN = 64
MAX_RECORD_ID_LEN = 256
MAX_MUTATION_ID_LEN = 128
MAX_DEVICE_ID_LEN = 128
MAX_VERIFY_IDS_PER_KIND = 5000


class SyncMutation(BaseModel):
    mutation_id: str
    kind: str
    record_id: str
    base_revision: int = 0
    deleted: bool = False
    payload: str | None = None


class SyncRequest(BaseModel):
    schema_version: int
    device_id: str
    cursor: str | None = None
    mutations: list[SyncMutation] = []


class SyncRecord(BaseModel):
    kind: str
    record_id: str
    revision: int
    deleted: bool
    payload: str | None
    device_id: str


class SyncOutcome(BaseModel):
    mutation_id: str
    status: str
    record: SyncRecord


class SyncResponse(BaseModel):
    schema_version: int = 1
    outcomes: list[SyncOutcome]
    changes: list[SyncRecord]
    next_cursor: str
    has_more: bool


class VerifyRequest(BaseModel):
    device_id: str
    kinds: dict[str, list[str]] = {}


class VerifyRef(BaseModel):
    kind: str
    record_id: str


class VerifyResponse(BaseModel):
    server_missing: list[VerifyRef] = []
    client_missing: list[VerifyRef] = []


def _record_dict(row: sqlite3.Row) -> dict:
    payload = row["payload"]
    return {
        "kind": row["kind"],
        "record_id": row["record_id"],
        "revision": int(row["revision"]),
        "deleted": bool(row["deleted"]),
        "payload": (
            base64.b64encode(bytes(payload)).decode("ascii")
            if payload is not None
            else None
        ),
        "device_id": row["device_id"],
    }


def _get_record(
    conn: sqlite3.Connection, user_id: str, kind: str, record_id: str
) -> dict | None:
    row = conn.execute(
        "SELECT kind, record_id, revision, deleted, payload, device_id "
        "FROM app_sync_records WHERE user_id=? AND kind=? AND record_id=?",
        (user_id, kind, record_id),
    ).fetchone()
    return None if row is None else _record_dict(row)


def _parse_cursor(value: str | None) -> int:
    if value is None:
        return 0
    if not isinstance(value, str) or not value.isdecimal():
        raise HTTPException(400, "Invalid sync cursor")
    seq = int(value)
    if seq < 0:
        raise HTTPException(400, "Invalid sync cursor")
    return seq


def _decode_payload(mutation: SyncMutation) -> bytes | None:
    if mutation.deleted:
        if mutation.payload is not None:
            raise HTTPException(400, "Deleted mutation must not carry a payload")
        return None
    if mutation.payload is None:
        raise HTTPException(400, "Mutation payload is required")
    try:
        raw = base64.b64decode(mutation.payload, validate=True)
    except (binascii.Error, ValueError):
        raise HTTPException(400, "Mutation payload is not valid base64") from None
    if len(raw) > MAX_PAYLOAD_BYTES:
        raise HTTPException(400, "Mutation payload is too large")
    return raw


def _apply_mutation(
    conn: sqlite3.Connection,
    user_id: str,
    device_id: str,
    mutation: SyncMutation,
    raw: bytes | None,
    now: str,
) -> dict:
    previous = conn.execute(
        "SELECT status FROM app_sync_mutations WHERE user_id=? AND mutation_id=?",
        (user_id, mutation.mutation_id),
    ).fetchone()
    if previous is not None:
        # Retried exchange: the mutation already applied. Answer with the
        # current record instead of bumping the revision a second time.
        record = _get_record(conn, user_id, mutation.kind, mutation.record_id)
        if record is None:  # pragma: no cover - cannot happen, record was stored
            raise HTTPException(500, "Sync record missing")
        return {
            "mutation_id": mutation.mutation_id,
            "status": previous["status"],
            "record": record,
        }
    current = conn.execute(
        "SELECT revision FROM app_sync_records "
        "WHERE user_id=? AND kind=? AND record_id=?",
        (user_id, mutation.kind, mutation.record_id),
    ).fetchone()
    if current is not None and mutation.base_revision < int(current["revision"]):
        record = _get_record(conn, user_id, mutation.kind, mutation.record_id)
        return {
            "mutation_id": mutation.mutation_id,
            "status": "conflict",
            "record": record,
        }
    revision = int(current["revision"]) + 1 if current is not None else 1
    conn.execute(
        "INSERT INTO app_sync_records"
        "(user_id, kind, record_id, revision, deleted, payload, device_id, updated_at) "
        "VALUES(?,?,?,?,?,?,?,?) "
        "ON CONFLICT(user_id, kind, record_id) DO UPDATE SET "
        "revision=excluded.revision, deleted=excluded.deleted, "
        "payload=excluded.payload, device_id=excluded.device_id, "
        "updated_at=excluded.updated_at",
        (
            user_id,
            mutation.kind,
            mutation.record_id,
            revision,
            1 if mutation.deleted else 0,
            raw,
            device_id,
            now,
        ),
    )
    conn.execute(
        "INSERT INTO app_sync_changes(user_id, kind, record_id, revision, changed_at) "
        "VALUES(?,?,?,?,?)",
        (user_id, mutation.kind, mutation.record_id, revision, now),
    )
    conn.execute(
        "INSERT INTO app_sync_mutations"
        "(user_id, mutation_id, kind, record_id, revision, status) "
        "VALUES(?,?,?,?,?,?)",
        (user_id, mutation.mutation_id, mutation.kind, mutation.record_id, revision, "applied"),
    )
    record = _get_record(conn, user_id, mutation.kind, mutation.record_id)
    return {"mutation_id": mutation.mutation_id, "status": "applied", "record": record}


def _changes_since(
    conn: sqlite3.Connection, user_id: str, cursor_seq: int
) -> tuple[list[dict], str, bool]:
    rows = conn.execute(
        "SELECT seq, kind, record_id FROM app_sync_changes "
        "WHERE user_id=? AND seq>? ORDER BY seq ASC LIMIT ?",
        (user_id, cursor_seq, MAX_CHANGES + 1),
    ).fetchall()
    has_more = len(rows) > MAX_CHANGES
    page = rows[:MAX_CHANGES]
    seen: set[tuple[str, str]] = set()
    changes: list[dict] = []
    for row in page:
        key = (row["kind"], row["record_id"])
        if key in seen:
            continue
        seen.add(key)
        record = _get_record(conn, user_id, row["kind"], row["record_id"])
        if record is not None:
            changes.append(record)
    next_cursor = str(page[-1]["seq"]) if page else str(cursor_seq)
    return changes, next_cursor, has_more


def exchange(conn: sqlite3.Connection, user_id: str, body: SyncRequest) -> dict:
    if body.schema_version != 1:
        raise HTTPException(400, "Unsupported sync schema_version")
    if not body.device_id or len(body.device_id) > MAX_DEVICE_ID_LEN:
        raise HTTPException(400, "Invalid sync device_id")
    cursor_seq = _parse_cursor(body.cursor)
    if len(body.mutations) > MAX_MUTATIONS:
        raise HTTPException(400, "Too many sync mutations")
    decoded: list[bytes | None] = []
    for mutation in body.mutations:
        if (
            not mutation.mutation_id
            or len(mutation.mutation_id) > MAX_MUTATION_ID_LEN
            or not mutation.kind
            or len(mutation.kind) > MAX_KIND_LEN
            or not mutation.record_id
            or len(mutation.record_id) > MAX_RECORD_ID_LEN
            or isinstance(mutation.base_revision, bool)
            or mutation.base_revision < 0
        ):
            raise HTTPException(400, "Invalid sync mutation")
        decoded.append(_decode_payload(mutation))
    now = db.utc_now_iso()
    with db.transaction(conn):
        outcomes = [
            _apply_mutation(conn, user_id, body.device_id, mutation, raw, now)
            for mutation, raw in zip(body.mutations, decoded)
        ]
        changes, next_cursor, has_more = _changes_since(conn, user_id, cursor_seq)
    return {
        "schema_version": 1,
        "outcomes": outcomes,
        "changes": changes,
        "next_cursor": next_cursor,
        "has_more": has_more,
    }


def verify(conn: sqlite3.Connection, user_id: str, body: VerifyRequest) -> dict:
    """Compare the client's record ids against the server's, per kind.

    Only kinds the client lists are compared; a kind it omits is not
    verified. Server presence counts both live and deleted (tombstone)
    records: a tombstone the client lacks is reported in client_missing
    so the client pulls the deletion instead of re-uploading the record.
    server_missing is client-has/server-lacks (client must re-upload);
    client_missing is server-has/client-lacks (client must re-pull).
    """
    if not body.device_id or len(body.device_id) > MAX_DEVICE_ID_LEN:
        raise HTTPException(400, "Invalid sync device_id")
    for kind, record_ids in body.kinds.items():
        if not kind or len(kind) > MAX_KIND_LEN:
            raise HTTPException(400, "Invalid sync kind")
        if len(record_ids) > MAX_VERIFY_IDS_PER_KIND:
            raise HTTPException(400, "Too many record ids for one kind")
        for record_id in record_ids:
            if not record_id or len(record_id) > MAX_RECORD_ID_LEN:
                raise HTTPException(400, "Invalid sync record_id")
    server_missing: list[dict] = []
    client_missing: list[dict] = []
    for kind, record_ids in body.kinds.items():
        client_ids = set(record_ids)
        server_ids = {
            row["record_id"]
            for row in conn.execute(
                "SELECT record_id FROM app_sync_records WHERE user_id=? AND kind=?",
                (user_id, kind),
            ).fetchall()
        }
        for record_id in sorted(client_ids - server_ids):
            server_missing.append({"kind": kind, "record_id": record_id})
        for record_id in sorted(server_ids - client_ids):
            client_missing.append({"kind": kind, "record_id": record_id})
    return {"server_missing": server_missing, "client_missing": client_missing}


def router(require_user, get_conn) -> APIRouter:
    routes = APIRouter(prefix="/api/v1/app-sync", tags=["app sync"])

    @routes.post("/exchange", response_model=SyncResponse)
    def exchange_endpoint(
        body: SyncRequest,
        response: Response,
        user: sqlite3.Row = Depends(require_user),
        conn: sqlite3.Connection = Depends(get_conn),
    ):
        response.headers.update(NO_STORE)
        return exchange(conn, str(user["id"]), body)

    @routes.post("/verify", response_model=VerifyResponse)
    def verify_endpoint(
        body: VerifyRequest,
        response: Response,
        user: sqlite3.Row = Depends(require_user),
        conn: sqlite3.Connection = Depends(get_conn),
    ):
        response.headers.update(NO_STORE)
        return verify(conn, str(user["id"]), body)

    return routes
