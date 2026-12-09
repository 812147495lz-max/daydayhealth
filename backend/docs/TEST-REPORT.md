# WhaleBrain — 实施与测试报告

执行时间：2026-11-04（CST），NAS `fnOS`，工作目录
`/vol1/@appshare/fn-deepseek-harness/chat/whalebrain`。

## 1. 环境审计结论

| 项 | 实测结果 |
|---|---|
| openGym API 容器 | `sport-api-1`，`Up (healthy)` |
| openGym Web 容器 | `sport-web-1`，`Up (healthy)`，`18080 -> 80` |
| openGym 数据卷 | `sport_opengym_data` → `/vol1/docker/volumes/sport_opengym_data/_data` |
| 容器内数据路径 | `/data` |
| 用户状态文件 | `state-1frksthwOEG8QMOh.json`（14,002 B） |
| openGym 用户 | `1frksthwOEG8QMOh`（仅从 state 文件名取得） |
| 认证相关文件 | `db.json`、`db.json.bak`、`secret`、`vapid.json` 均为 `0600 root`，**未读取** |
| 既有 WhaleBrain | **不存在**：无代码目录、无容器、无数据库、无 API、无认证系统 |
| 其他项目 | `maibot`、`xunlei` 等未改动 |

因此本次是新建 WhaleBrain 服务，未重写任何既有 WhaleBrain 架构；openGym 业务代码、Compose、数据卷均未修改。

## 2. 交付内容

| 文件 | 说明 |
|---|---|
| `whalebrain/adapter.py` | `OpenGymSyncAdapter`：全量/增量、去重、覆盖、删除、事务、重试、状态 |
| `whalebrain/parser.py` | `state-*.json` → v1 模型；单位、RPE/RIR、热身、计时、单侧 |
| `whalebrain/state_reader.py` | 只读、稳定快照读取；只匹配 `state-*.json` |
| `whalebrain/db.py` | SQLite schema（用户、映射、训练、动作、组、变更、同步状态） |
| `whalebrain/repository.py` | 用户隔离的 API 读模型、分页、增量折叠 |
| `whalebrain/security.py` | SHA-256 Token、HMAC 不透明游标、scrypt 密码 | 
| `whalebrain/auth.py` | 密码登录、按 username+IP 的 5 次/24h 锁定 |
| `whalebrain/cfaccess.py` | 登录成功后下发 CF Access 头；private runtime 文件 |
| `whalebrain/main.py` | FastAPI v1 API、401/400、OpenAPI |
| `whalebrain/worker_main.py` | 独立 Worker 进程、60s 轮询、退避重试 |
| `whalebrain/cli.py` | 用户/Token/映射/密码/解锁/状态/单次同步/OpenAPI 导出 |
| `docker-compose.yml` | 独立 `whalebrain` 项目；Worker 只读挂载 openGym 卷 |
| `Dockerfile` | Python 3.12 + FastAPI；非 root uid 984 |
| `docs/contracts/workout-sync-v1.md` | v1 契约、认证、错误、游标、删除、示例、iOS 注意事项 |
| `docs/contracts/openapi.json` | OpenAPI 3.1 规范（含 bearerAuth、登录接口） |
| `docs/APP-LOGIN.md` | 密码登录、CF 头下发、锁定、iPhone 流程 |
| `docs/contracts/examples/*.json` | 初始化、增量、删除、单侧、401、400 示例 |
| `tests/` | 58 个 pytest 测试（含登录/白名单/锁定/首次设密/自动映射/CF/改密码） |
| `scripts/e2e_http.py` | 真实镜像 + 真实 HTTP 的 18 项端到端测试 |

## 3. 部署情况

```text
whalebrain-api     0.0.0.0:18090 -> 8000   healthy
whalebrain-worker  no published port        running
```

- Compose 项目：`whalebrain`（独立于 `sport`）
- 数据库：`runtime/whalebrain.db`（SQLite WAL，mode 700）
- 游标密钥：`runtime/cursor_secret`（mode 600）
- Worker 挂载：`sport_opengym_data:/opengym-data:ro`，`RW=false`
- Worker 用户：`uid=984(whalebrain) gid=978(whalebrain)`
- openGym 卷权限验证：

```text
cat /opengym-data/secret     -> Permission denied
head /opengym-data/db.json   -> Permission denied
state-*.json                 -> readable (0644)
```

- API 容器不挂载 openGym 数据卷。
- 公网：使用现有 `opengym-tunnel` 命名隧道的 `brain.assummarry.top`，
  并启用 Cloudflare Access Service Token；临时 Quick Tunnel 已移除。
  **未修改** `sport.assummarry.top`、FN Connect、`sport` compose、openGym 数据。
- 公网 URL：`https://brain.assummarry.top`（固定域名）。

## 4. 实测结果

### 4.1 自动同步

```text
03:30:16 worker.start interval=60s
03:30:16 sync.cycle ok files_seen=1 files_ok=1 upserts=0 unchanged=1
03:31:16 sync.cycle ok files_seen=1 files_ok=1 upserts=0 unchanged=1
```

60 秒周期实测生效。

### 4.2 首次导入真实数据

```text
files_seen=1 files_ok=1 upserts=1 deletes=0 failed=0
workouts=1
workout_exercises=6
workout_sets=23
changes=1
```

真实训练：`mw0i47s5iaxvb` / `肩背胸单周` / `2026-11-03` /
`2026-11-03T09:44:34Z` → `2026-11-03T10:45:06Z` / 6 个动作 / 23 组。

### 4.3 API 与 openGym 一致性

逐项比较真实 state 与 API 首次响应：

```text
workouts 1, api_changes 1
checked_sets 23
errors []
MATCH
```

比较项：`source_id`、名称、日期、开始/结束 UTC 时间、动作数量与顺序、
每个动作的组数、每组 `index`/重量/次数。全部一致。

### 4.4 完整测试矩阵

| 要求 | 测试 | 结果 |
|---|---|---|
| 首次导入已有训练 | 真实卷导入 + `test_first_import...` | ✅ |
| 新增训练 | `test_added_workout...` + e2e | ✅ |
| 修改重量/次数 | `test_modified_workout...` + e2e | ✅ |
| 删除训练 | `test_deleted_workout...` + e2e | ✅ |
| 重复同步不重复 | 真实卷重复同步 + 单测 + e2e | ✅ |
| Worker 重启恢复 | 真实容器 restart + 单测 + e2e | ✅ |
| 文件损坏不丢数据 | 单测 + e2e | ✅ |
| 文件暂时不可读 | 单测（chmod 000） | ✅ |
| 源文件缺失不误删 | 单测 | ✅ |
| 不同用户隔离 | 单测 + e2e | ✅ |
| 跨用户游标 | 单测 + e2e | ✅ |
| 401 未认证 | 单测 + e2e + 真实 curl | ✅ |
| `cursor_invalid` | 单测 + e2e + 真实 curl | ✅ |
| 分页 `has_more` | 单测 + e2e | ✅ |
| 单侧训练 | 单测（左右组） | ✅ |
| 单位 lb→kg | 单测 | ✅ |
| 热身/RPE/RIR/计时 | 单测 | ✅ |
| 训练+组事务 | 故障注入回滚测试 | ✅ |
| App 修改密码 | `tests/test_change_password.py` | ✅ |
| CSV 用户名白名单 | `tests/test_whitelist.py` | ✅ |
| 首次设置密码 | `tests/test_whitelist.py` | ✅ |
| CSV 锁定/解锁 | `tests/test_whitelist.py` | ✅ |
| 服务端强制改密拦截 | `tests/test_whitelist.py` | ✅ |
| 健康数据上传/去重 | `tests/test_health.py` | ✅ |
| 每人 JSON 训练数据 | `tests/test_sync.py` | ✅ |
| 每日归档/恢复/清除 | `tests/test_reconcile.py` | ✅ |
| 强制重置密码标记 | `tests/test_whitelist.py` | ✅ |
| 上次登录/IP 异常 | `tests/test_whitelist.py` | ✅ |

命令结果：

```text
$ .venv/bin/python -m pytest -q
58 passed

$ .venv/bin/python scripts/e2e_http.py
18 checks passed
```

### 4.4.1 密码登录与锁定（真实容器）

```text
POST /api/v1/auth/login  正确密码          -> 200，返回 46 字符 Bearer Token
返回 Token 调 sync                         -> 200
已有 operator Token 调 sync                -> 200
同 username+IP 连续 5 次错误密码            -> 5th 429 locked
锁定后同 IP 正确密码                        -> 429
另一 IP 正确密码                            -> 200
锁定期间已有 Bearer Token 调 sync           -> 200（不受影响）
NAS CLI unlock --username --ip              -> removed=1
解锁后同 IP 正确密码                        -> 200
```

密码存储验证：`password_hash` 为 `scrypt$...`，不含明文；数据库
`login_attempts` 记录失败次数和锁定时间。

### 4.4.2 登录域名隔离（本地 Host 模拟）

```text
Host: login.assummarry.top  GET /healthz              -> 200
Host: login.assummarry.top  GET /api/v1/workouts/sync -> 404 not_found
Host: login.assummarry.top  POST /api/v1/auth/login   -> 200
CF Access 凭据未配置时：login 响应 cf_* 字段为 null
```

代码已支持登录成功后下发 CF 头；生产上线仍需用户在 Cloudflare 添加
`login.assummarry.top` Public Hostname + Bypass，并在 NAS 执行 `set-cf-access`。
在完成这两步前，App 仍应使用现有 Bearer Token 方式。

### 4.4.3 修改密码（单测）

```text
Bearer + 当前密码 + 新密码 -> 200 {"changed": true}
旧密码登录                    -> 401
新密码登录                    -> 200
修改密码前的旧 Bearer Token   -> 仍可调 sync（200）
缺少 Bearer                   -> 401
新密码少于 8 位               -> 422
```

### 4.4.4 白名单/上次登录/异常（单测 + 实测）

```text
CSV 第一列 alice -> 登录校验密码 -> 200
CSV 不含该用户 -> 401（不进入密码校验）
CSV 文件缺失 -> 503 whitelist_unavailable
CSV 无密码哈希 -> 409 password_setup_required
首次设置密码 -> 200，数据库有密码哈希
CSV locked=true -> 423 account_locked
CSV locked=false -> 登录 200（忽略旧 DB 锁定）
连续 5 次错密码 -> CSV locked=true
设置后再次 setup -> 409 password_already_set
CSV reset_password=true -> 登录 must_change_password=true
改密码成功 -> CSV reset_password=false
首次登录 -> last_login_at=null, anomaly=false
换 /16 网段登录 -> last_login_at 非空, anomaly=true, reason=ip_changed
先输错一次再正确 -> anomaly=true, reason=failed_attempts
登录成功后 yonghu.csv 第 3/4 列被回写
首次设置密码 -> 按第 2 列 openGym 名字自动建立映射
```

真实容器用 `assummarry` 测试后，CSV 已恢复为：

```text
username,opengym_name,last_login_at,anomaly,locked,reset_password
assummarry,assummarry,2026-11-05T05:52:03Z,false,false,false
feitian,feitian,,false,false,false
```

`feitian` 首次设置密码时会按 `feitian` 自动映射到 `8NOor6E3uniJF84V`；未设置前没有密码。

### 4.5 真实 HTTP 检查

```text
GET http://127.0.0.1:18090/healthz        -> 200 {"ok":true,...}
GET http://192.168.0.46:18090/healthz     -> 200
GET /api/v1/workouts/sync (no token)      -> 401 unauthorized
GET /api/v1/workouts/sync?cursor=bad      -> 400 cursor_invalid
GET /api/v1/workouts/sync?limit=501       -> 422
GET /api/v1/sync/status                   -> 200 last_error=null, workouts=1
POST /api/v1/auth/login (correct)          -> 200, token issued
POST /api/v1/auth/login (5x wrong)         -> 429 locked
```

### 4.6 公网 HTTPS / Access 检查

```text
GET https://brain.assummarry.top/api/v1/workouts/sync (无 Service Token)
    -> 403 Cloudflare Access
GET https://brain.assummarry.top/healthz (带 Service Token)
    -> 200（用户侧实测）
GET https://brain.assummarry.top/api/v1/workouts/sync (Service Token + Bearer)
    -> 待用户侧用新 Token 复测；本机同 Token 实测 200
```

Access 与固定域名配置见 [PUBLIC-ACCESS.md](./PUBLIC-ACCESS.md)。

## 5. API 地址与认证

- 公网 HTTPS：`https://brain.assummarry.top`
- 局域网：`http://192.168.0.46:18090`
- 本机：`http://127.0.0.1:18090`
- OpenAPI：`http://192.168.0.46:18090/openapi.json`
- 公网 OpenAPI：`https://brain.assummarry.top/openapi.json`
- 认证：Cloudflare Access Service Token + `Authorization: Bearer wb_...`
- 可选密码登录：`POST /api/v1/auth/login` 换取 Bearer Token
- WhaleBrain 用户：`assummarry`
- openGym 映射：`1frksthwOEG8QMOh → wb_usr_f16b04c234fe1aa6`
- Token 明文仅保存在本机 `/vol1/1000/docker/whalebrain_api_token.txt`（mode 600），
  未写入报告、日志或代码。

### Token 使用示例

```bash
TOKEN=$(cat /vol1/1000/docker/whalebrain_api_token.txt)
curl -sS -H "Authorization: Bearer $TOKEN" \
  "http://127.0.0.1:18090/api/v1/workouts/sync"
```

密码登录（App 首次）：

```bash
curl -sS -X POST https://brain.assummarry.top/api/v1/auth/login \
  -H "CF-Access-Client-Id: $CF_ID" \
  -H "CF-Access-Client-Secret: $CF_SECRET" \
  -H "Content-Type: application/json" \
  -d '{"username":"assummarry","password":"<password>","device_name":"iphone"}'
```

## 6. 未完成 / 限制

1. **公网数据域名与 Access 已配置。** `https://brain.assummarry.top` 通过现有
   `sports` 命名隧道，已启用 Cloudflare Access Service Token；临时 Quick
   Tunnel 已移除。`login.assummarry.top` 的代码/接口已实现，但还需要在
   Cloudflare 添加 Public Hostname + Bypass，并在 NAS 执行 `set-cf-access`；
   完成前登录响应不会下发 CF 头。详见 [APP-LOGIN.md](./APP-LOGIN.md)。
2. **未复用既有 WhaleBrain 认证/模型/Worker。** 这些组件在本机不存在；本次新建
   了 Bearer Token + 密码登录（scrypt + pepper + 5 次/24h 按 IP 锁定）、SQLite
   模型与独立 Worker。未使用 openGym 密码或 passkey。
3. **开机自启兜底。** 两个容器使用 `restart: unless-stopped`；未修改 FNOS 的
   systemd/boot-guard。NAS 重启后建议检查容器是否自动恢复。
4. **Token/密码轮换。** CLI 支持创建新 Token、`set-password`、`unlock`；
   未提供 Web 管理界面或自动过期。
5. **登录锁定按 username+IP。** 攻击者从自己的 IP 输错 5 次只会锁自己；
   已登录 Bearer Token 不受影响。若被恶意锁定，可用 NAS 本地 `unlock` 立即解除。
6. 同步采用显式墓碑删除；源中“无墓碑地消失”的训练会被保留（防止误删），
   这是有意的安全取舍。
