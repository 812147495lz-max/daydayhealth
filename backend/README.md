# WhaleBrain

WhaleBrain is the authenticated backend for the DayDayHealth iPhone app
(schema v7).  It reads openGym's user state files **read-only** and imports
workouts into SQLite, and additionally provides:

- Apple Health workout upload/query (`POST/GET /v1/workouts`,
  `POST /v1/workouts/delete`) alongside the openGym sync protocol
  (`GET /api/v1/workouts/sync`).
- Account incremental sync for meals, chat topics/messages, long-term memory
  text and digests (`POST /api/v1/app-sync/exchange`, integrity check via
  `POST /api/v1/app-sync/verify`); settings are not synced.
- Apple Health history archive (anchored upload, paged read) and lightweight
  health-metric batches (`POST /v1/health/sync/batch`).
- App backups: chunked upload, weekly snapshot retention that always keeps
  the latest two.
- Background AI digest: the app uploads its API key once (stored encrypted,
  AES-256-GCM); the worker generates a daily digest from synced records,
  trainings and the health archive.  Chat itself never goes through this
  backend — the phone calls the provider directly.

This repository was created for the task because the NAS had a running openGym
deployment (`sport` project) but **no pre-existing WhaleBrain code, database or
container**.  It does not modify openGym's code, compose file, data volume or
any other Docker project.

## Architecture

```text
openGym iPhone app
        │  writes
        ▼
sport-api-1  ──►  sport_opengym_data:/data
                         │  read-only named-volume mount
                         ▼
                whalebrain-worker (uid 984)
                  OpenGymSyncAdapter
                         │  per-workout transaction
                         ▼
                runtime/whalebrain.db (SQLite WAL)
                         │  read-only queries
                         ▼
                whalebrain-api (FastAPI :18090)
                         │  Bearer token
                         ├──────────────► LAN http://192.168.0.46:18090
                         │
                         ▼
                existing Cloudflare named tunnel (`opengym-tunnel`)
                  brain.assummarry.top  -> Access Service Auth (data)
                  login.assummarry.top  -> Access Bypass (password login; 待配置)
                         │  HTTPS
                         ▼
                WhaleBrain iPhone app
```

- `whalebrain-worker`: polls every 60 s, parses `state-*.json`, imports.
- `whalebrain-api`: serves `GET /api/v1/auth/login` and
  `GET /api/v1/workouts/sync`.
- Public HTTPS uses the existing Cloudflare named tunnel (`opengym-tunnel`):
  `brain.assummarry.top` is protected by Access Service Auth; the separate
  `login.assummarry.top` is Access Bypass and only exposes login/healthz
  (Cloudflare hostname still needs to be added; see docs/APP-LOGIN.md).
  The temporary Quick Tunnel has been removed.
- The API container does **not** mount the openGym volume.
- The worker container mounts it `:ro`; it runs as uid 984 and therefore also
  cannot read openGym's `0600 root` files (`db.json`, `secret`, `vapid.json`).

## Layout

```
whalebrain/
├── whalebrain/
│   ├── adapter.py        # OpenGymSyncAdapter (transactions, retries, status)
│   ├── auth.py           # password login + per-(user, IP) lockout
│   ├── cfaccess.py       # CF Access credentials handed out after login
│   ├── main.py           # FastAPI app
│   ├── catalog.py        # openGym exercise-id -> name
│   ├── cli.py            # users, tokens, mappings, sync-once
│   ├── db.py             # SQLite schema
│   ├── parser.py         # state -> v1 model
│   ├── repository.py     # user-scoped read model + cursor pages
│   ├── security.py       # Bearer tokens, HMAC cursors
│   ├── state_reader.py   # safe read-only state file access
│   └── worker_main.py    # long-running worker
├── docs/contracts/       # v1 contract, OpenAPI, examples
├── docs/PUBLIC-ACCESS.md # public URL + Cloudflare Access setup
├── docs/APP-LOGIN.md     # password login, lockout, iPhone flow
├── docs/PASSWORD-CHANGES-HANDOFF.md # password/login/change-password frontend handoff
├── docs/FRONTEND-HANDOFF.md # handoff for the iPhone frontend AI
├── scripts/e2e_http.py   # end-to-end HTTP test with a throw-away stack
├── tests/                # pytest suite
├── Dockerfile
├── docker-compose.yml    # dedicated `whalebrain` project
└── requirements.txt
```

## Run

```bash
mkdir -p runtime && chmod 700 runtime
# The image runs as uid 984 / gid 978 (matching this NAS service account).
# If your host account differs, chown/chmod runtime accordingly or rebuild
# with matching UID/GID.
DOCKER_BUILDKIT=0 docker build -t whalebrain:1.0.0 .
DOCKER_BUILDKIT=0 docker compose -p whalebrain up -d --no-build
```

The NAS Docker buildx store cannot be written by the service account, so use
`DOCKER_BUILDKIT=0` when rebuilding.

Create the WhaleBrain user, token and mapping:

```bash
docker exec whalebrain-api python -m whalebrain.cli create-user --username alice
docker exec whalebrain-api python -m whalebrain.cli map \
  --opengym-user-id <user-id-from-state-filename> --username alice
docker exec whalebrain-api python -m whalebrain.cli status
```

The `create-user` output contains the only plaintext copy of the token.  Store it
in the iPhone Keychain; the server stores only a SHA-256 digest.

Set the CF Access credentials that login may hand to the app:

```bash
docker exec -it whalebrain-api python -m whalebrain.cli set-cf-access \
  --client-id '<Cloudflare Client ID>'
# prompts for Client Secret
docker restart whalebrain-api
```

Set a login password (prompted, never echoed):

```bash
docker exec -it whalebrain-api python -m whalebrain.cli set-password \
  --username assummarry
```

After adding the `login.assummarry.top` Public Hostname + Bypass, the app can
call `POST https://login.assummarry.top/api/v1/auth/login` with only
username/password; the NAS returns the Bearer token plus the CF headers after a
successful login.  See [docs/APP-LOGIN.md](docs/APP-LOGIN.md).

## API

```http
POST https://login.assummarry.top/api/v1/auth/login   # 待配置
     # username + password -> Bearer token + CF headers

POST https://brain.assummarry.top/api/v1/auth/change-password
     # Bearer + current/new password; no new backend program

GET  https://brain.assummarry.top/api/v1/workouts/sync?cursor=&limit=100
Authorization: Bearer wb_...
CF-Access-Client-Id: ...
CF-Access-Client-Secret: ...
```

Full contract: [docs/contracts/workout-sync-v1.md](docs/contracts/workout-sync-v1.md)
OpenAPI: [openapi.json](openapi.json) (generated from the app; also served at
`/openapi.json` behind Access)

Main endpoint groups (all Bearer-authenticated unless noted):

```http
POST /api/v1/app-sync/exchange        # incremental sync (meals/chat/memory/digest)
POST /api/v1/app-sync/verify          # record-id integrity check
POST /v1/health/sync/batch            # health metric samples + deletions
POST /v1/workouts                     # Apple Health workout upsert
POST /v1/workouts/delete              # Apple Health workout delete
GET  /v1/workouts                     # workout list (cursor pagination)
PUT  /api/v1/ai-keys/background/config # atomic key + provider config upload
GET  /api/v1/daily-digests/latest           # latest backend digest
POST /api/v1/app-backups              # backup upload (chunked for large)
```

Addresses:

- LAN: `http://192.168.0.46:18090`
- Data API: `https://brain.assummarry.top` (Access Service Token required)
- Login API: `https://login.assummarry.top` (待配置；Access Bypass；login/healthz only)
- Fixed domain setup: [docs/PUBLIC-ACCESS.md](docs/PUBLIC-ACCESS.md)

## Tests

```bash
python3 -m venv .venv
.venv/bin/pip install -r requirements.txt pytest httpx
.venv/bin/python -m pytest -q

# Real image + real HTTP on 127.0.0.1:18091 with a temporary DB and fake
# openGym directory; never touches sport_opengym_data.
.venv/bin/python scripts/e2e_http.py
```

The suite covers: first import, additions, weight/reps edits, tombstones,
repeat-sync idempotency, worker restart, corrupt/unreadable/missing files,
unknown/unmapped users, transaction rollback, user isolation, 401,
`cursor_invalid`, cross-user cursors, pagination, unit conversion, warm-up,
RPE/RIR, timed sets, unilateral sides, password login, 5-failure lockout,
per-IP isolation, existing-token survival, and local unlock.

## Security invariants

- Only `state-<id>.json` files are opened; auth files are never read.
- No password, hash, token, passkey or VAPID material is parsed, logged or
  exposed.
- Every API query is scoped by the authenticated WhaleBrain user **and** the
  currently mapped openGym user(s).
- Unmapped openGym users are skipped, never guessed into another account.
- Unauthenticated training endpoints are not exposed.  `/healthz` returns only
  liveness metadata.
- Tokens are stored as SHA-256 digests; cursors are HMAC-signed and bound to a
  user.
- Passwords are stored with scrypt + a server-side pepper; 5 failures from one
  username+IP lock that pair for 24h, without revoking existing Bearer tokens.
- Authenticated users can change their own password with
  `POST /api/v1/auth/change-password`; no separate NAS program is needed.
- The CF Service Token is returned to the app only after a successful password
  login on `login.assummarry.top`; it is stored in the app Keychain.
- `yonghu.csv` is an editable username whitelist with columns
  `username,opengym_name,last_login_at,anomaly,locked,reset_password`; login
  checks the first column before verifying the scrypt password hash.  A row
  with no DB password uses `POST /api/v1/auth/setup-password`; first setup also
  maps the WhaleBrain user to the openGym name in the second column.
  Setting `locked=true` blocks login; changing it back to `false` unlocks
  immediately.  Setting `reset_password=true` forces a password change at next
  login.  It contains no passwords.

## Operational notes / limitations

- Public access uses two hostnames on the existing named tunnel:
  `brain.assummarry.top` (Access Service Auth) and `login.assummarry.top`
  (Access Bypass, login/healthz only).  The temporary Quick Tunnel service has
  been removed from Compose.
- The public endpoint is protected by Access + Bearer Token.  `/healthz` and
  `/openapi.json` are public metadata and contain no workout data.  Cloudflare
  WAF rate limiting is not configured; Access is the edge gate.
- The API uses a dedicated Bearer/password auth system because no WhaleBrain
  auth system existed on this NAS.  It does not reuse openGym passwords/passkeys.
- SQLite is single-writer (the worker); the API is read-only.  This is intended
  for a personal deployment.
- `cursor` does not expire and the change log is retained indefinitely.
- Rebuilding the `sport-web-1` container changes its FN Connect URL; unrelated
  to WhaleBrain.

## Rollback

```bash
docker compose -p whalebrain down
# Data remains in ./runtime (whalebrain.db, cursor_secret, api tokens hash).
```

To remove the service completely, also delete `./runtime` **after** confirming
you no longer need the WhaleBrain database.  openGym data is untouched.

Public ingress is managed by the existing `opengym-tunnel`; stopping the
WhaleBrain stack does not affect `sport.assummarry.top` or openGym.
