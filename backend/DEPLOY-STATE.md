# NAS 后台部署状态（2026-12-14）

```text
API       whalebrain-api     Up, healthy
Worker    whalebrain-worker  Up, 已重建
schema    7
```

数据：

```text
users            3
workouts         30（openGym；apple_health_workout 0）
app_backups      19
user_ai_keys     0
digest_settings  1
daily_digests    21（no_key）
app_sync_records 0
health_sync_samples 0
```

新增训练接口已验证：

```text
POST /v1/workouts          200
GET  /v1/workouts          200
POST /v1/workouts/delete   200
无 token GET               401
```

保留的备份：

```text
backups/whalebrain-src-before-3945-20261214-094555.tar.gz
backups/whalebrain-db-before-3945-20261214-094555.db
```

本次使用用户提供的 `daydayhealth-backend-deploy-3945f429.zip` 部署；未 push GitHub。
