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
import gzip
import hashlib
import io
import re
import sqlite3
import zlib

from fastapi import APIRouter, Depends, HTTPException, Request, Response
from fastapi.routing import APIRoute
from starlette.concurrency import run_in_threadpool
from pydantic import BaseModel, ConfigDict, Field

from . import db

NO_STORE = {"Cache-Control": "private, no-store"}
MAX_COMPRESSED = 8 * 1024 * 1024
MAX_DECOMPRESSED = 32 * 1024 * 1024


def decompress_gzip(data: bytes) -> bytes:
    """Decompress a request body with hard input/output caps (zip-bomb safe)."""
    if len(data) > MAX_COMPRESSED:
        raise HTTPException(413, "Compressed body too large")
    try:
        with gzip.GzipFile(fileobj=io.BytesIO(data)) as stream:
            raw = stream.read(MAX_DECOMPRESSED + 1)
    except (OSError, EOFError, zlib.error):
        raise HTTPException(400, "Invalid gzip body") from None
    if len(raw) > MAX_DECOMPRESSED:
        raise HTTPException(413, "Body too large")
    return raw


class GzipRequest(Request):
    """Request whose body is transparently gzip-decoded once."""

    async def body(self) -> bytes:
        if not hasattr(self, "_decompressed_body"):
            raw = await super().body()
            encoding = self.headers.get("Content-Encoding", "identity").strip().lower()
            if encoding == "gzip":
                raw = await run_in_threadpool(decompress_gzip, raw)
            elif encoding not in ("", "identity"):
                raise HTTPException(415, "Unsupported Content-Encoding")
            self._decompressed_body = raw
        return self._decompressed_body


class GzipRoute(APIRoute):
    """Route class that wraps request handlers with GzipRequest."""

    def get_route_handler(self):
        original = super().get_route_handler()

        async def handler(request: Request):
            return await original(GzipRequest(request.scope, request.receive))

        return handler
MAX_MUTATIONS = 100
MAX_CHANGES = 100
MAX_PAYLOAD_BYTES = 4 * 1024 * 1024
MAX_KIND_LEN = 64
MAX_RECORD_ID_LEN = 256
MAX_MUTATION_ID_LEN = 128
MAX_DEVICE_ID_LEN = 128
MAX_VERIFY_RECORDS = 20000
HASH_RE = re.compile(r"[0-9a-f]{64}")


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


class VerifyRecord(BaseModel):
    model_config = ConfigDict(extra="forbid")

    record_id: str
    revision: int
    deleted: bool = False
    hash: str = ""


class VerifyKind(BaseModel):
    model_config = ConfigDict(extra="forbid")

    complete: bool = True
    records: list[VerifyRecord]


class VerifyRequest(BaseModel):
    device_id: str
    kinds: dict[str, list[str] | VerifyKind] = Field(default_factory=dict)


class VerifyRef(BaseModel):
    kind: str
    record_id: str


class VerifyContentMismatch(BaseModel):
    kind: str
    record_id: str
    server_revision: int


class VerifyStateMismatch(BaseModel):
    kind: str
    record_id: str
    server_revision: int
    server_deleted: bool


class VerifyResponse(BaseModel):
    server_missing: list[VerifyRef] = Field(default_factory=list)
    client_missing: list[VerifyRef] = Field(default_factory=list)
    content_mismatch: list[VerifyContentMismatch] = Field(default_factory=list)
    state_mismatch: list[VerifyStateMismatch] = Field(default_factory=list)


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


def _verify_entries(body: VerifyRequest) -> list[tuple[str, bool, list[tuple[str, int, bool, str | None]]]]:
    """Normalise old list format and new complete/records format.

    Old format entries have no revision/hash and keep the old semantics
    (complete=True, no state/content checks).
    """
    parsed: list[tuple[str, bool, list[tuple[str, int, bool, str | None]]]] = []
    total = 0
    for kind, bucket in body.kinds.items():
        if not kind or len(kind) > MAX_KIND_LEN:
            raise HTTPException(400, "Invalid sync kind")
        legacy = isinstance(bucket, list)
        if legacy:
            records = []
            for record_id in bucket:
                if not record_id or len(record_id) > MAX_RECORD_ID_LEN:
                    raise HTTPException(400, "Invalid sync record_id")
                records.append((record_id, 0, False, None))
            complete = True
        else:
            complete = bucket.complete
            records = []
            for record in bucket.records:
                if not record.record_id or len(record.record_id) > MAX_RECORD_ID_LEN:
                    raise HTTPException(400, "Invalid sync record_id")
                if isinstance(record.revision, bool) or record.revision < 0:
                    raise HTTPException(400, "Invalid sync revision")
                if record.deleted:
                    if record.hash != "":
                        raise HTTPException(400, "Deleted record hash must be empty")
                elif not HASH_RE.fullmatch(record.hash):
                    raise HTTPException(400, "Invalid record hash")
                records.append((record.record_id, int(record.revision), bool(record.deleted), record.hash))
        total += len(records)
        if total > MAX_VERIFY_RECORDS:
            raise HTTPException(400, "Too many verify records")
        parsed.append((kind, complete, records))
    return parsed


def verify(conn: sqlite3.Connection, user_id: str, body: VerifyRequest) -> dict:
    """Compare client record state/hash against the server, per kind.

    Old ``{kind: [record_id]}`` requests keep the original missing-id
    semantics. New ``{kind: {complete, records}}`` requests also compare
    revision/deleted state and, for live records, the SHA-256 of the raw
    payload bytes. ``complete=false`` is a shard: only listed records are
    checked and server-only records are not reported as client_missing.
    """
    if not body.device_id or len(body.device_id) > MAX_DEVICE_ID_LEN:
        raise HTTPException(400, "Invalid sync device_id")
    parsed = _verify_entries(body)
    server_missing: list[dict] = []
    client_missing: list[dict] = []
    content_mismatch: list[dict] = []
    state_mismatch: list[dict] = []
    for kind, complete, records in parsed:
        server = {
            str(row["record_id"]): row
            for row in conn.execute(
                "SELECT record_id, revision, deleted, payload FROM app_sync_records "
                "WHERE user_id=? AND kind=?",
                (user_id, kind),
            ).fetchall()
        }
        client_ids = {record_id for record_id, _, _, _ in records}
        for record_id, revision, deleted, digest in records:
            row = server.get(record_id)
            if row is None:
                server_missing.append({"kind": kind, "record_id": record_id})
                continue
            if digest is None:  # legacy request: ids only
                continue
            server_deleted = bool(row["deleted"])
            server_revision = int(row["revision"])
            if revision != server_revision or deleted != server_deleted:
                state_mismatch.append({
                    "kind": kind, "record_id": record_id,
                    "server_revision": server_revision,
                    "server_deleted": server_deleted,
                })
            if not deleted and not server_deleted:
                live_hash = hashlib.sha256(
                    bytes(row["payload"]) if row["payload"] is not None else b""
                ).hexdigest()
                if digest != live_hash:
                    content_mismatch.append({
                        "kind": kind, "record_id": record_id,
                        "server_revision": server_revision,
                    })
        if complete:
            for record_id in sorted(set(server) - client_ids):
                client_missing.append({"kind": kind, "record_id": record_id})
    return {
        "server_missing": server_missing,
        "client_missing": client_missing,
        "content_mismatch": content_mismatch,
        "state_mismatch": state_mismatch,
    }


def router(require_user, get_conn) -> APIRouter:
    routes = APIRouter(
        prefix="/api/v1/app-sync", tags=["app sync"], route_class=GzipRoute
    )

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
