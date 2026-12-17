# 04 srv：高效能 server 套件

`srv/` 專為 Linux 設計：epoll edge-triggered 事件迴圈、sendfile
零拷貝、SO_REUSEPORT 多 worker、splice proxy、RESP cache。
網站框架（第 05 章）建在這一層上；直接用 srv 則是裸 handler。

## HTTP server

```lean
import Srv
open Srv

def main : IO Unit := do
  let _ ← serve { port := 8080, reusePort := true } fun req =>
    if req.target.startsWith "/static/" then
      staticHandler "/var/www" { req with target := (req.target.drop 7).toString }
    else
      pure (Response.text 200 "hello leanux\n")
```

- `Srv.Http`：HTTP/1.1 純 Lean 增量解析（Content-Length、chunked、
  pipelining）、response 建構、keep-alive 判定，附定理
- `Srv.Server`：單執行緒多連線非阻塞、TCP_FASTOPEN、idle timeout、
  handler 例外回 500、檔案 body sendfile + TCP_CORK 攢送
- `Srv.Static`：ETag/If-None-Match、Last-Modified、Range 206/416、
  MIME 表、index.html、路徑穿越防護 403；fd/stat 快取（1 秒 TTL）
- 多 worker：`serveWorkers config workers handler`（fork +
  SO_REUSEPORT，workers=0 為核數，父行程監督/重生/轉發 SIGTERM）

## Proxy 與 Cache

```lean
-- TCP reverse proxy：round-robin + 健康檢查 + splice 零拷貝 + 連線池
Srv.Proxy.serve "127.0.0.1" 9000 [("127.0.0.1", 8001), ("127.0.0.1", 8002)]
-- Redis 風格 KV cache（RESP：PING/SET EX·PX/GET/DEL/EXPIRE/TTL/INCR）
Srv.Cache.serve "127.0.0.1" 6379
```

Cache 的 store 是純函數（nowMs 注入）附定理；proxy splice 失敗
自動 fallback buffer 轉發，`Proxy.Server.stats` 可查統計。

## io_uring（未實機驗證）

`Srv.Uring` 直接 syscall（不依賴 liburing）：fixed buffers、
batch submit、accept/read/write。**VM sandbox seccomp 擋
io_uring_setup，runtime 未驗證**——在無 seccomp 的 Linux 跑
`sh srv/tests/run-uring.sh` 後才算支援，文件與 roadmap 都如此標示。

## 效能數字（誠實版）

wrk -t2 -c16 -d5s loopback：單 worker /hello 46–48k RPS、
/static sendfile 35–38k；nginx 單 worker 65k/51k，leanux 約
0.72 倍。延遲 leanux avg 0.7–2.3ms 優於 nginx 2.5–5.5ms。
4 worker 在本 VM 無增益（cgroup 約 1.5 核，nginx 同樣無增益），
真多核擴展未驗證。詳見 srv/README-perf.md。

限制：handler 同步執行於事件迴圈（阻塞卡全部連線）；
HTTP/1.1（TLS/H2 見第 06 章）；IPv4（Net 層已有 v6，srv 未接）。
