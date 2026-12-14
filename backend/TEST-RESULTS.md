# P1 后端测试结果

日期：2026-12-14

```text
PYTHONPATH=/usr/lib/python3/dist-packages python -m pytest -q
168 passed
```

新增/更新测试：

- verify 新格式 content_mismatch / state_mismatch / complete=false / 20000 上限 / hash 校验
- health batch 幂等、source、删除时间、旧批次不复活、新样本更新可复活
- 日报：低频体重窗口外仍保留、步数按天求和、health_sync_samples 进入上下文、归档路径解码
- backup：deleted_topic_ids 放行/拦截/老格式兼容
- Key 删除后 user_ai_keys=0、日报 no_key、provider 设置保留

线上烟测：

```text
GET  /healthz                    200
GET  /v1/workouts                200
GET  /api/v1/workouts/sync       200
GET  /api/v1/digest-settings     200
GET  /api/v1/ai-keys/background  200
POST /api/v1/app-sync/verify     200（good/bad hash 按预期）
POST /v1/health/sync/batch       200（幂等/删除/旧批次不复活）
```

测试数据已清理。

未做：

- 未推送 GitHub
- 未删除线上当前真实 AI Key
- 未对真实备份做删除会话烟测（单测覆盖）
