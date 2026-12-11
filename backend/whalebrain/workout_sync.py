"""Apple Health workout upload/query API (#10).

The iOS HealthSync client posts Apple Watch workouts to these root-level
routes (``/v1/workouts``), while the existing openGym sync API keeps using
``/api/v1/workouts/sync``.  Both read/write the same ``workouts`` table.

Storage key: ``(wb_user_id, source, opengym_user_id, source_id)``.  For Apple
workouts the client's ``external_id`` is stored in ``source_id`` and the
authenticated WhaleBrain user id is used as ``opengym_user_id``.  Re-uploading
the same external id updates the existing row; deleting writes ``deleted_at``
and a later upload revives it.  There is no new table and no sets payload.

The public workout id is the SQLite rowid exposed as an integer.  It is stable
for the lifetime of the row and is also the pagination tie-breaker for equal
``started_epoch`` values.
"""

from __future__ import annotations

import datetime as dt
import hashlib
import sqlite3
import uuid

from fastapi import APIRouter, Depends, HTTPException, Query, Response
from pydantic import BaseModel, ConfigDict, Field

from . import db

NO_STORE = {"Cache-Control": "private, no-store"}
MAX_SOURCE_LEN = 100
MAX_EXTERNAL_ID_LEN = 300
MAX_KIND_LEN = 200


class WorkoutUploadRequest(BaseModel):
    model_config = ConfigDict(extra="forbid")

    source: str = Field(..., min_length=1, max_length=MAX_SOURCE_LEN)
    external_id: str = Field(..., min_length=1, max_length=MAX_EXTERNAL_ID_LEN)
    kind: str = Field(..., min_length=1, max_length=MAX_KIND_LEN)
    started_at: dt.datetime
    ended_at: dt.datetime


class WorkoutDeleteRequest(BaseModel):
    model_config = ConfigDict(extra="forbid")

    source: str = Field(..., min_length=1, max_length=MAX_SOURCE_LEN)
    external_id: str = Field(..., min_length=1, max_length=MAX_EXTERNAL_ID_LEN)


class WorkoutUploadResponse(BaseModel):
    id: int
    created: bool


class WorkoutDeleteResponse(BaseModel):
    deleted: bool


class WorkoutItem(BaseModel):
    id: int
    external_id: str
    source: str
    kind: str
    started_epoch: int
    ended_epoch: int
    sets: list = Field(default_factory=list)


def _normalise_time(value: dt.datetime, field: str) -> tuple[str, int]:
    if value.tzinfo is None or value.utcoffset() is None:
        raise HTTPException(400, f"{field} must include a timezone")
    utc = value.astimezone(dt.timezone.utc)
    return (
        utc.isoformat(timespec="seconds").replace("+00:00", "Z"),
        int(utc.timestamp()),
    )


def _content_hash(source: str, external_id: str, kind: str, started: str, ended: str) -> str:
    raw = "\x1f".join((source, external_id, kind, started, ended))
    return hashlib.sha256(raw.encode("utf-8")).hexdigest()


def _find_row(
    conn: sqlite3.Connection, user_id: str, source: str, external_id: str
) -> sqlite3.Row | None:
    return conn.execute(
        "SELECT rowid AS rid, id, deleted_at FROM workouts "
        "WHERE wb_user_id=? AND source=? AND opengym_user_id=? AND source_id=?",
        (user_id, source, user_id, external_id),
    ).fetchone()


def upsert_workout(
    conn: sqlite3.Connection, user_id: str, body: WorkoutUploadRequest
) -> dict:
    started_at, started_epoch = _normalise_time(body.started_at, "started_at")
    ended_at, ended_epoch = _normalise_time(body.ended_at, "ended_at")
    if ended_epoch < started_epoch:
        raise HTTPException(400, "ended_at must not be before started_at")
    now = db.utc_now_iso()
    source = body.source.strip()
    external_id = body.external_id.strip()
    kind = body.kind.strip()
    if not source or not external_id or not kind:
        raise HTTPException(400, "source, external_id and kind must not be blank")
    digest = _content_hash(source, external_id, kind, started_at, ended_at)
    date = started_at[:10]

    with db.transaction(conn):
        existing = _find_row(conn, user_id, source, external_id)
        if existing is not None:
            conn.execute(
                "UPDATE workouts SET date=?, started_at=?, ended_at=?, name=?, "
                "source_updated_at=?, content_hash=?, deleted_at=NULL, updated_at=? "
                "WHERE rowid=? AND wb_user_id=?",
                (date, started_at, ended_at, kind, now, digest, now,
                 int(existing["rid"]), user_id),
            )
            rid = int(existing["rid"])
            created = False
        else:
            seq = conn.execute(
                "SELECT COALESCE(MAX(list_seq), 0) + 1 FROM workouts WHERE wb_user_id=?",
                (user_id,),
            ).fetchone()[0]
            workout_id = "wb_" + uuid.uuid4().hex
            conn.execute(
                "INSERT INTO workouts("
                "id, wb_user_id, opengym_user_id, source, source_id, date, "
                "started_at, ended_at, name, source_updated_at, content_hash, "
                "list_seq, deleted_at, created_at, updated_at"
                ") VALUES(?,?,?,?,?,?,?,?,?,?,?,?,NULL,?,?)",
                (workout_id, user_id, user_id, source, external_id, date,
                 started_at, ended_at, kind, now, digest, int(seq), now, now),
            )
            rid = int(conn.execute("SELECT last_insert_rowid()").fetchone()[0])
            created = True
    return {"id": rid, "created": created}


def delete_workout(
    conn: sqlite3.Connection, user_id: str, body: WorkoutDeleteRequest
) -> dict:
    now = db.utc_now_iso()
    source = body.source.strip()
    external_id = body.external_id.strip()
    if not source or not external_id:
        raise HTTPException(400, "source and external_id must not be blank")
    with db.transaction(conn):
        existing = _find_row(conn, user_id, source, external_id)
        if existing is not None:
            conn.execute(
                "UPDATE workouts SET deleted_at=?, updated_at=? "
                "WHERE rowid=? AND wb_user_id=?",
                (now, now, int(existing["rid"]), user_id),
            )
            conn.execute("DELETE FROM workout_sets WHERE workout_id=?", (existing["id"],))
            conn.execute(
                "DELETE FROM workout_exercises WHERE workout_id=?", (existing["id"],)
            )
    return {"deleted": True}


def list_workouts(
    conn: sqlite3.Connection,
    user_id: str,
    limit: int,
    before_epoch: int | None,
    before_id: int | None,
) -> list[dict]:
    if (before_epoch is None) != (before_id is None):
        raise HTTPException(400, "before_epoch and before_id must be sent together")
    sql = (
        "SELECT rowid AS rid, source, source_id, name, started_at, ended_at, "
        "CAST(strftime('%s', started_at) AS INTEGER) AS started_epoch, "
        "CAST(strftime('%s', ended_at) AS INTEGER) AS ended_epoch "
        "FROM workouts "
        "WHERE wb_user_id=? AND deleted_at IS NULL AND started_at IS NOT NULL "
        "AND strftime('%s', started_at) IS NOT NULL "
    )
    params: list[object] = [user_id]
    if before_epoch is not None:
        sql += (
            "AND (CAST(strftime('%s', started_at) AS INTEGER) < ? "
            "OR (CAST(strftime('%s', started_at) AS INTEGER) = ? AND rowid < ?)) "
        )
        params.extend([before_epoch, before_epoch, before_id])
    sql += (
        "ORDER BY CAST(strftime('%s', started_at) AS INTEGER) DESC, rowid DESC "
        "LIMIT ?"
    )
    params.append(limit)
    rows = conn.execute(sql, tuple(params)).fetchall()
    return [
        {
            "id": int(row["rid"]),
            "external_id": str(row["source_id"]),
            "source": str(row["source"]),
            "kind": str(row["name"] or ""),
            "started_epoch": int(row["started_epoch"]),
            "ended_epoch": int(row["ended_epoch"] or 0),
            "sets": [],
        }
        for row in rows
    ]


def router(require_user, get_conn) -> APIRouter:
    # The iOS client calls these paths relative to the server root.
    routes = APIRouter(prefix="/v1/workouts", tags=["apple workouts"])

    @routes.post("", response_model=WorkoutUploadResponse)
    def upload(
        body: WorkoutUploadRequest,
        response: Response,
        user: sqlite3.Row = Depends(require_user),
        conn: sqlite3.Connection = Depends(get_conn),
    ):
        response.headers.update(NO_STORE)
        return upsert_workout(conn, str(user["id"]), body)

    @routes.post("/delete", response_model=WorkoutDeleteResponse)
    def delete(
        body: WorkoutDeleteRequest,
        response: Response,
        user: sqlite3.Row = Depends(require_user),
        conn: sqlite3.Connection = Depends(get_conn),
    ):
        response.headers.update(NO_STORE)
        return delete_workout(conn, str(user["id"]), body)

    @routes.get("", response_model=list[WorkoutItem])
    def query(
        response: Response,
        limit: int = Query(default=50, ge=1, le=500),
        before_epoch: int | None = Query(default=None),
        before_id: int | None = Query(default=None),
        user: sqlite3.Row = Depends(require_user),
        conn: sqlite3.Connection = Depends(get_conn),
    ):
        response.headers.update(NO_STORE)
        return list_workouts(conn, str(user["id"]), limit, before_epoch, before_id)

    return routes
