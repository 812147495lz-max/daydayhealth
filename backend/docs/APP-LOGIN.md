# App 密码登录 + 下发 Cloudflare Access 头

目标：手机只输入**用户名 + 密码**，NAS 在密码正确后下发：

- WhaleBrain Bearer Token
- `CF-Access-Client-Id`
- `CF-Access-Client-Secret`

App 存进 Keychain，之后自动同步。手机不再手输长串。

> 当前 `login.assummarry.top` 还没有添加 DNS/Public Hostname；按第 3 节配置后
> 才会生效。未配置前，App 仍可用现有 Bearer Token 方式。

## 1. 安全模型（先看清楚）

```text
App ──密码──► login.assummarry.top（Cloudflare Access 已 Bypass）
                     │  只有 /api/v1/auth/login 和 /healthz 可达
                     ▼
                    NAS 校验密码（scrypt + pepper；5 次失败写 locked=true）
                     │  成功
                     ▼
        返回 Bearer Token + CF Client ID/Secret
                     │
                     ▼
App 保存到 Keychain，之后访问：
https://brain.assummarry.top（Cloudflare Access Service Auth）
  + CF-Access-Client-Id
  + CF-Access-Client-Secret
  + Authorization: Bearer ...
```

必须有两个主机名：

| 主机名 | Access | 用途 |
|---|---|---|
| `login.assummarry.top` | **Bypass**（或没有 Access 应用） | 只用于密码登录 |
| `brain.assummarry.top` | **Service Auth** | 训练数据 API |

> 这不是“CF Secret 永远不离开 NAS”。密码正确后 CF Secret 会进入 App 的
> Keychain；如果 App/设备被控，仍可能泄露。若要 CF Secret 永远不进 App，
> 只能使用 Cloudflare Worker 代理或 mTLS/JWT 方案。

`login.assummarry.top` 在 NAS 层还有 Host 限制：除
`/api/v1/auth/login`、`/healthz` 外全部返回 404，不能用登录域名读数据。

## 2. NAS 配置

### 2.1 保存 CF Access 凭据

```bash
docker exec -it whalebrain-api python -m whalebrain.cli set-cf-access \
  --client-id '<Cloudflare Client ID>'
# 提示输入 Client Secret，不回显
```

检查：

```bash
docker exec whalebrain-api python -m whalebrain.cli cf-access-status
```

应显示 `"configured": true`。

写入位置：`runtime/cf_access.json`（mode 600）。修改后重启 API：

```bash
docker restart whalebrain-api
```

### 2.2 设置登录密码

```bash
docker exec -it whalebrain-api python -m whalebrain.cli set-password \
  --username assummarry
```

- 密码至少 8 位；
- scrypt + 32 字节服务端 pepper，数据库不存明文；
- 初始密码可改为长 passphrase；纯数字弱密码不建议长期使用。

查看锁定：

```bash
docker exec whalebrain-api python -m whalebrain.cli login-status --username assummarry
```

解锁：

```bash
docker exec whalebrain-api python -m whalebrain.cli unlock \
  --username assummarry --ip <客户端IP>
```

## 3. Cloudflare 配置

### 3.1 添加 login 主机名

Zero Trust → Networks → Tunnels → `sports` → Public Hostname → Add：

```text
Subdomain: login
Domain:    assummarry.top
Path:      留空
Service:   HTTP
URL:       127.0.0.1:18090
```

### 3.2 给 login 开 Bypass

Access → Applications → Add self-hosted：

- 名称：`WhaleBrain Login`
- 域名：`login.assummarry.top`
- 策略：**Bypass**
- 保存

如果账户没有通配 Access 应用，也可以不建 Access 应用；NAS 的 Host 限制仍然有效。

### 3.3 brain 保持 Service Auth

现有 `brain.assummarry.top` 应用和 `iphone-whalebrain` 的 Service Auth 策略
保持不变。

### 3.4 验证

```bash
# 登录域名：不应被 Access 403；GET 数据路径应为 404（Host 限制）
curl -sS -o /dev/null -w '%{http_code}\n' https://login.assummarry.top/healthz
curl -sS -o /dev/null -w '%{http_code}\n' https://login.assummarry.top/api/v1/workouts/sync

# 数据域名：不带 Service Token 应为 403
curl -sS -o /dev/null -w '%{http_code}\n' https://brain.assummarry.top/api/v1/workouts/sync
```

期望：

```text
login/healthz          -> 200
login/workouts/sync    -> 404
brain/workouts/sync    -> 403
```

## 4. 登录请求

```http
POST https://login.assummarry.top/api/v1/auth/login
Content-Type: application/json
```

**不需要** CF 头。

```json
{
  "username": "assummarry",
  "password": "<your-password>",
  "device_name": "iphone"
}
```

成功 `200`：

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

App 把 token + CF 两个值存 Keychain；`last_login_*` / `anomaly` 用于显示。
`must_change_password=true` 时必须进入修改密码页面。

失败：

| HTTP | code | 说明 |
|---|---|---|
| 401 | `invalid_credentials` | 用户名不在白名单，或密码错误 |
| 409 | `password_setup_required` | 白名单用户首次登录，还没设置密码 |
| 423 | `account_locked` | CSV 第 4 列 locked=true；改成 false 立即解锁 |
| 429 | `locked` | 5 次失败，读 `Retry-After` |
| 404 | `not_found` | login 域名上访问了非登录路径 |
| 503 | `whitelist_unavailable` | NAS 上的白名单文件缺失/不可读 |

### 4.1 用户名白名单 `yonghu.csv`

NAS 上的文件：

```text
/vol1/1000/docker/yonghu.csv
```

格式：

```csv
username,opengym_name,last_login_at,anomaly,locked,reset_password
assummarry,assummarry,2026-11-05T05:52:03Z,false,false,false
feitian,feitian,,false,false,false
```

- 第 1 行是列名。
- 第 1 列：允许登录的用户名，你可以编辑。
- 第 2 列：openGym 里显示的名字；后端用它解析到 `state-<随机ID>.json`。
- 第 3 列：上次登录时间，后端回写。
- 第 4 列：异常标记，后端回写。
- 第 5 列：是否锁定；`true` 禁止登录，改成 `false` **立即解锁**。
- 第 6 列：是否强制重置密码；改成 `true` 后，下次登录必须改密码。
- 登录顺序：先比对第 1 列；不在名单直接 401；`locked=true` 直接 423；
  然后在 SQLite 里校验密码。
- 首次登录判断：数据库里没有密码哈希 → `409 password_setup_required`；
  有哈希 → 正常密码校验。
- 首次设置密码时，后端按第 2 列自动映射 openGym 用户；不需要手工 `map`。
- 第 2 列名字在 `opengym_users.json` 里找不到时，返回
  `409 opengym_user_not_found`。
- 5 次密码错误后，后端自动把第 5 列写成 `true`；手动改回 `false` 就解锁，
  不需要重启。
- 文件不含密码；密码仍然只在 SQLite 中做 scrypt + pepper 哈希。
- 文件缺失/不可读，登录返回 503，避免静默绕过白名单。

异常标记：

- `failed_attempts`：最近 24 小时有密码输错记录；
- `ip_changed`：与上次成功登录 IP 不在同一 `/16`（IPv4）或 `/48`（IPv6）网段；
- 首次登录没有历史 IP，不算 `ip_changed`。

### 4.2 首次设置密码

当登录返回 `409 password_setup_required`：

```http
POST https://login.assummarry.top/api/v1/auth/setup-password
Content-Type: application/json
```

```json
{
  "username": "feitian",
  "new_password": "至少 8 位",
  "device_name": "iphone"
}
```

- 只有数据库里还没有密码、且 CSV 中 `locked=false` 的用户可以调用；
- 会创建 WhaleBrain 用户（若不存在）并写入 scrypt + pepper 哈希；
- 成功后返回和登录相同的 `token` + CF 字段；
- 自动按 CSV 第 2 列把该用户映射到 openGym 用户；
- CSV 自动更新：`locked=false`、`reset_password=false`、上次登录时间；
- 再次调用会返回 `409 password_already_set`；
- 如果第 2 列为空，仍然创建账号，但不会映射，数据为空。

### 4.3 强制重置密码

把 CSV 第 5 列改成：

```csv
feitian,feitian,,false,false,true
```

下次登录：

- 密码校验成功后返回 `200`，但 `must_change_password=true`；
- App 必须进入“修改密码”页面，不能直接进主界面；
- 调用 `POST /api/v1/auth/change-password`；
- 改成功后 CSV 第 6 列自动变回 `false`。

如果用户不修改密码，旧密码仍然有效；这是客户端强制流程，不是 Token 级封锁。
建议 App 在 `must_change_password=true` 时隐藏训练数据入口。

## 5. 数据请求

```http
GET https://brain.assummarry.top/api/v1/workouts/sync?limit=100
Authorization: Bearer <token>
CF-Access-Client-Id: <cf_access_client_id>
CF-Access-Client-Secret: <cf_access_client_secret>
```

首次不带 `cursor` 全量初始化，之后保存 `next_cursor` 增量拉取。

## 6. 锁定规则

```text
同一 username + 同一客户端 IP：
  连续 5 次密码错误
  → 该 IP 的该账号锁定 24 小时
  → 429 locked + Retry-After
```

- 已经登录的 Bearer Token **不受影响**；
- 别人从自己的 IP 输错 5 次，只锁他自己那条记录；
- 其他 IP 可以正常登录；
- 被恶意锁了可在 NAS 本地立即 `unlock`。

## 7. iPhone 流程

```text
首次：
  1. 显示用户名/密码
  2. POST https://login.assummarry.top/api/v1/auth/login（无 CF 头）
  3. 保存 token + cf_access_client_id + cf_access_client_secret 到 Keychain
  4. 访问 https://brain.assummarry.top，带三个凭据

之后：
  直接使用 Keychain 里的值；
  401 -> 清除 token，重新登录；
  429 -> 读 Retry-After，不要循环重试。
```

## 8. Swift 示例

```swift
struct LoginRequest: Encodable {
    let username: String
    let password: String
    let device_name: String
}

struct LoginResponse: Decodable {
    let schema_version: Int
    let token: String
    let token_type: String
    let user_id: String
    let username: String
    let cf_access_client_id: String?
    let cf_access_client_secret: String?
}

func login(username: String, password: String) async throws -> LoginResponse {
    var request = URLRequest(
        url: URL(string: "https://login.assummarry.top/api/v1/auth/login")!
    )
    request.httpMethod = "POST"
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.httpBody = try JSONEncoder().encode(
        LoginRequest(username: username, password: password, device_name: "iphone")
    )

    let (data, response) = try await URLSession.shared.data(for: request)
    guard let http = response as? HTTPURLResponse else {
        throw URLError(.badServerResponse)
    }
    if http.statusCode == 401 {
        throw NSError(domain: "WhaleBrain", code: 401)
    }
    if http.statusCode == 429 {
        let retry = Int(http.value(forHTTPHeaderField: "Retry-After") ?? "86400") ?? 86400
        throw NSError(domain: "WhaleBrain", code: 429,
                      userInfo: ["retryAfter": retry])
    }
    guard http.statusCode == 200 else {
        throw NSError(domain: "WhaleBrain", code: http.statusCode)
    }
    return try JSONDecoder().decode(LoginResponse.self, from: data)
}
```

## 9. 安全建议

- CF Secret 进入 App 后，**每台设备一个 Service Token** 更安全；一台泄露可单独吊销。
- 登录域名是公开的；密码必须有足够熵，并依赖 5 次/24h 锁定。
- 建议在 Cloudflare 侧给 `login.assummarry.top` 加 WAF Rate Limiting。
- `login.assummarry.top` 在 NAS 已限制为只能登录/healthz，不能读训练数据。
- 不要把 CF Secret、Bearer Token、密码写进日志、截图或聊天。
- 定期轮换 Service Token；顺序：Cloudflare 创建新 Token → NAS `set-cf-access`
  → 重启 API → App 重新登录获取新值 → 删除旧 Token。

## 10. App 内修改密码

不需要新程序；现有 `whalebrain-api` 已提供：

```http
POST https://brain.assummarry.top/api/v1/auth/change-password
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

App 设置页：

```text
修改密码
  当前密码
  新密码
  确认新密码
  [保存]
```

错误：

| HTTP | code | 说明 |
|---|---|---|
| 401 | `invalid_credentials` | 当前密码错误，或 Bearer 无效 |
| 409 | `password_not_set` | 该用户还没有密码 |
| 422 | 校验错误 | 新密码少于 8 位 |
| 429 | `locked` | 登录失败锁定；不是改密码本身 |

规则：

- 必须同时有 Bearer + CF 头；
- 必须输入当前密码，只有 Token 不能改；
- 密码用 scrypt + pepper 更新，不保存明文；
- 修改密码**不会踢掉现有设备**（不吊销 Bearer）；如果怀疑泄露，运营者需另行吊销；
- App 不保存密码哈希，不做本地比对；
- 忘记密码只能在 NAS 用现有 CLI 重置：

```bash
docker exec -it whalebrain-api python -m whalebrain.cli set-password \
  --username assummarry
```

这不是新的后台程序，只是已有管理命令。
