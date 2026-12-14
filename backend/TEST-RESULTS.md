# 后端测试与部署验证

日期：2026-12-14

```text
PYTHONPATH=/usr/lib/python3/dist-packages python -m pytest -q
158 passed
```

覆盖新增 workout sync：

- 上传创建、整数 id、字段落库
- 重复上传更新同一行
- 删除软删除、幂等
- 删除后重新上传复活
- 查询排序、分页、同 epoch rowid tie-break
- 账号隔离、未认证、坏请求

线上验证：

```text
GET /healthz                 200
GET /v1/workouts             200
GET /api/v1/workouts/sync    200
GET /api/v1/app-sync/exchange 405（路由存在，GET 不允许）
GET /v1/health/sync/batch     405（路由存在，GET 不允许）
GET /api/v1/digest-settings  200
GET /api/v1/ai-keys/background 200

上传 schema7-smoke-... -> {"id":31,"created":true}
查询包含该行，sets=[]
删除 -> {"deleted":true}
查询不再包含，测试行已物理清理
schema_version 7
integrity_check ok
foreign_key_check []
```

迁移：

```text
schema 4 -> 7 加法迁移
users 3 / workouts 30 / app_backups 19 保留
app_sync_records 0 / health_sync_samples 0
```

未做：未推送 GitHub；未修改 App。
