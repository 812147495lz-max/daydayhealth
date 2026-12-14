# NAS 后台部署状态（2026-12-14 P1 + Gzip）

```text
API       whalebrain-api     Up, healthy
Worker    whalebrain-worker  Up（新镜像）
schema    8
```

## 本次 Gzip（app-sync exchange/verify）

- 支持 `Content-Encoding: gzip` 请求体
- 压缩体上限 8 MiB，解压后上限 32 MiB
- 损坏 gzip → 400；不支持编码 → 415；超限 → 413
- 明文 JSON / identity 行为不变
- 未加响应压缩（避免影响备份下载/流式响应）
- 测试：175 passed

## P1

- `POST /api/v1/app-sync/verify`：新增 `complete/records`、hash、content_mismatch、state_mismatch；总条目上限 20000；旧格式兼容。
- 日报健康上下文：按类型取最新（低频指标不漏）、累计量按天求和、瞬时量最新+范围、睡眠求和；并入 `health_sync_samples`，按 external_id 去重。
- `/v1/health/sync/batch`：`health_sync_batches` 幂等收据、sample `source`/`deleted_at`；旧批次不复活墓碑。
- 备份：可选 `deleted_topic_ids`；缺失会话不在列表时拦截；老客户端无字段保持原行为。
- Key 删除：单测验证删除后无记录、日报回 no_key、provider 配置保留；线上未删除当前真实 Key。

## 数据

```text
users                3
workouts             30（openGym）
app_backups          19
health_sync_samples  0
health_sync_batches  0
user_ai_keys         1（当前已配置，worker readable=1）
daily_digests        21
```

## 烟测

```text
GET  /healthz                       200
GET  /v1/workouts                   200
GET  /api/v1/workouts/sync          200
GET  /api/v1/digest-settings        200
GET  /api/v1/ai-keys/background     200
POST /api/v1/app-sync/verify        200（good/bad hash 均按预期）
POST /v1/health/sync/batch          200（幂等/删除/旧批次不复活）
```

测试数据已清理（p1_final / p1-health-smoke 等）。

## 备份

```text
backups/whalebrain-src-before-p1-20261214-110450.tar.gz
backups/whalebrain-db-before-p1-20261214-110450.db
```

未推送 GitHub。
