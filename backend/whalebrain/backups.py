"""Immutable, account-scoped snapshots of the companion app's local data."""

from __future__ import annotations

import fcntl
import hashlib
import json
import os
import plistlib
import zlib
import re
import shutil
import sqlite3
import time
import uuid
from contextlib import contextmanager
from datetime import datetime, timedelta, timezone
from pathlib import Path
from typing import Iterator

from fastapi import APIRouter, Depends, HTTPException, Request, Response
from pydantic import BaseModel
from starlette.concurrency import run_in_threadpool

from . import db

MAX_BYTES = 64 * 1024 * 1024
ACCOUNT_BYTES = 1024 * 1024 * 1024
CHUNK_BYTES = 1024 * 1024
UPLOAD_TTL_SECONDS = 24 * 60 * 60
NO_STORE = {"Cache-Control": "private, no-store"}
DIGEST = re.compile(r"[0-9a-f]{64}")
UPLOAD_ID = re.compile(r"[0-9a-f]{32}")


class BackupInfo(BaseModel):
    id: str
    created_at: str
    bytes: int


class UploadStart(BaseModel):
    upload_id: str


class ChunkReceipt(BaseModel):
    index: int
    received: int


class UploadProgress(BaseModel):
    received: list[int]


def _save(conn: sqlite3.Connection, user_id: str, payload: bytes) -> BackupInfo:
    digest = hashlib.sha256(payload).hexdigest()
    with db.transaction(conn):
        previous = conn.execute(
            "SELECT id, created_at, size AS bytes FROM app_backups WHERE user_id=? AND id=?",
            (user_id, digest),
        ).fetchone()
        if previous is not None:
            return BackupInfo(**dict(previous))
        used = conn.execute(
            "SELECT coalesce(sum(size), 0) FROM app_backups WHERE user_id=?", (user_id,)
        ).fetchone()[0]
        if used + len(payload) > ACCOUNT_BYTES:
            raise HTTPException(507, "Backup storage is full")
        created = db.utc_now_iso()
        conn.execute(
            "INSERT INTO app_backups(user_id,id,created_at,size,payload) VALUES(?,?,?,?,?)",
            (user_id, digest, created, len(payload), payload),
        )
    return BackupInfo(id=digest, created_at=created, bytes=len(payload))


def _uploads_root(request: Request) -> Path:
    """Sibling of the SQLite file, on the same persistent runtime volume."""
    return Path(request.app.state.settings.db_path).parent / "app-backup-uploads"


def _cleanup_stale(root: Path) -> None:
    if not root.is_dir():
        return
    cutoff = time.time() - UPLOAD_TTL_SECONDS
    for item in root.iterdir():
        try:
            if item.is_dir() and item.stat().st_mtime < cutoff:
                shutil.rmtree(item, ignore_errors=True)
        except OSError:
            pass


def _upload_dir(root: Path, upload_id: str) -> Path:
    if not UPLOAD_ID.fullmatch(upload_id):
        raise HTTPException(404, "Upload not found")
    return root / upload_id


def _meta_path(directory: Path) -> Path:
    return directory / "meta.json"


def _chunk_path(directory: Path, index: int) -> Path:
    return directory / f"chunk_{index:06d}"


def _read_meta(directory: Path) -> dict | None:
    try:
        data = json.loads(_meta_path(directory).read_text(encoding="utf-8"))
    except (FileNotFoundError, json.JSONDecodeError, OSError):
        return None
    return data if isinstance(data, dict) else None


def _write_meta(directory: Path, meta: dict) -> None:
    temp = directory / "meta.tmp"
    fd = os.open(temp, os.O_CREAT | os.O_TRUNC | os.O_WRONLY, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as handle:
        json.dump(meta, handle, separators=(",", ":"))
        handle.flush()
        os.fsync(handle.fileno())
    temp.replace(_meta_path(directory))


@contextmanager
def _locked(directory: Path) -> Iterator[None]:
    fd = os.open(directory / "upload.lock", os.O_CREAT | os.O_RDWR, 0o600)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX)
        yield
    finally:
        fcntl.flock(fd, fcntl.LOCK_UN)
        os.close(fd)


def _load_upload(root: Path, upload_id: str, user_id: str) -> tuple[Path, dict]:
    directory = _upload_dir(root, upload_id)
    meta = _read_meta(directory)
    if meta is None or meta.get("user_id") != user_id:
        raise HTTPException(404, "Upload not found")
    total = meta.get("bytes")
    sha = meta.get("sha256")
    if not isinstance(total, int) or not isinstance(sha, str):
        raise HTTPException(404, "Upload not found")
    return directory, meta


def _chunk_count(total: int) -> int:
    return (total + CHUNK_BYTES - 1) // CHUNK_BYTES


def _parse_index(raw: str) -> int:
    if not raw.isdecimal():
        raise HTTPException(400, "Invalid chunk index")
    return int(raw)


def _parse_history_date(value):
    if isinstance(value, bool):
        return None
    if isinstance(value, (int, float)):
        return float(value)
    if isinstance(value, str):
        try:
            text = value.replace("Z", "+00:00")
            parsed = datetime.fromisoformat(text)
            if parsed.tzinfo is None:
                parsed = parsed.replace(tzinfo=timezone.utc)
            return parsed.timestamp()
        except ValueError:
            return None
    return None


def _maybe_gunzip(payload: bytes) -> bytes:
    """Accept gzipped uploads; SHA is defined over the uncompressed plist.

    Decompresses as a stream with a hard output cap: a gzip bomb (a small
    upload expanding to gigabytes) is rejected as soon as the output
    passes MAX_BYTES instead of being fully inflated into memory first.
    Trailing data after the gzip member is rejected, as is a truncated
    stream.
    """
    if len(payload) < 2 or payload[0] != 0x1F or payload[1] != 0x8B:
        return payload
    decompressor = zlib.decompressobj(wbits=31)  # gzip wrapper
    out = bytearray()
    try:
        for start in range(0, len(payload), 65536):
            chunk = payload[start : start + 65536]
            if decompressor.eof:
                raise HTTPException(
                    400, "Backup content error: gzip cannot be decompressed"
                )
            budget = MAX_BYTES + 1 - len(out)
            out.extend(decompressor.decompress(chunk, budget))
            if len(out) > MAX_BYTES:
                raise HTTPException(
                    400, "Backup content error: decompressed backup is too large"
                )
            if decompressor.unconsumed_tail:
                # Output budget hit mid-stream: the rest would only grow it.
                raise HTTPException(
                    400, "Backup content error: decompressed backup is too large"
                )
        if not decompressor.eof:
            raise HTTPException(400, "Backup content error: gzip cannot be decompressed")
        if decompressor.unused_data:
            # Trailing bytes after the gzip member.
            raise HTTPException(400, "Backup content error: gzip cannot be decompressed")
        tail = decompressor.flush()
        if tail:
            out.extend(tail)
            if len(out) > MAX_BYTES:
                raise HTTPException(
                    400, "Backup content error: decompressed backup is too large"
                )
    except HTTPException:
        raise
    except (OSError, EOFError, zlib.error):
        raise HTTPException(400, "Backup content error: gzip cannot be decompressed") from None
    return bytes(out)


def _snapshot_items(blob) -> tuple[set[str], float | None] | None:
    """Business ids and latest date inside a CacheSnapshot JSON, or None.

    Returns None when the blob is not a readable snapshot; the caller then
    cannot judge that file and skips it instead of guessing.
    """
    try:
        snapshot = json.loads(bytes(blob))
    except (TypeError, ValueError, RecursionError):
        return None
    if isinstance(snapshot, dict):
        items = snapshot.get("data")
    else:
        items = snapshot
    if not isinstance(items, list):
        return None
    ids: set[str] = set()
    dates: list[float] = []
    for item in items:
        if not isinstance(item, dict):
            continue
        if isinstance(item.get("id"), str):
            ids.add(item["id"])
        parsed = _parse_history_date(item.get("date"))
        if parsed is not None:
            dates.append(parsed)
    return ids, (max(dates) if dates else None)


def _session_topic(path: str) -> str | None:
    """Return the topic id encoded in a coach/health-memory cache path."""
    name = path.rsplit("/", 1)[-1]
    for suffix in ("-coach-history.json", "-health-memory.json"):
        if name.endswith(suffix):
            return name[: -len(suffix)] or None
    return None


def _deleted_topic_ids(archive: dict) -> set[str] | None:
    """Read the optional manifest tombstone list.

    None means an old client did not send the field; keep the old permissive
    behaviour. A present value is authoritative and must be a string list.
    """
    value = archive.get("deleted_topic_ids")
    if value is None and isinstance(archive.get("manifest"), dict):
        value = archive["manifest"].get("deleted_topic_ids")
    if value is None:
        return None
    if not isinstance(value, list) or not all(isinstance(item, str) for item in value):
        raise HTTPException(400, "Backup content error: invalid deleted_topic_ids")
    return {item for item in value if item}


def _check_incremental(conn: sqlite3.Connection, user_id: str, payload: bytes) -> None:
    """Compare against the account's previous backup before storing a new one.

    Judged by business id, not by file size or preference keys: for every
    coach-history / health-memory file present in both backups, every
    message/memory id in the old file must still be there, and its latest
    date must not move backwards. A whole session file missing from the new
    backup is allowed (the user may have deleted the session), and a
    preference key disappearing is allowed too (a setting was removed).
    Size is deliberately not compared: removing photos/cache can shrink a
    backup.
    """
    row = conn.execute(
        "SELECT payload FROM app_backups WHERE user_id=? "
        "ORDER BY created_at DESC, rowid DESC LIMIT 1",
        (user_id,),
    ).fetchone()
    if row is None:
        return
    try:
        old = plistlib.loads(bytes(row["payload"]))
        new = plistlib.loads(payload)
    except Exception:
        raise HTTPException(400, "Backup content error: backup cannot be parsed") from None
    if not isinstance(old, dict) or not isinstance(new, dict):
        raise HTTPException(400, "Backup content error: backup cannot be parsed")

    old_files = old.get("files") or {}
    new_files = new.get("files") or {}
    if not isinstance(old_files, dict) or not isinstance(new_files, dict):
        return
    deleted_topics = _deleted_topic_ids(new)
    new_topics = {
        topic
        for item in new_files
        if (topic := _session_topic(str(item))) is not None
    }
    for path, old_blob in old_files.items():
        path = str(path)
        if "-coach-history.json" not in path and "-health-memory.json" not in path:
            continue
        if path not in new_files:
            topic = _session_topic(path)
            if topic is not None and topic in new_topics:
                continue  # Same session retained under another cache path.
            if deleted_topics is None:
                continue  # Old client: retain permissive behaviour.
            if topic is not None and topic in deleted_topics:
                continue  # Explicitly deleted by the user.
            raise HTTPException(
                400,
                f"Backup content error: session disappeared without tombstone {path}",
            )
        old_items = _snapshot_items(old_blob)
        if old_items is None:
            continue
        old_ids, old_latest = old_items
        new_items = _snapshot_items(new_files[path])
        if new_items is None:
            raise HTTPException(
                400, f"Backup content error: unreadable history {path}"
            )
        new_ids, new_latest = new_items
        missing = sorted(old_ids - new_ids)[:5]
        if missing:
            raise HTTPException(
                400,
                f"Backup content error: history lost records {path}: {missing}",
            )
        if old_latest is not None and new_latest is not None and new_latest < old_latest:
            raise HTTPException(
                400,
                f"Backup content error: history lost recent content {path}",
            )
        if old_latest is not None and new_latest is None:
            raise HTTPException(
                400,
                f"Backup content error: history was cleared {path}",
            )

def _prune_backups(conn: sqlite3.Connection, user_id: str) -> None:
    """Keep 7 days fully; 7-30 days one newest per ISO week; drop older.

    The two newest snapshots are never deleted, however old they are: a
    migration always restores from the latest data, and the 30-day cleanup
    must not remove the only recent copies. The weekly rule still applies
    to the rest, seeded with the weeks the newest two already cover.
    """
    rows = conn.execute(
        "SELECT id, created_at FROM app_backups WHERE user_id=? "
        "ORDER BY created_at DESC, rowid DESC",
        (user_id,),
    ).fetchall()
    now = datetime.now(timezone.utc)
    keep: set[str] = set()
    weekly: dict[tuple[int, int], str] = {}
    for row in rows[:2]:
        keep.add(str(row["id"]))
        try:
            created = datetime.fromisoformat(str(row["created_at"]).replace("Z", "+00:00"))
        except ValueError:
            continue
        year, week, _ = created.isocalendar()
        weekly.setdefault((year, week), str(row["id"]))
    for row in rows[2:]:
        try:
            created = datetime.fromisoformat(str(row["created_at"]).replace("Z", "+00:00"))
        except ValueError:
            keep.add(str(row["id"]))
            continue
        age = now - created.astimezone(timezone.utc)
        if age <= timedelta(days=7):
            keep.add(str(row["id"]))
        elif age <= timedelta(days=30):
            year, week, _ = created.isocalendar()
            key = (year, week)
            if key not in weekly:
                weekly[key] = str(row["id"])
                keep.add(str(row["id"]))
    with db.transaction(conn):
        for row in rows:
            if str(row["id"]) not in keep:
                conn.execute(
                    "DELETE FROM app_backups WHERE user_id=? AND id=?",
                    (user_id, str(row["id"])),
                )


def _store(conn: sqlite3.Connection, user_id: str, payload: bytes) -> BackupInfo:
    payload = _maybe_gunzip(payload)
    _check_incremental(conn, user_id, payload)
    info = _save(conn, user_id, payload)
    _prune_backups(conn, user_id)
    return info


def _write_chunk(root: Path, upload_id: str, user_id: str, index: int, body: bytes) -> ChunkReceipt:
    directory, meta = _load_upload(root, upload_id, user_id)
    total = int(meta["bytes"])
    count = _chunk_count(total)
    if index < 0 or index >= count:
        raise HTTPException(400, "Chunk index out of range")
    expected = min(CHUNK_BYTES, total - index * CHUNK_BYTES)
    if not body or len(body) > CHUNK_BYTES or len(body) > expected:
        raise HTTPException(400, "Invalid chunk size")
    if index < count - 1 and len(body) != CHUNK_BYTES:
        raise HTTPException(400, "Non-final chunk must be 1 MiB")
    with _locked(directory):
        path = _chunk_path(directory, index)
        fd = os.open(path, os.O_CREAT | os.O_TRUNC | os.O_WRONLY, 0o600)
        with os.fdopen(fd, "wb") as handle:
            handle.write(body)
            handle.flush()
            os.fsync(handle.fileno())
    return ChunkReceipt(index=index, received=len(body))


def _complete_upload(conn: sqlite3.Connection, user_id: str, root: Path, upload_id: str) -> BackupInfo:
    directory, meta = _load_upload(root, upload_id, user_id)
    total = int(meta["bytes"])
    expected_sha = str(meta["sha256"])
    count = _chunk_count(total)
    with _locked(directory):
        missing = [index for index in range(count) if not _chunk_path(directory, index).is_file()]
        if missing:
            raise HTTPException(400, f"Missing chunk {missing[0]}")
        payload = bytearray()
        for index in range(count):
            payload.extend(_chunk_path(directory, index).read_bytes())
        data = bytes(payload)
        if len(data) != total:
            shutil.rmtree(directory, ignore_errors=True)
            raise HTTPException(400, "Backup size mismatch")
        try:
            plist = _maybe_gunzip(data)
        except HTTPException:
            shutil.rmtree(directory, ignore_errors=True)
            raise
        if hashlib.sha256(plist).hexdigest() != expected_sha:
            shutil.rmtree(directory, ignore_errors=True)
            raise HTTPException(400, "Backup checksum mismatch")
        try:
            info = _store(conn, user_id, plist)
        except HTTPException:
            shutil.rmtree(directory, ignore_errors=True)
            raise
        shutil.rmtree(directory, ignore_errors=True)
    return info


def router(require_user, get_conn) -> APIRouter:
    routes = APIRouter(prefix="/api/v1/app-backups", tags=["app backups"])

    @routes.get("", response_model=list[BackupInfo])
    def list_backups(
        response: Response,
        user: sqlite3.Row = Depends(require_user),
        conn: sqlite3.Connection = Depends(get_conn),
    ):
        response.headers.update(NO_STORE)
        return [
            BackupInfo(**dict(row))
            for row in conn.execute(
                "SELECT id, created_at, size AS bytes FROM app_backups WHERE user_id=? "
                "ORDER BY created_at DESC, rowid DESC",
                (user["id"],),
            )
        ]

    @routes.post(
        "",
        response_model=BackupInfo,
        openapi_extra={"requestBody": {"required": True, "content": {
            "application/octet-stream": {"schema": {"type": "string", "format": "binary"}}
        }}},
    )
    async def upload(
        request: Request,
        response: Response,
        user: sqlite3.Row = Depends(require_user),
        conn: sqlite3.Connection = Depends(get_conn),
    ):
        if request.headers.get("content-type") != "application/octet-stream":
            raise HTTPException(415, "Expected a binary app backup")
        length = request.headers.get("content-length", "")
        if length.isdecimal() and int(length) > MAX_BYTES:
            raise HTTPException(413, "Backup exceeds size limit")
        payload = bytearray()
        async for chunk in request.stream():
            if len(payload) + len(chunk) > MAX_BYTES:
                raise HTTPException(413, "Backup exceeds size limit")
            payload.extend(chunk)
        if not payload:
            raise HTTPException(400, "Empty backup")
        response.headers.update(NO_STORE)
        return await run_in_threadpool(_store, conn, user["id"], bytes(payload))

    @routes.post(
        "/uploads",
        response_model=UploadStart,
        openapi_extra={"requestBody": {"required": True, "content": {
            "application/json": {"schema": {
                "type": "object",
                "required": ["bytes", "sha256"],
                "properties": {
                    "bytes": {"type": "integer", "minimum": 1, "maximum": MAX_BYTES},
                    "sha256": {"type": "string", "pattern": "^[0-9a-f]{64}$"},
                },
            }}
        }}},
    )
    async def create_upload(
        request: Request,
        response: Response,
        user: sqlite3.Row = Depends(require_user),
    ):
        try:
            body = await request.json()
        except Exception:
            raise HTTPException(400, "Invalid upload metadata") from None
        if not isinstance(body, dict):
            raise HTTPException(400, "Invalid upload metadata")
        total = body.get("bytes")
        sha = body.get("sha256")
        if isinstance(total, bool) or not isinstance(total, int) or total <= 0 or total > MAX_BYTES:
            raise HTTPException(400, "Invalid upload size")
        if not isinstance(sha, str) or not DIGEST.fullmatch(sha):
            raise HTTPException(400, "Invalid upload sha256")
        root = _uploads_root(request)
        root.mkdir(parents=True, exist_ok=True, mode=0o700)
        _cleanup_stale(root)
        upload_id = uuid.uuid4().hex
        directory = root / upload_id
        directory.mkdir(parents=True, exist_ok=False, mode=0o700)
        _write_meta(directory, {
            "user_id": str(user["id"]),
            "bytes": total,
            "sha256": sha,
            "created_at": db.utc_now_iso(),
        })
        response.headers.update(NO_STORE)
        return UploadStart(upload_id=upload_id)

    @routes.put("/uploads/{upload_id}/chunks/{index}", response_model=ChunkReceipt)
    async def upload_chunk(
        upload_id: str,
        index: str,
        request: Request,
        response: Response,
        user: sqlite3.Row = Depends(require_user),
    ):
        if request.headers.get("content-type") != "application/octet-stream":
            raise HTTPException(415, "Expected a binary backup chunk")
        body = bytearray()
        async for part in request.stream():
            if len(body) + len(part) > CHUNK_BYTES:
                raise HTTPException(400, "Invalid chunk size")
            body.extend(part)
        if not body:
            raise HTTPException(400, "Empty chunk")
        parsed = _parse_index(index)
        response.headers.update(NO_STORE)
        return await run_in_threadpool(
            _write_chunk, _uploads_root(request), upload_id, str(user["id"]), parsed, bytes(body)
        )

    @routes.get("/uploads/{upload_id}", response_model=UploadProgress)
    def upload_progress(
        upload_id: str,
        request: Request,
        response: Response,
        user: sqlite3.Row = Depends(require_user),
    ):
        directory, meta = _load_upload(_uploads_root(request), upload_id, str(user["id"]))
        count = _chunk_count(int(meta["bytes"]))
        received = [index for index in range(count) if _chunk_path(directory, index).is_file()]
        response.headers.update(NO_STORE)
        return UploadProgress(received=received)

    @routes.post("/uploads/{upload_id}/complete", response_model=BackupInfo)
    async def complete_upload(
        upload_id: str,
        request: Request,
        response: Response,
        user: sqlite3.Row = Depends(require_user),
        conn: sqlite3.Connection = Depends(get_conn),
    ):
        response.headers.update(NO_STORE)
        return await run_in_threadpool(
            _complete_upload, conn, str(user["id"]), _uploads_root(request), upload_id
        )

    @routes.get("/{backup_id}", response_class=Response)
    def download(
        backup_id: str,
        user: sqlite3.Row = Depends(require_user),
        conn: sqlite3.Connection = Depends(get_conn),
    ):
        if not DIGEST.fullmatch(backup_id):
            raise HTTPException(404, "Backup not found")
        row = conn.execute(
            "SELECT payload FROM app_backups WHERE user_id=? AND id=?",
            (user["id"], backup_id),
        ).fetchone()
        if row is None:
            raise HTTPException(404, "Backup not found")
        return Response(row["payload"], media_type="application/octet-stream", headers=NO_STORE)

    return routes
