# WhaleBrain 前端对接说明（交给前端 AI）

> 目的：让负责 iPhone 前端的 AI 在不了解 NAS 细节的情况下，正确接入当前
> WhaleBrain 后端，读取训练 JSON，并处理认证、分页、删除和错误。
>
> 当前是**单人使用、App 不分发**的部署；不要做多租户 UI，也不要直接访问
> openGym 或 NAS 文件系统。

---

## 1. 当前部署概览

```text
openGym iPhone App
        │ 写入
        ▼
sport-api-1  ──►  sport_opengym_data:/data
                         │ 只读挂载
                         ▼
                whalebrain-worker（每 60 秒）
                  OpenGymSyncAdapter
                         │ 单训练事务
                         ▼
                runtime/whalebrain.db（SQLite WAL）
                         │ 只读查询
                         ▼
                whalebrain-api（FastAPI :18090）
                         │
                         ├── 局域网 http://192.168.0.46:18090
                         │
                         ▼
        Cloudflare 命名隧道（opengym-tunnel）
          brain.assummarry.top  → Access Service Auth（数据）
          login.assummarry.top  → Access Bypass（密码登录，待配置）
                         │ HTTPS
                         ▼
                WhaleBrain iPhone App
```

### 组件

| 组件 | 作用 |
|---|---|
| `whalebrain-worker` | 读取 openGym `state-*.json`，导入 SQLite；默认 60 秒 |
| `whalebrain-api` | FastAPI；提供同步、登录、状态接口 |
| `runtime/whalebrain.db` | SQLite；训练、动作、组、变更、用户、锁定 |
| `opengym-tunnel` | 现有 Cloudflare 命名隧道；`brain` 和 `login` 都走它 |
| Cloudflare Access | `brain` 用 Service Auth；`login` 用 Bypass（待配置） |

### 当前公网地址

```text
数据 API：https://brain.assummarry.top
登录 API：https://login.assummarry.top   （DNS/Bypass 尚未配置）
局域网：  http://192.168.0.46:18090
```

- 数据域名 `brain` **必须**带 Cloudflare Access 两个头，否则 Cloudflare 直接
  返回 403，请求不会到 NAS。
- `login` 域名目前还没有 DNS/Public Hostname；前端暂时不要依赖它。
- 临时 Quick Tunnel 已移除，不要使用旧 `trycloudflare.com` 地址。

---

## 2. 认证（前端最重要）

### 2.1 当前可用流程：CF 头 + Bearer Token

数据请求必须同时带三样：

```http
GET https://brain.assummarry.top/api/v1/workouts/sync?limit=100
Authorization: Bearer <whalebrain-token>
CF-Access-Client-Id: <cloudflare-client-id>
CF-Access-Client-Secret: <cloudflare-client-secret>
```

- `Authorization` 是 WhaleBrain 的 Token（`wb_...`）。
- `CF-Access-*` 是 Cloudflare Access Service Token，由 Cloudflare 边缘校验。
- 三个值都存 iPhone Keychain，不要写进源码、日志、UserDefaults。

状态码：

| 状态 | 含义 |
|---|---|
| 200 | 成功 |
| 401 | WhaleBrain Bearer 缺失/错误/已吊销 |
| 403 | Cloudflare Access 拦截：CF 头缺失/错误/未轮换 |
| 429 | 密码登录被锁定（仅 `/auth/login`） |

### 2.2 可选流程：密码登录换 Token

后端已实现：

```http
POST /api/v1/auth/login
Content-Type: application/json
```

- 在 `brain` 域名上调用时，仍需先带 CF 两个头；返回 Bearer，但 **不返回**
  CF 字段。
- 在 `login.assummarry.top` 上调用时，不需要 CF 头；密码正确后返回
  Bearer + CF 两个字段。但该域名当前还没配置 DNS/Bypass，**前端暂时不要依赖**。
- 登录失败 5 次，按 `username + 客户端 IP` 锁定 24 小时；已登录 Token 不受影响。
- 当前初始密码已设置；建议运营者在 NAS 上改成更强密码。

当前前端建议：

```text
设置页让用户填入：
  base_url = https://brain.assummarry.top
  cf_client_id
  cf_client_secret
  bearer_token（或 username/password 走 /auth/login）

全部存 Keychain；请求时统一加三个头。
```

未来 `login.assummarry.top` 配好后，可把登录 URL 切到：
`https://login.assummarry.top/api/v1/auth/login`，从响应里拿
`cf_access_client_id` / `cf_access_client_secret`。

### 2.3 用户名白名单 `yonghu.csv`

NAS 文件：

```text
/vol1/1000/docker/yonghu.csv
```

```csv
username,opengym_name,last_login_at,anomaly,locked,reset_password
assummarry,assummarry,2026-11-05T05:52:03Z,false,false,false
feitian,feitian,,false,false,false
```

- 第 1 行是列名。
- 第 1 列：允许登录的用户名，运营者可编辑。
- 第 2 列：openGym 显示名；后端解析到 `state-<随机ID>.json`。
- 第 3 列：上次登录时间，后端回写。
- 第 4 列：异常标记，后端回写。
- 第 5 列：是否锁定；`true` 禁止登录，手动改 `false` **立即解锁**。
- 第 6 列：是否强制重置密码；改成 `true` 后，下次登录必须改密码。
- 登录先比对第 1 列；不在名单 → 401。
- `locked=true` → 423 `account_locked`；运营者改 `false` 后重试。
- 数据库里没有密码哈希 → 409 `password_setup_required`，App 调
  `POST /api/v1/auth/setup-password` 设置首次密码。
- 首次设置密码时按第 2 列自动映射 openGym 用户。
- 数据库有密码哈希才校验 SQLite 密码。
- 登录成功回写第 3/4 列；第 6 列 true 时返回 `must_change_password=true`。
- 改密码成功后第 6 列变回 `false`。
- 连续 5 次密码错误，后端把第 5 列写成 `true`；手动改 `false` 立即解锁。
- 文件不含密码；App 不要读取它做认证，登录仍走 API。

异常原因：

- `failed_attempts`：最近 24 小时有密码输错；
- `ip_changed`：与上次成功 IP 不在同一 /16 或 /48 网段。

### 2.4 密码登录响应（login 域名）

```json
{
  "schema_version": 1,
  "token": "wb_...",
  "token_type": "Bearer",
  "user_id": "wb_usr_...",
  "username": "assummarry",
  "cf_access_client_id": "....access",
  "cf_access_client_secret": "cfast_...",
  "last_login_at": "2026-11-04T08:00:00Z",
  "last_login_ip": "203.0.113.5",
  "anomaly": false,
  "anomaly_reasons": [],
  "must_change_password": false
}
```

`cf_access_*` 可能为 `null`（当从 `brain` 域名登录或 NAS 未配置时）。

---

## 3. API 契约

完整文档：

- [workout-sync-v1.md](./contracts/workout-sync-v1.md)
- [openapi.json](./contracts/openapi.json)
- [APP-LOGIN.md](./APP-LOGIN.md)

### 3.1 读取训练变更

```http
GET /api/v1/workouts/sync?cursor=&limit=100
```

参数：

| 参数 | 类型 | 说明 |
|---|---|---|
| `cursor` | string | 不传/空 = 全量初始化；否则传上一页 `next_cursor` |
| `limit` | int | 1..500，默认 100 |

响应：

```json
{
  "schema_version": 1,
  "next_cursor": "opaque-cursor",
  "has_more": false,
  "changes": [
    {
      "op": "upsert",
      "workout_id": "wb_123",
      "workout": {
        "id": "wb_123",
        "source": "opengym",
        "source_id": "w_456",
        "date": "2026-11-04",
        "started_at": "2026-11-04T10:00:00Z",
        "ended_at": "2026-11-04T11:00:00Z",
        "name": "胸部训练",
        "exercises": [
          {
            "id": "0025",
            "name": "杠铃卧推",
            "sets": [
              {
                "index": 1,
                "weight_kg": 40,
                "reps": 10,
                "seconds": null,
                "rpe": null,
                "rir": 2,
                "warmup": false
              }
            ]
          }
        ]
      }
    }
  ]
}
```

删除：

```json
{
  "op": "delete",
  "workout_id": "wb_123",
  "workout": null
}
```

### 3.2 首次设置密码

```http
POST https://login.assummarry.top/api/v1/auth/setup-password
```

```json
{"username":"new-user","new_password":"至少 8 位","device_name":"iphone"}
```

仅数据库无密码、CSV `locked=false` 可调用；成功返回 token + CF 字段，CSV
第 4 列保持 `false`、第 5 列变 `false`。再次调用 409 `password_already_set`。

### 3.3 修改密码

```http
POST https://brain.assummarry.top/api/v1/auth/change-password
Authorization: Bearer <token>
CF-Access-Client-Id: ...
CF-Access-Client-Secret: ...
```

```json
{
  "current_password": "旧密码",
  "new_password": "新密码，至少 8 位"
}
```

成功 `{"changed":true}`；401 当前密码错；409 未设置密码；422 新密码太短。
修改密码不吊销已有 Token；App 设置页加“修改密码”即可，不需要新后端程序。

### 3.4 同步状态（调试用）

```http
GET /api/v1/sync/status
```

返回最近同步时间、错误、训练数量；不含训练明细和凭据。

### 3.5 健康检查

```http
GET /healthz
```

公网 `brain` 域名下也需要 CF 头；局域网不需要。

---

## 4. 数据语义

### Workout

| 字段 | 说明 |
|---|---|
| `id` | WhaleBrain 稳定 ID，主键；修改训练后不变 |
| `source` | 固定 `"opengym"` |
| `source_id` | openGym 原始训练 ID |
| `date` | 本地日期 `YYYY-MM-DD` 或 null |
| `started_at` / `ended_at` | UTC ISO 8601，秒精度，`Z` 结尾 |
| `name` | 训练名 |
| `exercises` | 动作数组，按 openGym 顺序 |

### Exercise

| 字段 | 说明 |
|---|---|
| `id` | openGym 动作 ID（如 `0025`） |
| `name` | 动作显示名 |
| `sets` | 已记录组 |

### Set

| 字段 | 说明 |
|---|---|
| `index` | 1-based openGym 组序号；未完成计划组可能造成跳号 |
| `weight_kg` | 统一 kg；缺失 null；`0` 保留 |
| `reps` | 次数；缺失 null |
| `seconds` | 计时组秒数；否则 null |
| `rpe` / `rir` | 可能 null |
| `warmup` | 是否热身 |
| `side` | **仅单侧训练**：`"left"` / `"right"`；双侧组没有该字段 |

单侧训练：同一逻辑组会返回两条，`index` 相同，用 `side` 区分左右。
统计组数时按 exercise 内不同 `index` 数量，而不是 `sets.count`。

### 空值原则

- API 不会用 `0` 伪造缺失值；缺失是 `null`。
- UI 显示“未记录”，不要显示 0。
- 重量统一 kg；如果 UI 要显示 lb，前端自行转换，不要改 API。

---

## 5. 前端同步算法

### 首次/无游标

```text
删除或校准本地训练缓存
cursor = nil
repeat:
    page = GET /api/v1/workouts/sync?cursor=cursor&limit=100
    apply(page.changes) in local DB transaction
    persist(page.next_cursor)
    cursor = page.next_cursor
until page.has_more == false
```

### 增量

```text
cursor = persisted next_cursor
repeat:
    page = GET ...?cursor=cursor&limit=100
    apply(page.changes)
    persist(page.next_cursor)
    cursor = page.next_cursor
until page.has_more == false
```

### 应用变更

```text
for change in page.changes:
    if op == "upsert":
        replace workout by workout_id
        replace all exercises/sets for that workout
    if op == "delete":
        delete workout by workout_id (local missing = success)
```

- 必须幂等：同一页重放不能产生重复。
- 一页变更放在本地事务中应用，避免半场训练。
- 全量初始化**不会**发 delete；无游标时应重置/校准本地缓存。
- 修改训练会以同一 `workout_id` 的 `upsert` 到来，直接覆盖旧版本。
- `has_more=true` 时继续，直到 `false`。

### 轮询

- 前台每 60 秒同步一次，或 App 进入前台/用户下拉刷新时同步。
- 后台刷新受 iOS 限制，不保证 60 秒；不要依赖后台实时性。

---

## 6. 错误处理

| HTTP | code | 前端处理 |
|---|---|---|
| 400 | `cursor_invalid` | 丢弃 cursor，清空/校准本地缓存，重新全量初始化 |
| 401 | `unauthorized` | Bearer 无效/被吊销；重新登录或重新配置 |
| 403 | Cloudflare HTML/JSON | CF Access 头缺失/错误；提示检查 CF 配置 |
| 423 | `account_locked` | 账号已锁定；运营者把 CSV locked 改 false 后重试；不要本地倒计时 |
| 429 | `locked` | 显示 `Retry-After`，但不要禁用登录按钮；锁由后端决定 |
| 422 | FastAPI 校验 | 修正 `limit` 等参数 |
| 5xx | `internal_error` | 指数退避重试；持续失败提示 |

注意：

- 403 通常不是 JSON，而是 Cloudflare Access HTML 页面；不要当训练 JSON 解析。
- 401 才是 WhaleBrain 的 JSON 错误。
- 401 与 403 不要混淆。

---

## 7. 本地数据建议

前端可用 CoreData / SwiftData / SQLite，建议：

```text
Workout
  id (PK, String)
  source, sourceId, date, startedAt, endedAt, name
  updatedAt

Exercise
  workoutId (FK), position, exerciseId, name

Set
  workoutId (FK), exercisePosition, index, side, weightKg, reps, seconds, rpe, rir, warmup
```

- 以 `workout_id` 为主键。
- `source_id` 仅用于调试/显示。
- `sets` 按 `index`、左右顺序排序；不要假设连续。
- 删除训练时级联删除 exercises/sets。

---

## 8. UI 展示建议

- 训练列表按 `date`/`started_at` 倒序。
- 训练详情按 exercises 顺序；组按 `index`。
- 热身组加 `W` 标记。
- RPE/RIR 为 null 不显示。
- `seconds` 非 null 显示计时，不显示 reps/重量。
- 单侧训练按 `index` 分组，左右并排显示；组数按 distinct index。
- 空训练/空动作也要能展示，不要崩溃。
- 不要展示 `source_id` 以外的内部数据库字段。

---

## 9. 当前限制（前端必须知道）

1. 只有一份数据源：`assummarry` 一个用户；不要做多用户切换。
2. App 只读；没有写训练接口。修改训练仍回 openGym。
3. 数据同步有最多约 60 秒延迟。
4. `brain` 数据域名必须带 CF 头；否则 403。
5. `login.assummarry.top` 还没配置 DNS/Bypass；密码登录暂时不要作为唯一入口。
6. 当前初始密码是简单数字，建议运营者改成强密码。
7. 全量初始化不发 delete；无游标时必须清空/校准本地缓存。
8. 不要直接请求 openGym、NAS `18080` 或 `/data`；只走 WhaleBrain API。
9. 不要把 CF Secret、Bearer Token、密码写进日志/截图/源码。

---

## 10. 快速验收清单

前端 AI 完成后应能通过：

```text
[ ] 设置页保存 base_url、CF Client ID/Secret、Bearer（或用户名/密码）
[ ] 冷启动无 cursor，拉全量，显示 1 场真实训练（6 动作、23 组）
[ ] 保存 next_cursor
[ ] 再次启动走增量，不重复
[ ] 训练详情组数、重量、次数与 openGym 一致
[ ] 修改重量/次数后，下一轮同步覆盖旧值
[ ] 删除训练后，收到 delete 并移除本地记录
[ ] has_more=true 时自动翻页
[ ] 403 时提示 CF 配置错误，而不是解析 HTML
[ ] 401 时重新登录/配置
[ ] 400 cursor_invalid 时重新全量
[ ] 单侧训练左右正确显示，组数不重复计算
[ ] 空值显示“未记录”，不显示 0
[ ] CSV 新用户名 locked=false → 首次登录进入设置密码
[ ] 设置密码成功后可正常登录
[ ] CSV locked=true → 登录 423 account_locked
[ ] 手动 CSV locked=false → 下一次登录立即成功
[ ] CSV 第 5 列 true → 登录 must_change_password=true
[ ] 改密码成功后 CSV 第 5 列 false
[ ] 设置页可修改密码：当前密码 + 新密码 + 确认
[ ] 改密码后旧 Token 仍可用；旧密码不能再登录
```

## 11. 账号/密码文件

- 不要在 App 里保存密码哈希或做本地哈希比对。
- 不要把明文密码写进 `yonghu.csv` 或交付目录。
- 用户的 `password_hash` 只在 NAS 的 SQLite 里，scrypt + pepper。
- App 只保存 Bearer + CF 头到 Keychain。
- 修改密码走后端接口；忘记密码用 NAS CLI 重置。

## 12. 相关文件

- [workout-sync-v1.md](./contracts/workout-sync-v1.md)
- [openapi.json](./contracts/openapi.json)
- [APP-LOGIN.md](./APP-LOGIN.md)
- [PASSWORD-CHANGES-HANDOFF.md](./PASSWORD-CHANGES-HANDOFF.md)
- [PUBLIC-ACCESS.md](./PUBLIC-ACCESS.md)
- [TEST-REPORT.md](./TEST-REPORT.md)

后端代码：

- `whalebrain/auth.py`：密码登录、锁定
- `whalebrain/cfaccess.py`：CF 头下发
- `whalebrain/adapter.py`：openGym 同步
- `whalebrain/repository.py`：API 读模型/游标
- `whalebrain/main.py`：API 路由
- `tests/`：49 个测试
