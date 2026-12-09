# 健康数据回传接口 v1

## 认证

```http
POST https://brain.assummarry.top/api/v1/health/batch
Authorization: Bearer <token>
CF-Access-Client-Id: ...
CF-Access-Client-Secret: ...
Content-Type: application/json
```

- 必须已完成改密；`must_change_password=true` 返回 `403 password_change_required`；
- 只能写入当前 Bearer 对应用户的档案，不能指定别的用户。

## 请求

```json
{
  "schema_version": 1,
  "device": {
    "name": "iPhone",
    "os": "iOS 26"
  },
  "samples": [
    {
      "category": "activity",
      "type": "step_count",
      "source": "apple_health",
      "source_id": "com.apple.health",
      "external_id": "uuid",
      "start_at": "2026-11-05T00:00:00+08:00",
      "end_at": "2026-11-05T23:59:59+08:00",
      "local_date": "2026-11-05",
      "utc_offset_seconds": 28800,
      "value": 8234,
      "unit": "count",
      "recording_method": "automatic",
      "version": 1,
      "metadata": {}
    }
  ]
}
```

限制：

```text
每批 1..1000 条
单条 category/type 必须是允许值
start_at 必须带时区
end_at 省略时等于 start_at
value / value_text / value_json 至少一个
```

## 类别

```text
activity
heart
sleep
body
workouts
vitals
nutrition
mindfulness
symptoms
medications
other
```

## 响应

```json
{
  "schema_version": 1,
  "accepted": 1,
  "updated": 0,
  "duplicates": 0,
  "rejected": 0,
  "categories": {"activity": 1},
  "errors": []
}
```

- `accepted`：新写入；
- `updated`：同一去重键的新版本；
- `duplicates`：重复，不写新行；
- `rejected`：校验失败；
- 无效样本不会导致整批失败，有效样本仍会写入。

## 去重

### 有 external_id

```text
source + source_id + type + external_id
```

### 没有 external_id

```text
source + source_id + category + type + start_at + end_at
```

- 内容 hash 相同：重复；
- 版本更大：更新；
- 不同 source 的同一时间段：不是重复，保留（用于后续区间合并）。

## 文件

```text
/vol1/1000/docker/whalebrain-profiles/<username>/health/
  _index.sqlite
  <category>/<YYYY-MM>.jsonl
```

例如：

```text
health/activity/2026-11.jsonl
health/heart/2026-11.jsonl
health/sleep/2026-11.jsonl
```

- 每月一个文件；
- 原始样本按行追加；
- `_index.sqlite` 保存去重键、日期、类别、文件位置和内容 hash；
- 归档用户时，`health/` 随 profile 一起进入 90 天 archive；恢复时一起恢复；
- 90 天后清除 WhaleBrain 档案，不动 openGym。

## 后续

- 日汇总按需从原始样本重算，不用累加计数器；
- 高频类别（如 heart）如果文件过大，再拆成 `health/heart/YYYY-MM/DD.jsonl`；
- 前端先按 HealthKit 类型映射到本接口的 `category` / `type`。
