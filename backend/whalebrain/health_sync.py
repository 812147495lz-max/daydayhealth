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

    batch_id: str = Field(..., max_length=MAX_BATCH_ID_LEN)
    source: str = Field(..., max_length=MAX_SOURCE_LEN)
    samples: list[HealthSyncSample] = Field(default_factory=list, max_length=MAX_SAMPLES)
    deleted_ids: list[str] = Field(default_factory=list, max_length=MAX_DELETED_IDS)


class HealthSyncReceipt(BaseModel):
    inserted: int
    updated: int
    deleted: int
    received: int


def store_batch(
    conn: sqlite3.Connection, user_id: str, body: HealthSyncBatchRequest
) -> dict:
    now = db.utc_now_iso()
    inserted = 0
    updated = 0
    deleted = 0
    with db.transaction(conn):
        for sample in body.samples:
            existing = conn.execute(
                "SELECT 1 FROM health_sync_samples WHERE user_id=? AND external_id=?",
                (user_id, sample.external_id),
            ).fetchone()
            conn.execute(
                "INSERT INTO health_sync_samples"
                "(user_id, external_id, kind, observed_at, value, unit, deleted, "
                "created_at, updated_at) VALUES(?,?,?,?,?,?,?,?,?) "
                "ON CONFLICT(user_id, external_id) DO UPDATE SET "
                "kind=excluded.kind, observed_at=excluded.observed_at, "
                "value=excluded.value, unit=excluded.unit, deleted=0, "
                "updated_at=excluded.updated_at",
                (
                    user_id,
                    sample.external_id,
                    sample.kind,
                    sample.observed_at.isoformat(),
                    sample.value,
                    sample.unit,
                    0,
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
                "(user_id, external_id, kind, observed_at, value, unit, deleted, "
                "created_at, updated_at) VALUES(?,?, '', ?, NULL, '', 1, ?, ?) "
                "ON CONFLICT(user_id, external_id) DO UPDATE SET deleted=1, "
                "updated_at=excluded.updated_at",
                (user_id, external_id, now, now, now),
            )
            deleted += 1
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
