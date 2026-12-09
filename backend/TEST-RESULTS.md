# 后端完整源码测试结果

日期：2026-12-09

```text
PYTHONPATH=/usr/lib/python3/dist-packages python -m pytest -q
99 passed
```

覆盖：

- 认证、改密、锁定、CF Access、白名单
- 训练同步/解析/分页/reconcile
- 健康批量、HealthKit 归档、分片
- App 快照：一次性/分片/gzip/日期校验/清理
- AI Key：加密、账号隔离、版本、幂等、缺失主密钥 503
- AI Worker：Key 读取/解密检查、损坏 Key
- 日报：22 个供应商预设、自动配置、无 Key、成功、失败重试、401 终止、调度

线上验收（2026-12-08）：

```text
healthz OK
schema_version=4
user_ai_keys=0（测试 Key 已删）
daily_digests 无 Key 账号为 no_key / “未配置后台 Key”
GET providers 返回 22 个
PUT {"provider":"dashscope"} 自动填 base_url + qwen-plus
mock OpenAI 兼容端到端：generate -> ready -> 落库 -> latest
API 日志无 500
```

未验证：

- 真实 OpenAI/DeepSeek 等供应商 Key 的网络调用
- App 端 UI 接入/推送
- 主密钥轮换、备份排除演练
