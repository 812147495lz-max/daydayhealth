# WhaleBrain 公网访问

## 1. 当前状态（固定域名 + Access）

当前公网地址：

```text
数据 API：https://brain.assummarry.top     （Access Service Auth）
登录 API：https://login.assummarry.top     （待配置；Access Bypass，仅登录/healthz）
```

- 使用现有 Cloudflare 命名隧道 `sports`（容器 `opengym-tunnel`）。
- 已配置 Cloudflare Access Service Token：不带 Service Token 在边缘直接 **403**。
- 训练接口还需要 WhaleBrain Bearer Token；App 可用密码登录换取。
- 临时 Quick Tunnel 已移除，不再有绕过 Access 的第二个公网入口。
- 未修改 FN Connect、`sport` 项目或 openGym 数据。

验证：

```bash
# 不带 Service Token：403
curl -sS -o /dev/null -w '%{http_code}\n' \
  https://brain.assummarry.top/api/v1/workouts/sync

# 带 Service Token：Access 放行；不带 Bearer 应为 401
curl -sS -o /dev/null -w '%{http_code}\n' \
  -H "CF-Access-Client-Id: $CF_ID" \
  -H "CF-Access-Client-Secret: $CF_SECRET" \
  https://brain.assummarry.top/api/v1/workouts/sync
```

## 2. 固定域名配置记录（已完成）

`sport.assummarry.top` 与 `brain.assummarry.top` 都指向现有 `sports` 隧道。
`opengym-tunnel` 是 `--network host`，可直接访问 `127.0.0.1:18090`。

已配置的 Public Hostname：

```text
Subdomain: brain
Domain:    assummarry.top
Path:      留空
Service:   HTTP
URL:       127.0.0.1:18090
```

Cloudflare Access 应用保护 `brain.assummarry.top`，策略为 Service Auth，
只接受 `iphone-whalebrain` 服务令牌。

## 3. 再加一层：Cloudflare Access Service Token（推荐）

HTTPS 只保证传输加密和 Cloudflare 服务端身份；Bearer Token 一旦泄露，任何拿到
URL 的人都能读数据。因为 App 是自己写的，可以让它额外带 Service Token，让
Cloudflare 在请求到达 NAS **之前**就拒绝无凭据请求。

Cloudflare Zero Trust 免费套餐通常包含该能力；若控制台没有 Service Auth
选项，以你账户的套餐为准（参考
[Service tokens 文档](https://developers.cloudflare.com/cloudflare-one/access-controls/service-credentials/service-tokens/)）。

### 配置

1. Zero Trust → **Access → Applications → Add an application → Self-hosted**。
2. Application domain 填 `brain.assummarry.top`。
3. Policy：
   - Action: **Service Auth**
   - Include: **Service Token**
4. 在 Access → **Service credentials → Service Tokens** 创建 Token，复制
   `Client ID` / `Client Secret`（Secret 只显示一次）。
5. 保存 Application。

### App 请求头

```http
CF-Access-Client-Id: <client-id>
CF-Access-Client-Secret: <client-secret>
Authorization: Bearer <whalebrain-token>
```

App 首次可以让用户输入密码，由 `POST https://login.assummarry.top/api/v1/auth/login`
换取 Bearer Token，并由 NAS 下发 CF 两个头；之后把三个值存 Keychain。
登录域名是 Access Bypass，只允许登录/healthz，数据域名仍要求 CF 头。
详见 [APP-LOGIN.md](./APP-LOGIN.md)。

### 验证

```bash
# 不带 Service Token：应被 Cloudflare 拦截（302/403）
curl -sS -o /dev/null -w '%{http_code}\n' \
  https://brain.assummarry.top/healthz

# 带 Service Token + Bearer：200
curl -sS \
  -H "CF-Access-Client-Id: $CF_ID" \
  -H "CF-Access-Client-Secret: $CF_SECRET" \
  -H "Authorization: Bearer $TOKEN" \
  https://brain.assummarry.top/api/v1/workouts/sync
```

> 临时 Quick Tunnel 已移除，不再有绕过 Access 的旁路。

### 为什么推荐这个

- 免费、无需改 WhaleBrain 代码；
- 请求在 Cloudflare 边缘被拦截，NAS 看不到未授权流量；
- 与 Bearer 相互独立：只泄露其中一个仍进不来；
- App 只需加两个 header，适合自写客户端。

## 4. 更强的应用层签名（可选）

如果希望安全性不完全依赖 Cloudflare，可以在 App 与 WhaleBrain 之间增加
HMAC 请求签名：`X-WB-Timestamp` + `X-WB-Nonce` +
`HMAC-SHA256(secret, method + path + query + timestamp + nonce)`。服务端校验
时间窗和 nonce，能防重放。这个方案完全免费，但需要改 API 和 App；需要的话
可以再加。

## 5. 安全建议

- 公网只暴露 HTTPS；不要直接映射 `18090` 到路由器。
- 训练接口必须保留 Bearer Token；Token 存 iPhone Keychain。
- 未启用 Access 时 `/healthz`、`/openapi.json` 可公开；它们不含训练数据。
- 固定域名 + Access 比临时 Quick Tunnel 更稳定、更安全。
- 推荐组合：**Cloudflare Access Service Token + WhaleBrain Bearer Token**。
  Access 的浏览器 SSO 不适合原生 App，但 Service Token 适合；浏览器 SSO
  可用于人工调试。
- 可选在 Cloudflare 侧加 WAF Rate Limiting（是否免费以套餐为准）。
- 定期轮换 Token：

  ```bash
  docker exec whalebrain-api python -m whalebrain.cli create-token \
    --username assummarry --label iphone-new
  ```

  旧 Token 目前不会自动失效；需要吊销时可在数据库中设置
  `api_tokens.revoked=1`（后续可补 CLI）。

## 6. iPhone 使用

- Base URL 使用 `https://...`，公网 HTTPS 不需要 ATS 明文例外。
- 首次用密码调用 `POST /api/v1/auth/login` 换取 Token，把 Token 存 Keychain；
  之后请求头：

  ```http
  Authorization: Bearer <token>
  ```

- 首次不传 `cursor` 做全量初始化；之后保存 `next_cursor` 增量拉取。
- 固定域名 `https://brain.assummarry.top` 不随容器重建变化。
- 固定域名方案配置完成后，把 Base URL 固定为
  `https://brain.assummarry.top`。

## 7. 回滚

```bash
cd /vol1/@appshare/fn-deepseek-harness/chat/whalebrain

# 完全移除 WhaleBrain（保留 runtime 数据库）
docker compose -p whalebrain down
```

现有 `opengym-tunnel`、`sport` 项目和 FN Connect 均未被修改，无需回滚。

## 8. 常见问题

### 访问返回 404 / Cloudflare 1033

- 404：`brain.assummarry.top` 没有加到隧道的 Public Hostname，或加到了别的隧道。
  Zero Trust → Networks → Tunnels → `sports` → Public Hostname 检查。
- 1033：`opengym-tunnel` 容器未运行。检查：

  ```bash
  docker ps --filter name=opengym-tunnel
  docker logs --tail 50 opengym-tunnel
  ```

  日志应出现类似：

  ```text
  Updated to new configuration config="{\"ingress\":[
    {\"hostname\":\"sport.assummarry.top\", ...},
    {\"hostname\":\"brain.assummarry.top\", \"service\":\"http://127.0.0.1:18090\"},
    {\"service\":\"http_status:404\"}]}"
  ```

### 访问返回 502

Cloudflare 已到隧道，但隧道到 `127.0.0.1:18090` 失败。实测命令：

```bash
docker run --rm --network host python:3.12-slim \
  python -c "import urllib.request;print(urllib.request.urlopen('http://127.0.0.1:18090/healthz',timeout=5).read().decode())"
```

应返回 `{"ok":true,...}`。若失败，检查 `whalebrain-api`：

```bash
docker ps --filter name=whalebrain-api
curl -sS http://127.0.0.1:18090/healthz
```

### DNS 不解析

在 Cloudflare DNS 中确认存在：

```text
Type: CNAME
Name: brain
Target: <sports tunnel id>.cfargotunnel.com
Proxy status: Proxied
```

用正确隧道 ID，不要填错成其他隧道。

### 401 / 400

- 401：缺少或错误的 `Authorization: Bearer <token>`。
- 400 `cursor_invalid`：游标损坏/跨用户/数据库重置；App 丢弃游标重新全量初始化。

### 会不会影响 `sport.assummarry.top`

不会。新增 `brain` 是追加一条 ingress；不要删除或修改原有的 `sport` 条目。
