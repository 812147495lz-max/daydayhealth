# 后端测试结果（P1 + Gzip）

日期：2026-12-14

```text
PYTHONPATH=/usr/lib/python3/dist-packages python -m pytest -q
175 passed
```

Gzip 新增 7 项：

- gzip exchange 与明文一致
- gzip verify 与明文一致
- 明文兼容
- 坏 gzip 400
- 解压后超限 413
- 压缩体超限 413
- 不支持编码 415

线上烟测：

```text
plain verify 200
gzip verify 200
plain exchange 200
gzip exchange 200
bad gzip 400
br 415
```

未加响应压缩；未推 GitHub。
