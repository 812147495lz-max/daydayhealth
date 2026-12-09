# WhaleBrain 后端架构总结

更新时间：2026-11-05  
部署位置：FNOS NAS，Docker Compose 项目 `whalebrain`

---

## 1. 总体目标

WhaleBrain 是 openGym 的只读同步后端：

```text
openGym iPhone App
  → openGym 数据卷（只读）
  → WhaleBrain worker
  → 每人独立 JSON 档案
  → WhaleBrain API
  → WhaleBrain iPhone App
```

约束：

- 不修改 openGym 的业务代码和原始数据；
- 不修改 FNOS、FN Connect 或其他 Docker 项目；
- 不直接暴露 openGym 的 18080；
- 未认证不能读取训练数据；
- openGym 原始数据永远不删；
- WhaleBrain 只保存自己生成的档案和索引。

---

## 2. 运行拓扑

```text
                    Cloudflare
                        │
        ┌───────────────┴────────────────┐
        │                                │
login.assummarry.top              brain.assummarry.top
Access Bypass                     Access Service Auth
只允许登录/健康检查                需要 CF 头 + Bearer
        │                                │
        └───────────────┬────────────────┘
                        ▼
              whalebrain-api :8000
              host 127.0.0.1:18090
                        │
          ┌─────────────┴─────────────┐
          ▼                           ▼
 runtime/whalebrain.db        /var/lib/whalebrain/profiles
 SQLite 索引/账号/Token       每人 profile/workouts/changes
          ▲
          │
 whalebrain-worker（每 60 秒）
          │
          ▼
 sport_opengym_data（只读）
 state-<openGymUserID>.json
```

Cloudflare Tunnel 入口：

```text
sport.assummarry.top  → http://127.0.0.1:18080   （openGym，不是 WhaleBrain）
brain.assummarry.top  → http://127.0.0.1:18090   （WhaleBrain 数据 API）
login.assummarry.top  → http://127.0.0.1:18090   （WhaleBrain 登录 API）
```

`login` 域名在 Cloudflare Access 侧是 Bypass，但 WhaleBrain 自己只放行：

```text
/api/v1/auth/login
/api/v1/auth/setup-password
/healthz
```

其他路径在该域名返回 404。

---

## 3. 两个容器

### whalebrain-api

- FastAPI + Uvicorn
- 容器内端口 8000，host 端口 18090
- 处理：
  - 登录
  - 修改密码
  - Token 校验
  - 训练数据同步读取
  - 同步状态
- 根文件系统 `read_only: true`
- 只挂载必要目录

### whalebrain-worker

- 独立进程，不是 API 内置线程
- 每 60 秒读取 openGym state 文件
- 负责写：
  - 每人 `workouts.json`
  - 每人 `changes.jsonl`
  - SQLite 索引/游标/同步状态
  - profile 档案
- 负责每日 CSV 对齐、90 天归档

API 和 worker 使用同一个 SQLite 文件，WAL 模式：

```text
API 读为主
worker 写训练索引/同步状态
```

---

## 4. 目录和持久化

### SQLite

```text
/vol1/@appshare/fn-deepseek-harness/chat/whalebrain/runtime/whalebrain.db
```

容器内：

```text
/var/lib/whalebrain/whalebrain.db
```

主要表：

```text
users                 账号、密码哈希、上次登录、归档状态
api_tokens            Bearer Token 哈希
opengym_user_map      openGym 用户 ID ↔ WhaleBrain 用户
workouts              训练索引（不存 exercises/sets 明细）
changes               变更索引/游标
sync_state            每个 openGym 用户的同步状态
sync_runs             每轮同步统计
login_attempts        密码失败/锁定
meta                  运维标记，如 last_reconcile_date
```

`workout_exercises` 和 `workout_sets` 是历史空表；训练明细已迁移到每人 `workouts.json`，API 不再从这两张表读取。

### 每人独立档案

```text
/vol1/1000/docker/whalebrain-profiles/<username>/
  profile.json     账号、openGym 映射、上次登录、归档状态
  workouts.json    训练数据唯一来源
  changes.jsonl    每人变更日志
```

当前：

```text
assummarry/profile.json
assummarry/workouts.json
assummarry/changes.jsonl
feitian/profile.json
feitian/workouts.json
feitian/changes.jsonl
test1/profile.json
test1/workouts.json
test1/changes.jsonl
```

### 冰山归档

```text
/vol1/1000/docker/whalebrain-archive/<username>/<archived-at>/
  profile.json
  meta.json
```

- 保留 90 天；
- 到期删除 WhaleBrain 档案；
- 不删除 `/opengym-data`；
- 重新加回 CSV：恢复 profile，密码重置 `123456`，训练从 openGym 重新导入。

### CSV 白名单

```text
/vol1/1000/docker/yonghu.csv
```

挂载到 API：

```text
/vol1/1000/docker → /config
/config/yonghu.csv
```

格式：

```csv
username,opengym_name,last_login_at,anomaly,locked,reset_password
assummarry,assummarry,2026-11-05T06:22:48Z,false,false,false
feitian,feitian,2026-11-05T06:19:03Z,false,false,true
test1,,2026-11-05T06:19:02Z,false,false,true
```

- 第 1 行是列名；
- 第 2 列是 openGym 显示名，不是随机 ID；
- 后端用 `runtime/opengym_users.json` 把名字解析成 `state-<id>.json` 的 ID；
- `test1` 第 2 列为空，表示不映射 openGym。

### openGym 数据

```text
sport_opengym_data（Docker 命名卷）
  /opengym-data/state-*.json
```

worker 以只读方式挂载：

```text
/opengym-data:ro
```

---

## 5. 认证模型

### 登录域名

```http
POST https://login.assummarry.top/api/v1/auth/login
```

不需要 CF 头。

请求：

```json
{
  "username": "assummarry",
  "password": "...",
  "device_name": "iphone"
}
```

成功返回：

```json
{
  "schema_version": 1,
  "token": "wb_...",
  "token_type": "Bearer",
  "user_id": "wb_usr_...",
  "username": "assummarry",
  "cf_access_client_id": "...",
  "cf_access_client_secret": "...",
  "last_login_at": "...",
  "last_login_ip": "...",
  "anomaly": false,
  "anomaly_reasons": [],
  "must_change_password": false
}
```

App 存 Keychain：

```text
token
cf_access_client_id
cf_access_client_secret
```

### 数据请求

```http
GET https://brain.assummarry.top/api/v1/workouts/sync
Authorization: Bearer <token>
CF-Access-Client-Id: <id>
CF-Access-Client-Secret: <secret>
```

缺 Bearer → 401；缺 CF 头 → Cloudflare 403。

### 服务端强制改密

`users.must_change_password=1` 的 Token 只能调用改密接口：

```text
/api/v1/workouts/sync   -> 403 password_change_required
/api/v1/sync/status     -> 403 password_change_required
/api/v1/auth/change-password -> 允许
```

改密成功后该字段清零，数据接口才恢复。

### 新用户默认密码

CSV 新增用户第一次登录：

```text
123456
```

后端自动创建账号并返回：

```json
"must_change_password": true
```

前端提示：

```text
当前为默认密码 123456，请立即修改
```

改密：

```http
POST https://brain.assummarry.top/api/v1/auth/change-password
Authorization: Bearer <token>
CF-Access-Client-Id: ...
CF-Access-Client-Secret: ...
```

```json
{
  "current_password": "123456",
  "new_password": "新密码"
}
```

改成功后 CSV `reset_password` 清除。

当前：

```text
test1   / 123456 / 强制改密
feitian / 123456 / 强制改密
assummarry 保持原密码
```

### 锁定

- CSV `locked=true` → 登录 `423 account_locked`；
- 手动改 `false` → 立即解锁，不需要重启；
- 连续 5 次密码失败 → 后端自动写 `locked=true`；
- 前端不得本地倒计时或禁用登录按钮。

---

## 5.1 健康数据回传

```http
POST https://brain.assummarry.top/api/v1/health/batch
Authorization: Bearer ...
CF-Access-Client-Id: ...
CF-Access-Client-Secret: ...
```

- 单批最多 1000 条；
- 按 `category` 分类；
- 按 `external_id` 或自然键去重；
- 有版本号时只接受更高版本；
- 原始样本写入：

```text
profiles/<username>/health/<category>/<YYYY-MM>.jsonl
```

- 每人一个 `health/_index.sqlite` 做去重/日期索引；
- `health/` 随 profile 一起归档、恢复、清除；
- `must_change_password=1` 时返回 `403 password_change_required`。

完整契约：`HEALTH-UPLOAD-V1.md`。

## 6. API 列表

| 方法 | 路径 | 说明 |
|---|---|---|
| GET | `/healthz` | 健康检查 |
| POST | `/api/v1/auth/login` | 密码登录，返回 Bearer + CF 头 |
| POST | `/api/v1/auth/setup-password` | 兼容首次设密流程 |
| POST | `/api/v1/auth/change-password` | 修改密码 |
| POST | `/api/v1/health/batch` | 健康数据批量回传/去重 |
| GET | `/api/v1/workouts/sync` | 训练增量/全量同步 |
| GET | `/api/v1/sync/status` | 同步状态，不含敏感信息 |

完整契约：

```text
docs/contracts/workout-sync-v1.md
docs/contracts/openapi.json
docs/contracts/examples/
```

---

## 7. 同步协议

### 全量

```http
GET /api/v1/workouts/sync?limit=100
```

- 不带 cursor；
- 返回所有当前训练；
- `has_more=true` 继续翻页；
- 完成后保存 `next_cursor`。

### 增量

```http
GET /api/v1/workouts/sync?cursor=<next_cursor>&limit=100
```

- 返回 `upsert` / `delete`；
- 按 `workout_id` 幂等应用；
- `400 cursor_invalid` → 清空游标重新全量；
- `has_more=true` 必须继续。

### 数据语义

- 重量统一 kg；
- 时间 UTC ISO 8601；
- 缺失值是 `null`，不要变 0；
- 单侧训练带 `side`；
- 删除是 `op=delete` + `workout=null`；
- 全量初始化不发 delete；
- 没有显式 tombstone 的缺失记录不会被误删。

### 稳定 ID

```text
workout_id = hash(wb_user_id + opengym_user_id + "opengym" + source_id)
```

同一场训练重复同步不会产生新 ID。

---

## 8. 每人 JSON 是训练唯一来源

worker 解析 openGym 后：

```text
workouts.json   完整训练 + exercises + sets
changes.jsonl   每人变更日志
```

API 全量同步从 `workouts.json` 读取；增量同步用 JSON 中的 workout + SQLite `changes` 索引。

SQLite 的 `workouts` 只保存：

```text
id, wb_user_id, opengym_user_id, source_id,
list_seq, content_hash, deleted_at, 基本元数据
```

不再保存 exercises/sets 明细。

---

## 9. 每日 CSV 对齐

worker 每天 03:00 UTC 执行一次 reconcile：

```text
CSV 不可读/为空 → 中止，不删除
CSV 有用户 → 确保账号存在
CSV 有 openGym 名字 → 自动映射
CSV 没有的用户 → 进入 archive
archive 超过 90 天 → purge
```

归档流程：

```text
撤销 Token
删除 openGym 映射
删除 WhaleBrain 训练索引
profile.json 移入 whalebrain-archive
训练数据从活动目录移除
openGym 原始数据不动
```

恢复流程：

```text
恢复 profile.json
密码重置 123456 并强制改密
重新建立 openGym 映射
worker 从 state-<id>.json 重新导入训练
```

---

## 10. 安全边界

- openGym 卷只读；
- 不复制 openGym 的密码/passkey 数据库；
- WhaleBrain 密码 scrypt + 服务端 pepper；
- Token 只存 SHA-256 哈希；
- 5 次失败锁定；
- CSV `locked` 可人工锁定/解锁；
- 数据域名要求 CF 头 + Bearer；
- 登录域名 Bypass，但只暴露登录/健康检查；
- App 凭据存 Keychain；
- 不在日志/文档/CSV 存 Token、CF Secret、明文密码；
- 默认密码 123456 只用于首次登录，必须强制修改。

---

## 11. 运维命令

```bash
docker ps --filter name=whalebrain
docker logs --tail 100 whalebrain-api
docker logs --tail 100 whalebrain-worker

docker exec whalebrain-api python -m whalebrain.cli status
docker exec whalebrain-api python -m whalebrain.cli list-users
docker exec whalebrain-api python -m whalebrain.cli reconcile
docker exec whalebrain-worker python -m whalebrain.worker_main --once
```

同步状态：

```bash
docker exec whalebrain-api python -m whalebrain.cli status
```

---

## 12. 当前状态与已知限制

当前：

```text
whalebrain-api      healthy
whalebrain-worker   running
cf-access-status    configured
58 个 pytest        通过
18 个 e2e 检查      通过
assummarry          1 场训练，JSON 已接管
feitian             已映射 8NOor6E3uniJF84V，openGym 无训练，0 场
test1               无 openGym 映射，0 场，默认密码 123456，强制改密
```

限制/注意事项：

- 验证时吊销了部分登录 Token，App 如果 401 需要重新登录；
- `changes` 增量索引仍在 SQLite，这是设计允许的“索引”；
- 归档/恢复/清除已通过单测，未对真实用户做删除演练；
- 前端必须实现默认密码提示和 `must_change_password` 强制改密；
- 不要手工编辑 `workouts.json`，否则会绕过 SQLite 索引/游标；
- 不要删除 `runtime/whalebrain.db`；
- 不要修改 `/opengym-data`；
- 没有 Web 管理界面，用户/白名单/归档通过 CSV、API 和 CLI 管理。
