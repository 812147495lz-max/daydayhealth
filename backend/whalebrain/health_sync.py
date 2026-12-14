"""Health metric batch upload (POST /v1/health/sync/batch).

The iPhone's HealthMetricsSync client posts HealthKit samples here; the
old generic endpoint (/api/v1/health/batch) takes a different payload and
never had a receiver for this path, so weight/body-fat sync was broken.

Request  {batch_id, source, samples[], deleted_ids[]}
  sample {external_id, kind, observed_at, value, unit}
Response {inserted, updated, deleted, received}

Storage is one row per (user, external_id) in health_sync_samples (main
database, schema v7), following the app_sync_records conventions:
upsert by external_id + user, a re-upload of the same external_id counts
as updated, deleted_ids write tombstones (deleted=1). A later sample with
the same external_id revives the row.
"""

from __future__ import annotations

import datetime as dt
import sqlite3

from fastapi import APIRouter, Depends, HTTPException, Response
from pydantic import BaseModel, ConfigDict, Field

from . import db

NO_STORE = {"Cache-Control": "private, no-store"}
MAX_SAMPLES = 1000
MAX_DELETED_IDS = 1000
MAX_BATCH_ID_LEN = 128
MAX_SOURCE_LEN = 100
MAX_EXTERNAL_ID_LEN = 300
MAX_KIND_LEN = 100
MAX_UNIT_LEN = 40


class HealthSyncSample(BaseModel):
    model_config = ConfigDict(extra="forbid")

    external_id: str = Field(..., min_length=1, max_length=MAX_EXTERNAL_ID_LEN)
    kind: str = Field(..., min_length=1, max_length=MAX_KIND_LEN)
    observed_at: dt.datetime
    value: float | None = None
    unit: str = Field(..., max_length=MAX_UNIT_LEN)


class HealthSyncBatchRequest(BaseModel):
    model_config = ConfigDict(extra="forbid")

    batch_id: str = Field(..., min_length=1, max_length=MAX_BATCH_ID_LEN)
    source: str = Field(..., min_length=1, max_length=MAX_SOURCE_LEN)
    samples: list[HealthSyncSample] = Field(default_factory=list, max_length=MAX_SAMPLES)
    deleted_ids: list[str] = Field(default_factory=list, max_length=MAX_DELETED_IDS)


class HealthSyncReceipt(BaseModel):
    inserted: int
    updated: int
    deleted: int
    received: int


def _observed_key(value: dt.datetime) -> dt.datetime:
    if value.tzinfo is None:
        return value.replace(tzinfo=dt.timezone.utc)
    return value.astimezone(dt.timezone.utc)


def _receipt(row: sqlite3.Row) -> dict:
    return {
        "inserted": int(row["inserted"]),
        "updated": int(row["updated"]),
        "deleted": int(row["deleted"]),
        "received": int(row["received"]),
    }


def store_batch(
    conn: sqlite3.Connection, user_id: str, body: HealthSyncBatchRequest
) -> dict:
    now = db.utc_now_iso()
    inserted = 0
    updated = 0
    deleted = 0
    with db.transaction(conn):
        # Batch idempotency comes first: a client retry must return the
        # original receipt and must not resurrect samples deleted after the
        # original batch was processed.
        previous = conn.execute(
            "SELECT inserted, updated, deleted, received FROM health_sync_batches "
            "WHERE user_id=? AND batch_id=?",
            (user_id, body.batch_id),
        ).fetchone()
        if previous is not None:
            return _receipt(previous)

        for sample in body.samples:
            existing = conn.execute(
                "SELECT deleted, deleted_at FROM health_sync_samples "
                "WHERE user_id=? AND external_id=?",
                (user_id, sample.external_id),
            ).fetchone()
            observed = _observed_key(sample.observed_at)
            if existing is not None and int(existing["deleted"]):
                try:
                    deleted_at = dt.datetime.fromisoformat(
                        str(existing["deleted_at"]).replace("Z", "+00:00")
                    )
                    if deleted_at.tzinfo is None:
                        deleted_at = deleted_at.replace(tzinfo=dt.timezone.utc)
                except (TypeError, ValueError):
                    deleted_at = None
                if deleted_at is not None and observed <= deleted_at:
                    # A new batch carrying a stale pre-deletion sample must
                    # not resurrect the tombstone.
                    continue
            conn.execute(
                "INSERT INTO health_sync_samples"
                "(user_id, external_id, kind, observed_at, value, unit, source, "
                "deleted, deleted_at, created_at, updated_at) "
                "VALUES(?,?,?,?,?,?,?,0,NULL,?,?) "
                "ON CONFLICT(user_id, external_id) DO UPDATE SET "
                "kind=excluded.kind, observed_at=excluded.observed_at, "
                "value=excluded.value, unit=excluded.unit, source=excluded.source, "
                "deleted=0, deleted_at=NULL, updated_at=excluded.updated_at",
                (
                    user_id,
                    sample.external_id,
                    sample.kind,
                    observed.isoformat().replace("+00:00", "Z"),
                    sample.value,
                    sample.unit,
                    body.source,
                    now,
                    now,
                ),
            )
            if existing is None:
                inserted += 1
            else:
                updated += 1
        for external_id in body.deleted_ids:
            if not external_id or len(external_id) > MAX_EXTERNAL_ID_LEN:
                raise HTTPException(400, "Invalid deleted health sample id")
            conn.execute(
                "INSERT INTO health_sync_samples"
                "(user_id, external_id, kind, observed_at, value, unit, source, "
                "deleted, deleted_at, created_at, updated_at) "
                "VALUES(?,?, '', ?, NULL, '', ?, 1, ?, ?, ?) "
                "ON CONFLICT(user_id, external_id) DO UPDATE SET "
                "deleted=1, deleted_at=excluded.deleted_at, source=excluded.source, "
                "updated_at=excluded.updated_at",
                (user_id, external_id, now, body.source, now, now, now),
            )
            deleted += 1
        conn.execute(
            "INSERT INTO health_sync_batches"
            "(user_id, batch_id, source, received_at, inserted, updated, deleted, received) "
            "VALUES(?,?,?,?,?,?,?,?)",
            (
                user_id, body.batch_id, body.source, now,
                inserted, updated, deleted, len(body.samples) + len(body.deleted_ids),
            ),
        )
    return {
        "inserted": inserted,
        "updated": updated,
        "deleted": deleted,
        "received": len(body.samples) + len(body.deleted_ids),
    }


def router(require_user, get_conn) -> APIRouter:
    # The iPhone client calls this path relative to the server root
    # (no /api prefix): /v1/health/sync/batch.
    routes = APIRouter(prefix="/v1/health/sync", tags=["health sync"])

    @routes.post("/batch", response_model=HealthSyncReceipt)
    def sync_batch(
        body: HealthSyncBatchRequest,
        response: Response,
        user: sqlite3.Row = Depends(require_user),
        conn: sqlite3.Connection = Depends(get_conn),
    ):
        response.headers.update(NO_STORE)
        return store_batch(conn, str(user["id"]), body)

    return routes
