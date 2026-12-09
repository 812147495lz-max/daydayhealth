# 健康管家 / WhaleBrain 后端完整源码

生成时间：2026-12-09  
线上基线：`whalebrain:1.0.0`，`schema_version=4`，API + worker 已部署。  
本包是**代码**，不含运行时数据、数据库、主密钥、备份和 `.venv`。

## 目录

```text
whalebrain/            后端 Python 源码
  ai_keys.py           BYOK Key 加密存储（AES-256-GCM）
  ai_worker.py         Worker Key 读取/解密检查
  digests.py           每日 AI 日报：配置、上下文、供应商、生成、API
  backups.py           App 快照（分片/gzip/日期校验）
  apple_health_archive.py  HealthKit 归档
  main.py              FastAPI 入口
  worker_main.py       Worker 入口
  db.py                schema（含 digest_settings/daily_digests/user_ai_keys）
tests/                 99 项 pytest
docs/                  既有架构/前端/密码/健康接口文档
scripts/               e2e/URL 辅助脚本
Dockerfile
docker-compose.yml
requirements.txt
openapi.json           当前完整 OpenAPI
schema.sql             当前空库 schema
```

## 运行

```bash
docker compose up -d --build
```

或只更新 API/worker：

```bash
docker compose up -d --build api worker
```

依赖：

```text
fastapi==0.115.6
uvicorn==0.34.0
pydantic==2.10.4
cryptography==42.0.8
```

## 必须由部署环境提供、不在包内

- `runtime/whalebrain.db` 业务库
- `runtime/healthkit/records.sqlite3` 健康归档库
- `runtime/cursor_secret`、`password_pepper`、`cf_access.json`
- 主密钥 `/vol1/1000/docker/whalebrain-secrets/ai_master.key`
- 用户 App 快照数据
- `secrets/`、`.venv/`、`.pytest_cache/`

主密钥必须独立挂载到 `/run/whalebrain-secrets/ai_master.key`，不要放进 `runtime/` 或任何代码包。

## 当前主要接口

```text
账号/登录/token
/api/v1/healthz
/api/v1/auth/*
/api/v1/workouts/sync
/api/v1/health/batch
/api/v1/healthkit-archive/*
/api/v1/app-backups
/api/v1/ai-keys/background
/api/v1/digest-settings
/api/v1/digest-settings/providers
/api/v1/daily-digests/latest
/api/v1/daily-digests
/api/v1/daily-digests/{date}
/api/v1/daily-digests/generate
```

完整定义见 `openapi.json`。

## 测试

```text
PYTHONPATH=/usr/lib/python3/dist-packages python -m pytest -q
99 passed
```

结果见 `TEST-RESULTS.md`。

## 说明

- `docs/contracts/openapi.json` 是旧版接口契约；以根目录 `openapi.json` 为准。
- App 代码不在本包内。
- 生产数据、Key、主密钥不随源码交付。
