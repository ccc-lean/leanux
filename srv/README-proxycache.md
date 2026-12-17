# Srv.Cache / Srv.Proxy（leanux v0.2.5）

## Srv.Cache — Redis 風格 KV cache

- RESP 協定子集純 Lean 解析/編碼：`Resp`（simple/error/integer/bulk/array）、
  `parse`（回 ok/incomplete/error，支援 pipelining 前綴解析）、
  `Resp.encode` / `Resp.encodeCommand`、`commandArgs`。
- KV store：`Store = Std.HashMap String Entry`，Entry 含 value（ByteArray）
  與到期時間（monotonic ms）；`exec` 為純函數（nowMs 注入，可單元測試）。
  命令：PING、SET（EX/PX）、GET、DEL（多 key）、EXPIRE、TTL、INCR。
  到期為 lazy 檢查（存取時判定），TTL 回 -2（不存在）/-1（無到期）/秒數。
- Server：epoll 單執行緒事件迴圈（Net.Epoll，edge-triggered，比照 Redis
  模型），每連線 in/out buffer，partial send 以 EPOLLOUT 續送；
  `Server.start/step/run/close`，或 `Srv.Cache.serve host port` 阻塞跑。
- 定理：`getValue_set`（SET 無到期後 GET 必得原值）、
  `expired_mono`（到期單調性）。

限制：key 以 UTF-8 String 存（非 UTF-8 key 會被 fromUTF8! 替換）；
無持久化、無淘汰策略、無 AUTH/SELECT 等命令；單執行緒（多核需
SO_REUSEPORT 多 process，後續）。

## Srv.Proxy — TCP reverse proxy

- accept → 輪詢挑 upstream → connect → epoll 雙向轉發；
  多 upstream round-robin，連線失敗標記不健康並換下一個。
- 健康檢查：啟動時 + 每 5 秒 connect 探測全部 upstream，
  跳過不健康者（全不健康時仍照輪詢嘗試）。
- `Server.start/step/run/close`，或 `Srv.Proxy.serve host port upstreams`。

v0.5 起 splice 零拷貝轉發（失敗 fallback buffer）+ idle 連線池，見 README-perf.md。限制：
本版未做；upstream connect 與健康探測為阻塞式，連到不回應的遠端
upstream 會卡住事件迴圈（localhost/內網無此問題）；無連線池
（每 client 一條 upstream 連線）、無 HTTP 層路由（純 TCP）。

## 測試

```sh
sh srv/tests/run-proxycache.sh
```

手動編 Net + Srv.Cache/Proxy 模組（不依賴 lakefile Srv 接線），
跑 RESP/store 單元測試，再起 cache/echo×2/proxy 以 python socket
實測 SET/GET/INCR/TTL/到期/pipelining 與雙 upstream 輪詢轉發。
