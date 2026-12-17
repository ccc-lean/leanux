# srv — Linux 高效能 server 套件（leanux v0.2.5，v0.5 效能強化）

專為 Linux 設計，不做跨平台抽象。本批交付 epoll HTTP server；
Uring/Proxy/Cache 為平行批次。

## 模組

- `Srv.Http`：HTTP/1.1 純 Lean 增量解析（request line/headers、
  Content-Length、chunked 解碼、pipelining 消耗量）、response 建構、
  keep-alive 判定。附定理 `header?_cons_self`、`header?_nil`。
- `Srv.Server`：epoll edge-triggered 事件迴圈。單執行緒、多連線非阻塞、
  keep-alive + pipelining、SO_REUSEPORT（多 process worker）、
  TCP_FASTOPEN、idle timeout 清掃、handler 例外回 500。
  檔案 body 以 sendfile 零拷貝送出，headers+bytes 以 TCP_CORK 攢送。
- `Srv.Static`：靜態檔案 handler——sendfile、ETag/If-None-Match、
  Last-Modified/If-Modified-Since（IMF-fixdate 格式化/解析）、
  Range（206/416）、MIME 表、目錄 index.html、路徑穿越防護（403）。
- `c/leanux_srv_shim.c`：Net 未涵蓋的 syscall 薄層——非阻塞
  recv/send（區分 EAGAIN/EOF/錯誤）、accept4(SOCK_NONBLOCK)、
  sendfile、splice（proxy 用）、TCP_CORK/TCP_FASTOPEN。符號 `leanux_srv_`。

## 用法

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

`bindServer` + `Server.port` + `Server.run` 可分開用（port 0 查實際埠、
`maxRequests`/`stopRef` 停止，測試與 benchmark 用）。

v0.5：`serveWorkers config workers handler` 多 process worker
（fork + SO_REUSEPORT，workers=0 為核數，父行程轉發 SIGTERM）；
靜態檔 fd/stat 快取（1 秒 TTL）。效能數字與限制見
[README-perf.md](README-perf.md)。

## 建置與測試

```sh
sh srv/build.sh        # 建 C shim
sh srv/tests/run.sh    # HttpCheck（解析單元 + server 實測）+ benchmark
```

主線整合：lakefile 加 `lean_lib Srv where srcDir := "srv"` 與
`srvShimO` target（比照 netShimO），執行檔 moreLinkObjs 加 srvShimO
（並需要 net/fs shim，因 Srv 依賴 Net.Epoll 與 Fs.Stat）。

## 實測（VM：Ubuntu 24.04、4 核、Lean 4.36.0）

- HttpCheck **22/22 passed**：解析（GET/CL/chunked/pipelined/needMore/
  error）、Range/日期/urlDecode/MIME、server 實測 GET、keep-alive
  pipelined ×2、POST echo、靜態檔 sendfile、Range 206、404、穿越 403。
- Benchmark（python 16 連線 keep-alive，各 8000 requests）：
  `/hello` 約 **30,000 RPS**；`/static/hello.txt`（sendfile）約 **28,000 RPS**。單執行緒事件迴圈、loopback、python client 本身
  可能是瓶頸，數字僅供量級參考，未與 nginx 對照。

## 限制

- handler 在事件迴圈內同步執行，阻塞會卡住所有連線；
  重運算請自行 `IO.asTask` 預算。
- HTTP/1.1 only；無 TLS、無 HTTP/2；`Expect: 100-continue` 未處理
  （body 到齊才解析，大 body 上傳 client 可能等逾時）。
- 連線表為 assoc list，數千連線時查找為線性；大規模場景待換 HashMap。
- IPv4 only（繼承 Net 層）。
