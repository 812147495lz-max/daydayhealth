"""Worker-side readiness check for background AI keys.

The worker does not call an AI provider by itself yet: the provider, model,
prompt and output target are not part of the current backend contract.  What it
does own is the key lifecycle:

- find accounts that have a background key;
- decrypt each key to prove the master key / ciphertext still works;
- skip accounts without a key (not a failure);
- record a key-free status in ``meta`` for operators.

The decrypted key is never logged and is discarded immediately.
"""

from __future__ import annotations

import argparse
import json
import logging

from . import ai_keys, db
from .config import Settings

logger = logging.getLogger("whalebrain.ai_worker")
META_CHECKED_AT = "worker_ai_keys_last_check_at"
META_STATUS = "worker_ai_keys_status"


def check_keys(conn) -> dict:
    """Return account/key counts without exposing any key material."""
    ai_keys.ensure_schema(conn)
    total_users = conn.execute(
        "SELECT count(*) FROM users WHERE disabled=0 AND archived_at IS NULL"
    ).fetchone()[0]
    rows = conn.execute(
        "SELECT user_id FROM user_ai_keys WHERE scope=? ORDER BY user_id",
        (ai_keys.SCOPE_BACKGROUND,),
    ).fetchall()
    readable = 0
    unreadable = 0
    for row in rows:
        user_id = str(row["user_id"])
        try:
            key = ai_keys.load_background_key(conn, user_id)
        except Exception:
            unreadable += 1
            logger.warning("ai_keys.decrypt_failed user_id=%s", user_id)
            continue
        if key:
            readable += 1
        else:
            unreadable += 1
    return {
        "checked_at": db.utc_now_iso(),
        "users": int(total_users),
        "configured": len(rows),
        "readable": readable,
        "unreadable": unreadable,
    }


def run_cycle(settings: Settings) -> dict:
    conn = db.connect(settings.db_path)
    try:
        status = check_keys(conn)
        db.set_meta(conn, META_CHECKED_AT, status["checked_at"])
        db.set_meta(conn, META_STATUS, json.dumps(status, separators=(",", ":")))
        logger.info(
            "ai_keys.checked users=%s configured=%s readable=%s unreadable=%s",
            status["users"],
            status["configured"],
            status["readable"],
            status["unreadable"],
        )
        return status
    finally:
        conn.close()


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Check background AI key readiness")
    parser.add_argument("--once", action="store_true", help="run one check and print status")
    args = parser.parse_args(argv)
    logging.basicConfig(
        level=logging.INFO,
        format="%(asctime)s %(levelname)s %(name)s %(message)s",
    )
    status = run_cycle(Settings.from_env())
    if args.once:
        print(json.dumps(status, ensure_ascii=False))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
