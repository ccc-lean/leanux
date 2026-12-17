# srv 效能（v0.5）

## v0.5 做了什麼

- **多 worker**：`Srv.serveWorkers config workers handler`——fork N 個 worker
  （0 = 核數），各自 SO_REUSEPORT bind 同 port 跑 epoll 迴圈；父行程監督，
  SIGTERM/SIGINT 轉發、5 秒未退補 SIGKILL、worker 異常退出自動重生；
  子行程 PR_SET_PDEATHSIG，父被 SIGKILL 不留孤兒。
- **splice proxy**：每方向一條 pipe，client→pipe→upstream 雙向零拷貝；
  splice 失敗 fallback buffer 轉發（`Proxy.Server.stats` 可查 splice bytes /
  fallback 數 / 連線池重用數）。idle 連線池每 upstream 上限 8、30 秒逾時、
  checkout peek 驗證；假設 client 關閉即交易完成，half-close 協定設 poolSize 0。
- **靜態檔快取**：Server 層 fd 快取（path→fd，dup 後 sendfile）+
  Static 層 stat 快取，皆 1 秒 TTL（比照 nginx open_file_cache；
  TTL 內檔案修改可能回舊 size/ETag/內容）。熱路徑零 open/stat。
- **連線表**：assoc list → HashMap；epoll_ctl 只在 EPOLLOUT 狀態變化時呼叫。

## Benchmark（2026-12-17，VM 實測）

條件：Ubuntu VM，`nproc` 顯示 4 核但 cgroup CPU quota 約 1.5 核
（多 worker 在此環境無法真正擴展，nginx w1→w4 同樣無增益，見下表）；
loopback；wrk keep-alive；/hello 回 13 bytes 文字，/static/hello.txt
13 bytes 檔案 sendfile；nginx sendfile on、access_log off、reuseport。
機器同時有其他平行工作，數字為量級參考、非受控實驗室數據。

### wrk -t2 -c16 -d5s（roadmap 指定條件）

| server | /hello RPS | /static RPS |
|---|---|---|
| leanux 單 worker（v0.5 前 baseline，同日稍早、機器較忙） | 23,189 | 15,459 |
| leanux 單 worker（v0.5） | 46,181–47,970 | 34,822–38,055 |
| leanux 4 worker（v0.5） | 47,704–47,732 | 34,246–34,502 |
| nginx 1 worker | 64,890–65,352 | 50,727–53,121 |
| nginx 4 worker | 62,382–63,108 | 48,695–50,835 |

### wrk -t4 -c64 -d5s（擴展性補測）

| server | /hello RPS | /static RPS |
|---|---|---|
| leanux 單 worker | 42,758–47,387 | 34,958–35,895 |
| leanux 4 worker | 47,529–48,596 | 36,194–36,370 |
| nginx 4 worker | 69,271–71,380 | 50,409–51,605 |

誠實解讀：

- 單 worker /hello 約 nginx 單 worker 的 0.71–0.74 倍，/static 約 0.69–0.75 倍
  （v0.4 時約 0.5–0.7 倍；static 受 fd/stat 快取幫助最明顯）。
- 4 worker 在本 VM 幾乎無增益（+0–14%），主因 CPU quota ~1.5 核且 wrk 本身
  佔用；nginx 4 worker 同樣不比 1 worker 快，證明是環境上限而非實作問題。
  真 4 核機器上的擴展性未驗證。
- 延遲：leanux 單 worker avg 0.7–2.3ms 優於 nginx 2.5–5.5ms（同條件）；
  4 worker 時兩者 avg 都跳到 ~10.5ms（排程爭搶）。

## 測試

- `sh srv/tests/run.sh`：HttpCheck 22/22 + python benchmark
- `sh srv/tests/run-proxycache.sh`：unit 25/25 + 整合 11/11（splice 路徑）
- `sh srv/tests/run-perf.sh`：2 worker 冒煙（20 請求、SIGTERM 後子行程全退）、
  splice proxy 4MB sha256、half-close、連線池重用（conn id 驗證）

## 已知限制

- fork 後子行程只剩主執行緒：handler 內 IO.asTask 行為未保證。
- serveWorkers port=0 有探測競態，正式用給固定 port。
- fd/stat 快取 1 秒 TTL 內可能送舊內容（nginx open_file_cache 同取捨）。
- proxy 連線池假設 client 關閉即交易完成；upstream connect 仍阻塞式。
- IPv4 only；handler 同步執行（見 Server.lean 檔頭）。
