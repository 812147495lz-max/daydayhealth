# WhaleBrain Workout Sync API v1

面向 iPhone App 的只读训练同步契约。除特别说明外，本文件中的字段名、类型和语义均为 **v1 冻结契约**，不得重命名。

- 服务：WhaleBrain（FastAPI + SQLite + 独立 openGym Sync Worker）
- 数据源：openGym 的 `state-*.json`（只读）
- 机器可读规范：[openapi.json](./openapi.json)
- JSON 示例：[examples/](./examples/)

---

## 1. 当前部署地址

| 用途 | 地址 |
|---|---|
| 公网 HTTPS（固定域名） | `https://brain.assummarry.top` |
| 局域网（iPhone 与 NAS 同一网络） | `http://192.168.0.46:18090` |
| NAS 本机 | `http://127.0.0.1:18090` |
| 健康检查 | `GET /healthz`（公网需 Access Service Token） |
| OpenAPI | `GET /openapi.json`（公网需 Access Service Token） |

> 公网入口使用现有 Cloudflare 命名隧道 `opengym-tunnel` 的
> `brain.assummarry.top`，并启用 Cloudflare Access Service Token；临时 Quick
> Tunnel 已移除。配置见 [../PUBLIC-ACCESS.md](../PUBLIC-ACCESS.md)。
> App 首次密码登录见 [../APP-LOGIN.md](../APP-LOGIN.md)。
>
> 公网 HTTPS 不需要 ATS 明文例外；仅当直连局域网 `http://192.168.0.46:18090`
> 时才需要 ATS/本地网络配置。

---

## 2. 认证

所有训练数据接口都必须携带 Bearer Token：

```http
Authorization: Bearer wb_xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx
```

- Token 由运营者在 WhaleBrain 容器内通过 CLI 创建；服务端只保存 SHA-256 摘要，**明文只在创建时显示一次**。
- Token 属于某个 WhaleBrain 用户；该用户通过显式映射表关联一个或多个 openGym 用户。
- 不支持 cookie、query token、匿名访问。
- 不要把 Token 放在 URL、日志或 App 源码里；iPhone 端应存入 Keychain。
- 认证失败返回 `401`，并带 `WWW-Authenticate: Bearer realm="whalebrain"`。

> 如果部署启用了 Cloudflare Access Service Token，App 还必须额外发送
> `CF-Access-Client-Id` 和 `CF-Access-Client-Secret`。这两个头由 Cloudflare
> 在边缘校验，不进入 WhaleBrain；配置见
> [../PUBLIC-ACCESS.md](../PUBLIC-ACCESS.md)。

### 2.1 Token 管理（运营者）

```bash
# 在仓库目录执行；容器名以实际部署为准
docker exec whalebrain-api python -m whalebrain.cli create-user --username alice
docker exec whalebrain-api python -m whalebrain.cli create-token --username alice --label iphone
docker exec whalebrain-api python -m whalebrain.cli map \
  --opengym-user-id <state-文件名中的用户ID> --username alice
docker exec whalebrain-api python -m whalebrain.cli status
```

openGym 用户 ID 来自 `state-<user-id>.json` 的文件名，例如
`state-1frksthwOEG8QMOh.json` → `1frksthwOEG8QMOh`。**不会**读取 openGym 的
`db.json`、`secret`、`vapid.json` 或任何密码/passkey 数据。

### 2.2 密码登录换取 Bearer Token（可选）

App 可以只在首次让用户输入密码，由服务端换取长 Token；之后 App 把 Token
存进 Keychain，不再让用户输入长串。

```http
POST https://login.assummarry.top/api/v1/auth/login
Content-Type: application/json
```

登录域名在 Cloudflare Access 侧是 Bypass，**不需要** CF 头；它只允许登录和
`/healthz`，其他路径在 NAS 返回 404。

请求：

```json
{
  "username": "assummarry",
  "password": "<your-password>",
  "device_name": "iphone"
}
```

响应 `200`：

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

`must_change_password=true` 时 App 必须进入“修改密码”页面；改成功后清除该标记。
`last_login_at` 是**本次登录之前**的上一次成功登录时间；首次登录为 `null`。
`anomaly` 为 `true` 时，`anomaly_reasons` 可能包含 `failed_attempts`（最近 24h 有
密码失败）或 `ip_changed`（与上次成功 IP 不在同一 /16 或 /48 网段）。

App 将 token + CF 两个值存 Keychain；`last_login_*` / `anomaly` 只用于显示。之后所有 `/api/v1/workouts/...` 请求使用：

```http
Authorization: Bearer <token>
CF-Access-Client-Id: <cf_access_client_id>
CF-Access-Client-Secret: <cf_access_client_secret>
```

规则：

- 密码使用 scrypt + 服务端 pepper 存储，不保存明文。
- 登录前先读取 NAS 上的 `yonghu.csv` 第一列白名单；用户名不在白名单中直接
  返回 `401 invalid_credentials`，不会进入密码校验。
- CSV 为 6 列：
  `username,opengym_name,last_login_at,anomaly,locked,reset_password`
- `locked=true` 时登录返回 `423 account_locked`；手动改成 `false` 立即解锁。
- 数据库里没有密码哈希时，登录返回
  `409 password_setup_required`；App 进入首次设置密码流程（见 2.3）。
- `reset_password=true` 时，密码校验成功后返回
  `200 must_change_password=true`，App 必须要求改密码。
- 数据库已有密码哈希时才校验密码；CSV 不再有 `password_set` 列。
- 登录失败 5 次后，后端把 CSV 第 5 列 `locked` 写成 `true`；手动改成
  `false` 立即解锁（无需重启）。
- 锁定只影响密码登录；**已经签发的 Bearer Token 不受影响**，已登录设备继续同步。
- 其他 IP/其他网络不会被这一次锁定影响。
- 运营者可在 NAS 本地立即解锁：
  `docker exec whalebrain-api python -m whalebrain.cli unlock --username assummarry`
- 登录域名 `login.assummarry.top` 在 Cloudflare Access 侧 Bypass；数据域名
  `brain.assummarry.top` 仍是 Service Auth。
- 登录成功时 NAS 才会返回 CF 头；失败/锁定不会返回。
- 登录响应带 `Cache-Control: no-store`；不要记录密码、CF Secret 或 Token。
- 如果登录域名未配置，也可以从 `brain` 域名带 CF 头登录，但响应不会下发
  CF 字段；App 应使用 `login` 域名。

错误：

| HTTP | code | 说明 |
|---|---|---|
| 401 | `invalid_credentials` | 用户名或密码错误 |
| 429 | `locked` | 5 次失败，`Retry-After` 秒数后重试 |
| 422 | 校验错误 | 字段格式不合法 |
| 409 | `password_setup_required` | 白名单用户尚未设置密码 |
| 423 | `account_locked` | CSV `locked=true`，手动改 `false` 解锁 |
| 409 | `opengym_user_not_found` | CSV 第 2 列名字在 openGym 快照里不存在 |
| 409 | `opengym_id_already_mapped` | 该 openGym 用户已映射到别的账户 |
| 503 | `whitelist_unavailable` | 白名单文件不可读/不存在 |
| 404 | `not_found` | 在 login 域名上访问了非登录路径 |

示例：[login-request.json](./examples/login-request.json)、
[login-response.json](./examples/login-response.json)、
[error-locked.json](./examples/error-locked.json)。

### 2.3 首次设置密码

```http
POST https://login.assummarry.top/api/v1/auth/setup-password
Content-Type: application/json
```

```json
{
  "username": "new-user",
  "new_password": "至少 8 位",
  "device_name": "iphone"
}
```

- 仅当用户名在 `yonghu.csv`、`locked=false`、且数据库还没有密码时允许。
- 会创建 WhaleBrain 用户（如果不存在）并写入 scrypt + pepper 哈希。
- 按 CSV 第 2 列 `opengym_name` 自动映射到 openGym 用户。
- 成功后返回与登录相同的 `token` + CF 字段，并回写 CSV：
  `locked=false`、`reset_password=false`、上次登录时间。
- 第 2 列为空时只创建账号，不映射，数据为空。
- 已设置密码再次调用返回 `409 password_already_set`。
- openGym 名字未知时返回 `409 opengym_user_not_found`。

### 2.4 修改密码

```http
POST /api/v1/auth/change-password
Authorization: Bearer <token>
CF-Access-Client-Id: <client-id>
CF-Access-Client-Secret: <client-secret>
Content-Type: application/json
```

```json
{
  "current_password": "旧密码",
  "new_password": "新密码，至少 8 位"
}
```

成功：

```json
{"changed": true}
```

规则：

- 必须带有效 Bearer；公共域名下还必须带 CF 头。
- 必须提供当前密码；只拿到 Bearer 不能直接改密码。
- 新密码至少 8 位，scrypt + pepper 存储，不保存明文。
- 修改密码**不会吊销已有 Bearer Token**；已登录设备继续同步。
  如果怀疑 Token 泄露，需要运营者另行吊销。
- 忘记密码不能用此接口；用 NAS 上现有 CLI 重置：
  `docker exec -it whalebrain-api python -m whalebrain.cli set-password --username assummarry`

错误：

| HTTP | code | 说明 |
|---|---|---|
| 401 | `invalid_credentials` | 当前密码错误，或 Bearer 无效 |
| 409 | `password_not_set` | 用户没有配置密码 |
| 422 | 校验错误 | 新密码少于 8 位 |

示例：[change-password-request.json](./examples/change-password-request.json)、
[change-password-response.json](./examples/change-password-response.json)。

---

## 3. 接口

### 3.1 读取训练变更

```http
GET /api/v1/workouts/sync?cursor=&limit=100
```

| 参数 | 类型 | 必填 | 说明 |
|---|---|---|---|
| `cursor` | string | 否 | 上一页返回的 `next_cursor`。省略或传空字符串表示**全量初始化**。 |
| `limit` | integer | 否 | 每页最多变更数，默认 `100`，范围 `1..500`。越界返回 `422`。 |

请求头：

```http
Authorization: Bearer <token>
Accept: application/json
```

成功响应 `200`：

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

顶层字段：

| 字段 | 类型 | 说明 |
|---|---|---|
| `schema_version` | integer | 固定为 `1`。 |
| `next_cursor` | string | 不透明游标；下次请求原样回传。 |
| `has_more` | boolean | 为 `true` 时立即用 `next_cursor` 继续请求。 |
| `changes` | array | 本页变更，按服务端顺序。 |

### 3.2 变更对象

`op = "upsert"`：

```json
{
  "op": "upsert",
  "workout_id": "wb_123",
  "workout": { "...": "Workout 对象" }
}
```

`op = "delete"`：

```json
{
  "op": "delete",
  "workout_id": "wb_123",
  "workout": null
}
```

- `workout_id` 在同一 WhaleBrain 部署内全局稳定；同一场训练被修改后 ID 不变。
- 客户端应以 `workout_id` 为主键执行幂等 upsert / delete。
- `workout.id` 与 `workout_id` 相同。

### 3.3 Workout 对象

| 字段 | 类型 | 说明 |
|---|---|---|
| `id` | string | WhaleBrain 稳定 ID，形如 `wb_<24 hex>`。 |
| `source` | string | 固定 `"opengym"`。 |
| `source_id` | string | openGym 原始训练 ID，**原样保留**。 |
| `date` | string \| null | openGym 本地日期 `YYYY-MM-DD`；源缺失时为 `null`。 |
| `started_at` | string \| null | UTC ISO 8601，秒精度，`Z` 结尾。 |
| `ended_at` | string \| null | UTC ISO 8601，秒精度，`Z` 结尾。 |
| `name` | string | 训练名；源缺失时回退为 `"Workout"`。 |
| `exercises` | array | 按 openGym 记录顺序。 |

### 3.4 Exercise 对象

| 字段 | 类型 | 说明 |
|---|---|---|
| `id` | string | openGym 动作 ID，如 `"0025"`。 |
| `name` | string | 动作显示名；来自 openGym 动作目录，`customEx` 优先。 |
| `sets` | array | 已记录组；按 openGym 顺序。 |

### 3.5 Set 对象

| 字段 | 类型 | 说明 |
|---|---|---|
| `index` | integer | 从 1 开始的 openGym 组序号。未完成的计划组会被省略，因此序号可能不连续。 |
| `weight_kg` | number \| null | 统一为 kg。openGym 单位是 lb 时按 `lb × 0.45359237` 转换，保留 4 位小数。缺失为 `null`，`0` 会原样保留。 |
| `reps` | number \| null | 次数；缺失为 `null`。 |
| `seconds` | number \| null | 计时组秒数；非计时组为 `null`。 |
| `rpe` | number \| null | RPE；缺失为 `null`。 |
| `rir` | number \| null | RIR；缺失为 `null`。 |
| `warmup` | boolean | 是否热身组。 |
| `side` | `"left"` \| `"right"` | **仅单侧训练出现**；双侧组不返回该字段。见 3.6。 |

`null` 表示 openGym 没有记录该值；服务端不会用 `0` 或猜测值填充缺失数据。

### 3.6 单侧训练

openGym 单侧组在源数据中形如：

```json
{
  "done": true,
  "sides": {
    "L": { "w": 10, "r": 12, "done": true },
    "R": { "w": 12, "r": 10, "done": true }
  }
}
```

v1 返回两条 set，共用同一个 `index`，并增加可选字段 `side`：

```json
[
  { "index": 1, "weight_kg": 10, "reps": 12, "seconds": null, "rpe": null, "rir": null, "warmup": false, "side": "left" },
  { "index": 1, "weight_kg": 12, "reps": 10, "seconds": null, "rpe": null, "rir": null, "warmup": false, "side": "right" }
]
```

- 统计“组数”时按 **exercise 内不同 `index` 的数量**计算，而不是 `sets.count`。
- `side` 是本契约唯一的附加字段；其他字段名严格遵循 v1。
- 只有实际完成的单侧（`done=true`）才会出现；未完成侧省略。

### 3.7 同步状态（可选，运营/调试）

```http
GET /api/v1/sync/status
Authorization: Bearer <token>
```

只返回当前用户被映射的 openGym 源的同步状态，不包含训练明细和任何凭据：

```json
{
  "schema_version": 1,
  "worker_last_cycle_at": "2026-11-04T03:27:14Z",
  "worker_last_success_at": "2026-11-04T03:27:14Z",
  "sources": [
    {
      "opengym_user_id": "1frksthwOEG8QMOh",
      "last_attempt_at": "2026-11-04T03:27:14Z",
      "last_success_at": "2026-11-04T03:27:14Z",
      "last_error": null,
      "workouts": 1,
      "deleted": 0
    }
  ]
}
```

---

## 4. 全量初始化与增量同步

### 4.1 首次/无游标：全量初始化

```http
GET /api/v1/workouts/sync
```

- 返回当前用户全部**未删除**训练，每个都是 `op: "upsert"`。
- 全量初始化**不会**返回 `delete`；App 在开始全量同步时应清空本地训练缓存，或至少以服务端返回集合为准。
- 完成最后一页后，`next_cursor` 自动切换为增量游标；下一次请求只返回之后的变更。
- 若第一页就没有数据，`next_cursor` 仍是可用的增量游标。

### 4.2 增量

```http
GET /api/v1/workouts/sync?cursor=<next_cursor>
```

- 只返回该游标之后的变更。
- 同一训练在一页内被多次修改时，服务端可能折叠为一条最新的 `upsert`。
- 删除后重新恢复的训练会以 `upsert` 再次出现。

### 4.3 分页

```text
cursor = null
repeat:
    response = GET /api/v1/workouts/sync?cursor=cursor&limit=100
    apply(response.changes)          # 在本地事务中
    persist(response.next_cursor)
    cursor = response.next_cursor
until response.has_more == false
```

- `has_more=true` 时必须继续请求，直到 `false` 才算本轮同步完成。
- 建议每页应用成功后再持久化 `next_cursor`；若中途崩溃，重放同一页是幂等的。
- 不要解析 `next_cursor` 的内部结构，也不要跨用户复用。

---

## 5. 游标规则

- `cursor` 是 **不透明**、HMAC 签名的字符串。
- 游标绑定认证用户；把 A 用户的游标给 B 用户使用会返回 `400 cursor_invalid`。
- 以下情况返回 `400`，错误码 `cursor_invalid`：
  - 格式错误、被篡改、签名不匹配；
  - 属于其他用户；
  - 引用的变更序号超出当前数据库（例如数据库被恢复/重建）；
  - 内部字段非法。
- 当前版本**不主动使游标过期**，变更日志长期保留。若数据库被重置，旧游标会失效，App 应丢弃本地游标并重新做一次全量初始化。
- `cursor=`（空字符串）等同于不传，执行全量初始化。

---

## 6. 删除规则

服务端只有在 openGym 源数据中看到**显式删除墓碑**时才删除：

```json
{
  "deleted": {
    "workouts": { "w_456": 1793786500000 }
  }
}
```

行为：

1. 对应 WhaleBrain 训练被标记删除，组/动作明细清理；
2. 追加一条 `op: "delete"` 变更，`workout` 为 `null`；
3. 之后的增量同步会把它推送给 App；
4. 后续全量初始化不再包含该训练；
5. 重复同步不会重复发 delete；
6. 如果同一 `source_id` 又出现在 `workouts` 中，则恢复为 `upsert`。

安全约束：

- 源文件**读取失败、损坏、被清空、暂时不可读、正在写入**时，服务端**不会**把任何训练判定为删除。
- 训练从 `workouts` 消失但**没有**墓碑时，服务端保留旧记录（仅在日志中警告），避免误删。
- 源目录整体不可用时，同样不删除任何记录。

App 收到 delete 后应按 `workout_id` 删除本地记录；本地不存在时视为成功。

---

## 7. 错误码

所有业务错误响应体：

```json
{
  "error": {
    "code": "cursor_invalid",
    "message": "The supplied cursor is invalid or no longer usable."
  }
}
```

| HTTP | `code` | 触发条件 | 客户端处理 |
|---|---|---|---|
| 400 | `cursor_invalid` | 游标损坏/过期/跨用户/数据库重置 | 丢弃游标，清空或校准本地缓存，重新全量初始化 |
| 401 | `unauthorized` | 缺少、格式错误、未知、已撤销 Token | 停止同步，提示重新配置 Token；不要重试死循环 |
| 422 | FastAPI 校验错误 | `limit` 不在 1..500 等 | 修正请求参数 |
| 500 | `internal_error` | 服务端未预期错误 | 指数退避重试；持续失败时提示用户 |

- 未认证请求即使同时带了坏游标，也先返回 `401`。
- 401 响应头包含 `WWW-Authenticate: Bearer realm="whalebrain"`。
- 错误响应不会包含训练数据或其他用户信息。

---

## 8. openGym → v1 字段映射

| openGym `state-*.json` | v1 字段 | 处理 |
|---|---|---|
| `workouts[].id` | `workout.source_id` | 原样保留 |
| `workouts[].id` + 用户 | `workout.id` | 确定性哈希，修改后不变 |
| `workouts[].d` | `workout.date` | `YYYY-MM-DD`；无效时用 `started_at` 日期，仍无则 `null` |
| `workouts[].start` / `end` | `started_at` / `ended_at` | epoch ms → UTC ISO 8601，秒精度 |
| `workouts[].name` | `workout.name` | 缺失回退 `"Workout"` |
| `entries[].id` | `exercises[].id` | 字符串 |
| 动作目录 / `customEx` | `exercises[].name` | `customEx` 优先；否则按 state 的 `lang` 取 openGym 目录名 |
| `entries[].sets[].w` | `sets[].weight_kg` | `unit=lb` 时换算 kg；缺失 `null`；`0` 保留 |
| `entries[].sets[].r` | `sets[].reps` | 缺失 `null` |
| `entries[].sets[].sec` | `sets[].seconds` | 缺失 `null` |
| `entries[].sets[].rpe` | `sets[].rpe` | 缺失 `null` |
| `entries[].sets[].rir` | `sets[].rir` | 缺失 `null` |
| `phase="warmup"` / `warmup=true` | `sets[].warmup` | 布尔 |
| `sets[].sides.L/R` | `side: "left"/"right"` | 单侧组拆为两条，共享 `index` |
| `sets[].done=false` | 不输出 | 未完成的计划组不伪造为已完成 |
| `deleted.workouts` | `op: "delete"` | 显式墓碑才删除 |

单位：

- `state.unit` 为 `lb`/`lbs` 时，所有 `w` 按 `1 lb = 0.45359237 kg` 换算；
- 其余按 kg 处理；
- 服务端输出统一为 kg，不提供 lb 字段。

时间：

- `started_at` / `ended_at` 使用 UTC，`YYYY-MM-DDTHH:MM:SSZ`；
- `date` 保留 openGym 的本地训练日期，不做时区换算。

---

## 9. 服务端同步机制（实现说明）

- Worker 默认每 **60 秒**轮询 `OPENGYM_DATA_DIR/state-*.json`。
- 只处理文件名匹配 `state-<user-id>.json` 的文件；忽略 `db.json`、`secret`、`vapid.json`、`audit.log`、`.bak` 等。
- 通过 `opengym_user_map` 显式映射用户；未映射用户只记录状态，不导入，不猜测到其他用户。
- 读取时校验文件稳定（读取前后 inode/size/mtime 一致），失败重试；失败绝不触发删除。
- 首次全量导入；之后按文件内容哈希与训练内容哈希跳过未变化数据。
- 每场训练及其 exercises/sets 在**单个 SQLite 事务**中提交，并同时追加变更记录；失败整体回滚。
- 内容未变化不产生新记录、不产生新变更。
- 修改覆盖旧版本，`workout_id`/`source_id` 不变。
- Worker 重启后从 SQLite 恢复 `last_file_hash`/变更序号，继续增量同步。
- 同步失败按 5s/10s/20s/60s 退避重试；状态、错误和最近成功时间写入 `sync_state`/`sync_runs`，可通过 `/api/v1/sync/status` 查看。

安全：

- Worker 只以只读方式挂载 openGym 数据卷；
- Worker 以非 root（uid 984）运行；openGym 的 `db.json`、`secret`、`vapid.json` 为 `0600 root`，即使目录被只读挂载也无法读取；
- 解析器只访问 `workouts`、`deleted.workouts`、`unit`、`lang`、`customEx` 字段；
- 不读取、不记录、不返回密码、哈希、Token、passkey、VAPID 私钥等认证数据。

---

## 10. 调用示例

### 10.1 全量初始化

```bash
curl -sS \
  -H "Authorization: Bearer $WB_TOKEN" \
  "http://192.168.0.46:18090/api/v1/workouts/sync?limit=100"
```

### 10.2 增量

```bash
curl -sS \
  -H "Authorization: Bearer $WB_TOKEN" \
  "http://192.168.0.46:18090/api/v1/workouts/sync?cursor=$NEXT_CURSOR&limit=100"
```

### 10.3 分页循环（shell 伪代码）

```bash
cursor=""
while :; do
  if [ -z "$cursor" ]; then
    resp=$(curl -sS -H "Authorization: Bearer $WB_TOKEN" \
      "http://192.168.0.46:18090/api/v1/workouts/sync?limit=100")
  else
    resp=$(curl -sS -H "Authorization: Bearer $WB_TOKEN" \
      "http://192.168.0.46:18090/api/v1/workouts/sync?cursor=$cursor&limit=100")
  fi
  echo "$resp" | jq -c '.changes[]'
  cursor=$(echo "$resp" | jq -r '.next_cursor')
  [ "$(echo "$resp" | jq -r '.has_more')" = "true" ] || break
done
echo "persist cursor: $cursor"
```

### 10.4 错误示例

401：

```http
HTTP/1.1 401 Unauthorized
WWW-Authenticate: Bearer realm="whalebrain"
Content-Type: application/json

{"error":{"code":"unauthorized","message":"Missing or invalid bearer token."}}
```

400：

```http
HTTP/1.1 400 Bad Request
Content-Type: application/json

{"error":{"code":"cursor_invalid","message":"The supplied cursor is invalid or no longer usable."}}
```

### 10.5 完整示例文件

- [initial-response.json](./examples/initial-response.json)
- [incremental-upsert.json](./examples/incremental-upsert.json)
- [pagination-page-1.json](./examples/pagination-page-1.json)（`has_more=true`）
- [delete-response.json](./examples/delete-response.json)
- [unilateral-sets.json](./examples/unilateral-sets.json)
- [error-unauthorized.json](./examples/error-unauthorized.json)
- [error-cursor-invalid.json](./examples/error-cursor-invalid.json)

---

## 11. iPhone 实现注意事项

1. **Base URL / ATS**
   - 优先使用公网 HTTPS `https://brain.assummarry.top`，iOS 不需要 ATS 例外。
   - 若直连局域网 `http://192.168.0.46:18090`，需在 `Info.plist` 增加仅针对该 IP 的 `NSAppTransportSecurity` 例外；iOS 14+ 还需 `NSLocalNetworkUsageDescription`。
2. **Token**
   - 存 Keychain，不写 `UserDefaults`、不打印日志。
   - 首次可调用 `POST /api/v1/auth/login` 用密码换取 Token；之后只用 Token。
   - 收到 `423 account_locked` 时不要重试；等运营者把 CSV `locked` 改 `false`。
   - 收到 `429 locked` 时尊重 `Retry-After`，不要循环重试。
3. **游标**
   - 存 Keychain 或受保护的本地存储；在成功应用一页后再保存。
   - 不要把游标当 JSON 解析，不要跨用户/跨环境复用。
4. **应用变更**
   - 以 `workout_id` 为主键；`upsert` 全量替换该训练的 exercises/sets；`delete` 删除本地记录。
   - 建议在本地数据库事务中应用一页，确保不出现半场训练。
   - 服务端会重发/折叠变更，App 必须幂等。
5. **全量初始化**
   - 无游标时先清空/校准本地训练缓存，再应用所有 `upsert`；全量初始化不发送 delete。
6. **轮询**
   - 前台每 60 秒同步一次，或在保存训练后主动拉取；`has_more=true` 时连续拉完。
7. **错误**
   - `401`：停止同步并提示重新配置 Token。
   - `400 cursor_invalid`：丢弃游标，清空/校准本地缓存，重新全量初始化。
   - 网络错误：指数退避重试，不要丢弃已保存的游标。
8. **单侧训练**
   - 按 `index` 分组；`side` 存在时分别显示左/右，组数按不同 `index` 计。
9. **空值**
   - `weight_kg`/`reps`/`seconds`/`rpe`/`rir` 为 `null` 时显示“未记录”，不要显示 0。

---

## 12. 兼容性与版本

- 本契约为 `schema_version: 1`。
- 服务端不会在同一 v1 路径下重命名字段；新增可选字段（如 `side`）会保持向后兼容。
- OpenAPI 文档：`GET /openapi.json` 或 [openapi.json](./openapi.json)。
- 任何破坏性变更必须发布新路径（例如 `/api/v2/...`）或显式提升 `schema_version`。
