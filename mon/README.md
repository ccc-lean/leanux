# Mon — 監控棧核心（v1.9）

metrics 採集 + 時序儲存，告警/dashboard 建在本層之上。

## 模組

- `Mon.Types`：`Sample`（name/labels/tsMs/value）、`seriesKey`、
  `parseFloat?`（含科學記號/+Inf/NaN）、`nowEpochMs`。
- `Mon.Collect`：
  - `collectProc tsMs`：/proc 一次採集 cpu（per-cpu×mode 秒 counter）/
    mem/load/net/disk（diskstats）/uptime，metric 名比照 node_exporter。
  - `parseExposition` / `renderExposition`：Prometheus text format
    （HELP/TYPE、label 跳脫、科學記號、可選時間戳）。
  - `scrapeHttp target tsMs`：明文 HTTP/1.1 GET（chunked 可），
    貼 job/instance label；失敗回 `Except.error` 不擲例外。
- `Mon.Store`：
  - 記憶體 ring：`Store.insert/insertMany`，每 series cap 上限
    （預設 10000）丟最舊、同 ts 覆寫、亂序插入排序。
  - 持久化：`appendLog` / `loadLog` / `compactLog`（retention 重寫），
    值存 Float bits，roundtrip bit 精確。
  - 查詢：`queryRange` / `rate?`（counter reset 感知）/ `avg?` /
    `min?` / `max?` / `last?`。
  - `downsample points widthMs`：bucket 聚合 count/avg/min/max/last，
    寬度常數 `bucket1m`/`bucket5m`/`bucket1h`。
  - `Store.prune cutoffMs`：retention。

## 定理

`sortedLabels_perm/length`、`seriesKey_no_labels`、
`insertPoint_size_le_cap`（ring 上限）、`prune_points_ge`、
`queryRange_mem`、`bucketStart_le`、`lt_bucketStart_add`。

## 測試

```sh
sh mon/tests/run.sh   # 60 checks：純函數 + 真 /proc + log roundtrip + 真 scrape
```

## 限制

- scrape 僅明文 HTTP（無 TLS/auth）；chunked 解碼以字元計，
  非 ASCII body 的 chunk size（byte 計）可能錯位——metrics 為 ASCII 故可接受。
- `renderExposition` Float 6 位小數，roundtrip 非 bit 精確（log 格式才是）。
- CPU tick 換算假設 USER_HZ=100。
- Store 為 List series 線性查找；series 數千級以上需索引（後續）。
- rate 不做 Prometheus 式外推。
