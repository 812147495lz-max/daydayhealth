# 密码相关改动 — 前端交接

更新时间：2026-11-04  
适用：WhaleBrain iPhone App（单人使用，不对外分发）

本文只讲**密码登录、修改密码、CF 头获取**。训练数据契约见
`contracts/workout-sync-v1.md`，整体架构见 `FRONTEND-HANDOFF.md`。

---

## 1. 当前后端状态

| 项 | 状态 |
|---|---|
| 密码登录接口 | ✅ 已实现 |
| 修改密码接口 | ✅ 已实现 |
| 首次设置密码接口 | ✅ 已实现 |
| 强制重置密码标记 | ✅ CSV 第 5 列 |
| `login.assummarry.top` 登录域名 | ✅ 已配置（Access Bypass） |
| `brain.assummarry.top` 数据域名 | ✅ 已配置（Access Service Auth） |
| NAS 上 CF 头下发配置 | ⏳ 还需要运营者执行 `set-cf-access` |
| 注册接口 | ❌ 不存在，也不要做 |
| 上次登录/异常登录字段 | ✅ 已实现，登录响应返回 |
| `yonghu.csv` | ✅ 仅用户名白名单 + 上次登录 + 异常，无密码 |
| 用户名白名单 | ✅ 后端登录前先比对 CSV 第一列 |

地址：

```text
登录：https://login.assummarry.top
数据：https://brain.assummarry.top
```

---

## 2. 登录流程（首次）

### 2.1 请求

```http
POST https://login.assummarry.top/api/v1/auth/login
Content-Type: application/json
```

**不要带 CF 头。** 这个域名是 Access Bypass，专门给登录用。

```json
{
  "username": "assummarry",
  "password": "用户输入的密码",
  "device_name": "iphone"
}
```

### 2.2 成功响应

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

App 必须把 token + CF 两个值存 Keychain；`last_login_*` / `anomaly` 用于显示：

```text
token
cf_access_client_id
cf_access_client_secret
```

### 2.3 如果 `cf_access_*` 是 null

说明 NAS 还没有执行：

```bash
docker exec -it whalebrain-api python -m whalebrain.cli set-cf-access \
  --client-id '<Cloudflare Client ID>'
docker restart whalebrain-api
```

前端处理：

- 提示“服务端 Access 配置未完成，请联系管理员”；
- **不要**用 null 去请求数据接口；
- 不要自己硬编码 CF 头。

### 2.4 白名单 `yonghu.csv`

NAS 文件：

```text
/vol1/1000/docker/yonghu.csv
```

```csv
username,opengym_name,last_login_at,anomaly,locked,reset_password
assummarry,assummarry,2026-11-05T05:52:03Z,false,false,false
feitian,feitian,,false,false,false
```

登录顺序：

1. 读取第一列白名单；
2. 用户名不在名单 → 401，不再校验密码；
3. `locked=true` → 423 `account_locked`，任何 IP 都不能登录；
4. 数据库里没有密码哈希 → 409 `password_setup_required`，App 进入首次设置；
5. 数据库里有密码哈希 → 校验密码；
6. 成功后回写第 3 列（上次登录）、第 4 列（异常）、第 5/6 列状态；
7. 第 6 列 `reset_password=true` → 登录返回 `must_change_password=true`。

- 第 2 列：openGym 显示名，后端解析到实际随机 ID。
- 第 5 列：是否锁定；`true` 禁止登录，手动改成 `false` **立即解锁**。
- 第 6 列：是否强制重置；改成 `true` 后，下次登录必须改密码。
- 首次登录不看“已设密码”列，而是看数据库里有没有密码哈希。
- 首次设置密码时自动按第 2 列映射 openGym 用户。
- 第 2 列名字找不到 → 409 `opengym_user_not_found`。
- 文件不含密码；密码只在 SQLite 中做 scrypt + pepper 哈希。
- 文件缺失/不可读 → 503 `whitelist_unavailable`。

异常原因：

- `failed_attempts`：最近 24h 有密码错误；
- `ip_changed`：与上次成功 IP 不在同一 /16 或 /48 网段。

### 2.5 首次设置密码与强制重置

首次设置：

```http
POST https://login.assummarry.top/api/v1/auth/setup-password
```

```json
{"username":"h-h","new_password":"至少 8 位","device_name":"iphone"}
```

- 仅数据库里还没有密码、且 CSV `locked=false` 的用户可以调用；
- 成功返回 token + CF 字段，CSV 第 4 列变 true、第 5 列变 false；
- 再次调用 409 `password_already_set`。

强制重置：

- 运营者把 CSV 第 5 列改成 `true`；
- 用户用旧密码登录，返回 `must_change_password=true`；
- App 必须调用 `POST /api/v1/auth/change-password`；
- 成功后 CSV 第 5 列自动变回 `false`。
- 这是 App 强制流程；旧密码在改之前仍有效，但 App 不应放行主界面。

### 2.5.1 客户端不得本地锁定

前端**不要**保存 `lockUntil`、`retryAfter` 或做倒计时，也不要因为上一次
429/423 把“登录并同步”按钮禁用。

正确规则：

- 每次用户点击登录，都真实调用 `/api/v1/auth/login`；
- 423 `account_locked`：显示“账号已锁定，请管理员把 CSV locked 改成 false”；
- 429 `locked`：显示“尝试次数过多”，可以展示 `Retry-After`，但按钮仍然可点；
- 后端说解锁就解锁；前端不自己判断“还要等多久”；
- 如果旧版本已经存了本地锁，升级后要清除这个 key，或让用户重开 App。

后端锁的来源只有两个：

1. `yonghu.csv` 第 4 列 `locked=true`；
2. 连续 5 次密码错误后，后端自动写 `locked=true`。

手动把 `locked` 改成 `false`，后端立即解锁；前端不需要重启或等待。

### 2.6 登录错误

| HTTP | code | UI |
|---|---|---|
| 401 | `invalid_credentials` | “账号或密码错误” |
| 423 | `account_locked` | “账号已锁定”；运营者把 CSV locked 改 false 后立即重试 |
| 429 | `locked` | 5 次失败；“尝试次数过多”；运营者把 CSV locked 改 false 可立即解锁 |
| 422 | 校验错误 | 检查输入 |
| 403 | Cloudflare HTML | 登录域名 Bypass 没生效；提示联系管理员，不要解析 HTML |
| 404 | `not_found` | 登录路径不对 |
| 409 | `password_setup_required` | 首次登录，先设置密码 |
| 423 | `account_locked` | CSV locked=true，运营者改 false 解锁 |
| 409 | `password_already_set` | 已经设置过密码 |
| 503 | `whitelist_unavailable` | 白名单文件缺失/不可读 |

---

## 3. 数据请求（登录之后）

```http
GET https://brain.assummarry.top/api/v1/workouts/sync?limit=100
Authorization: Bearer <token>
CF-Access-Client-Id: <cf_access_client_id>
CF-Access-Client-Secret: <cf_access_client_secret>
```

三个值都来自 Keychain，缺一不可：

- 缺 CF 头 → Cloudflare 403；
- 缺 Bearer/旧 Token → 401；
- `400 cursor_invalid` → 清空游标，重新全量；
- `429` 是登录锁定，不是同步接口常态。

同步算法以 `FRONTEND-HANDOFF.md` 为准：全量无 cursor、`has_more` 循环、按
`workout_id` 幂等 upsert/delete、单侧 `side`、缺失 null。

---

## 4. 修改密码（App 内）

### 4.1 接口

```http
POST https://brain.assummarry.top/api/v1/auth/change-password
Authorization: Bearer <token>
CF-Access-Client-Id: <cf_access_client_id>
CF-Access-Client-Secret: <cf_access_client_secret>
Content-Type: application/json
```

必须同时有 Bearer + CF 头。登录域名 `login` 只用于登录，不能用于改密码（会 404）。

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

### 4.2 规则

- 必须输入当前密码；只有 Token 不能改密码。
- 新密码至少 8 位；后端会校验。
- 密码由后端 scrypt + pepper 存储，不存明文。
- **修改密码不会吊销已有 Bearer Token**；当前设备和其他已登录设备继续有效。
- 如果怀疑 Token 泄露，需要运营者在 NAS 上单独吊销；前端不做。
- 忘记密码没有 App 内找回流程；只能让运营者在 NAS 用现有 CLI 重置：

```bash
docker exec -it whalebrain-api python -m whalebrain.cli set-password \
  --username assummarry
```

### 4.3 错误

| HTTP | code | UI |
|---|---|---|
| 200 | — | 修改成功；清空输入框；提示“密码已修改” |
| 401 | `invalid_credentials` | “当前密码错误”或 Token 失效；Token 失效则回登录 |
| 409 | `password_not_set` | “账号还没有设置密码，请联系管理员” |
| 422 | 校验错误 | 新密码太短/格式不对 |
| 403 | Cloudflare HTML | CF 头缺失/错误，提示配置问题 |

### 4.4 UI

设置页：

```text
账号：assummarry
[修改密码]
[退出登录]
```

修改密码页：

```text
当前密码
新密码（至少 8 位）
确认新密码
[保存]
[取消]
```

前端校验：

- 两次新密码一致；
- 新密码长度 ≥ 8；
- 不要在前端做“旧密码哈希比对”；
- 不要把密码写入日志、UserDefaults、CSV。

---

## 5. Keychain 建议

保存：

```text
whalebrain.bearer_token
whalebrain.cf_access_client_id
whalebrain.cf_access_client_secret
whalebrain.username
```

- 使用 Keychain，`kSecAttrAccessibleWhenUnlockedThisDeviceOnly` 或更严格；
- 不要存密码；
- 不要存密码哈希；
- 不要存到 UserDefaults；
- 退出登录时清空这些 Keychain 项，但不要删除本地训练缓存（除非产品要求）。

---

## 6. 登录状态机

```text
未配置
  → 缺 token / CF 头 → 显示登录页

已登录
  → 有 token + CF 头

同步遇到 401
  → 清 token → 登录页

同步遇到 403
  → 不要清 token；提示 CF 配置问题
  → 检查 Keychain 里 cf_access_* 是否存在/是否正确

登录返回 429
  → 显示 Retry-After，不要循环请求

登录返回 200 但 cf_access_* = null
  → 不要进入主界面；提示服务端未完成 Access 配置

修改密码 200
  → 保持当前登录，提示成功

修改密码 401
  → 若提示当前密码错误，停留在页面
  → 若 Bearer 失效，清 token 回登录
```

---

## 7. 绝对不要做

1. 不要做注册页面/注册 API 调用；没有这个接口。
2. 不要做“忘记密码”自助重置；没有这个接口。
3. 不要在 App 里保存明文密码。
4. 不要在 App 里保存密码哈希或本地比对。
5. `yonghu.csv` 不含密码；不要往里面写明文密码，也不要用它做 App 认证。
6. 不要把 CF Secret、Bearer、密码写进日志/截图/源码。
7. 不要直接请求 openGym、NAS `18080` 或 `/data`。
8. 不要用 `login.assummarry.top` 访问训练数据（会被 404）。

---

## 8. 测试清单

```text
[ ] 在 CSV 加新用户名，locked=false
[ ] 首次登录该用户名 → 409 password_setup_required
[ ] 设置密码 → 200，数据库有密码哈希
[ ] 再次设置密码 → 409 password_already_set
[ ] 首次登录：输入 assummarry + 密码 → 200
[ ] 响应里有 token / cf_access_client_id / cf_access_client_secret
[ ] 三个值写入 Keychain
[ ] 冷启动后能自动读取 Keychain，不要求再输密码
[ ] 数据请求带三个头 → 200
[ ] 去掉 CF 头 → 403，UI 提示配置问题而不是“密码错误”
[ ] 去掉 Bearer → 401，清 token 回登录
[ ] 错误密码 → 401
[ ] 连续 5 次错误 → 429，显示 Retry-After
[ ] 修改密码：当前密码 + 新密码 → 200
[ ] 修改后当前 Token 仍能拉数据
[ ] 退出登录再登录：旧密码失败，新密码成功
[ ] 新密码少于 8 位 → 422
[ ] 不输入当前密码 → 401/422
[ ] CSV locked=true → 登录 423 account_locked
[ ] 手动 CSV locked=false → 下一次登录立即 200
[ ] 连续 5 次错密码 → CSV locked=true
[ ] CSV 第 5 列 true → 登录 must_change_password=true
[ ] 改密码成功 → CSV 第 5 列 false，下次登录 must_change_password=false
[ ] 登录页不显示 CF 头输入框（当前流程不需要用户输入）
```

---

## 9. 给前端的实现顺序

1. 设置页/Keychain 封装；
2. 登录页，调用 `login.assummarry.top`，保存三个值；
3. 数据同步，带三个头；
4. 设置页“修改密码”，调用 `brain` 的 `change-password`；
5. 错误状态机（401/403/429/400）；
6. 最后再考虑 Face ID 解锁 Keychain（可选）。

---

## 10. 相关文件

- `FRONTEND-HANDOFF.md`
- `contracts/workout-sync-v1.md`
- `contracts/openapi.json`
- `contracts/examples/login-request.json`
- `contracts/examples/login-response.json`
- `contracts/examples/change-password-request.json`
- `contracts/examples/change-password-response.json`
- `APP-LOGIN.md`

上次登录时间、异常登录已由登录响应返回；不要从 CSV 读取或伪造。
