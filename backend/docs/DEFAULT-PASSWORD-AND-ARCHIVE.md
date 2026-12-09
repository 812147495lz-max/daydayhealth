# 默认密码、每人档案、90 天归档

## 1. 新用户默认密码

CSV 中新增的用户，首次登录使用：

```text
123456
```

后端在第一次登录时自动创建账号，并把 `reset_password` 设为 `true`。

登录成功响应：

```json
{
  "token": "wb_...",
  "cf_access_client_id": "...",
  "cf_access_client_secret": "...",
  "must_change_password": true
}
```

前端必须：

1. 提示“当前为默认密码 123456，请立即修改”；
2. 登录后立刻进入修改密码页；
3. 调用：

```http
POST https://brain.assummarry.top/api/v1/auth/change-password
Authorization: Bearer <token>
CF-Access-Client-Id: ...
CF-Access-Client-Secret: ...
```

```json
{
  "current_password": "123456",
  "new_password": "用户的新密码"
}
```

4. 改成功后清除 `must_change_password`，再进主界面。

服务端强制：

```text
must_change_password=true 时
  /api/v1/workouts/sync   -> 403 password_change_required
  /api/v1/sync/status     -> 403 password_change_required
  /api/v1/auth/change-password -> 允许
```

所以前端即使不拦，也读不到训练数据，只能先改密。

当前测试账号：

```text
test1  / 123456 / must_change_password=true
feitian / 123456 / must_change_password=true
assummarry 保持原密码，不重置
```

## 2. CSV 格式

```csv
username,opengym_name,last_login_at,anomaly,locked,reset_password
assummarry,assummarry,2026-11-05T06:16:50Z,false,false,false
feitian,feitian,2026-11-05T06:16:24Z,false,false,true
test1,,2026-11-05T06:16:43Z,false,false,true
```

- 第 2 列是 openGym 显示名，不是随机 ID；
- `test1` 第 2 列为空，表示不映射 openGym，数据为空；
- `reset_password=true` 表示下次登录后必须改密码。

## 3. 每人档案目录

```text
/vol1/1000/docker/whalebrain-profiles/
  assummarry/
    profile.json
    workouts.json
    changes.jsonl
  feitian/
    profile.json
    workouts.json
    changes.jsonl
  test1/
    profile.json
    workouts.json
    changes.jsonl
```

- `profile.json`：账号、openGym 映射、上次登录、归档状态；
- `workouts.json`：该用户训练数据的唯一数据源；
- `changes.jsonl`：该用户的变更日志（API 游标仍用 SQLite 的 changes 索引）。

## 4. 冰山归档

```text
/vol1/1000/docker/whalebrain-archive/<username>/<时间>/
  profile.json
  meta.json
```

规则：

- 每天扫描一次 CSV；
- CSV 不可读/为空 → 中止，不删任何东西；
- CSV 里没有的用户：
  - 撤销 Token；
  - 删除 openGym 映射；
  - 删除 WhaleBrain 训练索引；
  - 把 `profile.json` 移入 archive；
  - 保留 90 天；
- 90 天内重新加回：
  - 恢复 profile（其他数据）；
  - 密码重置为 `123456`；
  - 强制改密码；
  - 训练数据从 openGym 重新导入；
- 90 天后仍未加回：
  - 删除 WhaleBrain 账号/档案/归档；
  - **绝不动 `/opengym-data` 原始数据**。

## 5. 当前完成度

已完成：

- 默认密码 123456 + `must_change_password`；
- 每人 `profile.json` / `workouts.json` 文件夹；
- `workouts.json` 是训练数据的唯一数据源；
- API 全量同步从 `workouts.json` 读取，增量同步用 JSON 中的 workout + SQLite 的 changes 索引；
- 每个用户有 `profile.json` / `workouts.json` / `changes.jsonl`；
- SQLite 的 `workout_exercises` / `workout_sets` 已清空；
- SQLite 仅保留账号、Token、openGym 映射、workout 索引、changes 索引、游标、归档状态；
- 每日 CSV 对齐；
- 90 天 archive/restore/purge；
- `test1` 和 `feitian` 已按默认密码初始化。

验证：

```text
54 个 pytest 通过
真实 assummarry 全量 sync -> 200
workout 来自 workouts.json，6 个 exercises
changes.jsonl 已回填历史变更
```

注意：

- 不要再调用旧的 `profiles.export_workouts()` 从 SQLite 覆盖 JSON；
- SQLite 的 workout_exercises / workout_sets 是历史空表，API 不再读取。
