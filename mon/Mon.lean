import Mon.Types
import Mon.Collect
import Mon.Store

/-!
# Mon — 監控棧核心（leanux v1.9）

- `Mon.Types`：Sample、seriesKey、parseFloat?、nowEpochMs。
- `Mon.Collect`：/proc 採集（cpu/mem/load/net/disk）、Prometheus
  exposition 解析/渲染、HTTP scrape。
- `Mon.Store`：記憶體 ring + append-log 持久化、retention、
  downsample（1m/5m/1h）、range/rate/avg/min/max 查詢。

告警與 dashboard 為 v1.9 後續部分，建在本層之上。
-/
