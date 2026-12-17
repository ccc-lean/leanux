# Srv.Uring / Srv.UringServer — io_uring 非同步 I/O 與完整 server

leanux v0.2.5 高效能 server 套件的 io_uring 後端。直接 syscall
`io_uring_setup/enter/register`，不依賴 liburing（環境無 liburing headers，
只用核心標頭 `linux/io_uring.h` 的結構定義）。

## 檔案

- `Srv/Uring.lean` — Lean API（`Srv.Uring`、`Srv.Cqe`）
- `Srv/UringServer.lean` — io_uring 完整 HTTP server（v1.2）：
  multishot accept + provided buffer ring recv + write，
  純函數狀態機 `step` + IO 迴圈 `serveUring`，handler 介面同 `Srv.serve`
- `tests/UringServerCheck.lean` + `tests/run-uring-server.sh` —
  狀態機模擬測試（27 項，任何環境）+ 實機冒煙（自動偵測）
- `tests/bench-uring.sh` — wrk benchmark（實機）
- `README-ebpf-afxdp-eval.md` — eBPF 載入 / AF_XDP 可行性評估
- `c/leanux_uring_shim.c` — C shim（符號 `leanux_uring_*`）：
  ring mmap（SQ/CQ/SQEs，支援 SINGLE_MMAP）、SQE 填寫、CQE 收割、
  pending buffer 管理、fixed buffers 註冊
- `tests/UringCheck.lean` + `tests/run-uring.sh` — 編譯連結式測試

## 用法

```lean
import Srv.Uring
open Srv

-- 建立 ring（entries 會 round up 到 2 的冪；sqpoll 預設關）
let r ← Uring.create 256

-- submit* 只填 SQE，可批次；flush 一次提交；waitCqe 收割
r.submitAccept listenFd 1
r.submitNop 2
let _ ← r.flush
match ← r.waitCqe 5000 with   -- timeoutMs；-1 無限等、0 只收割現有
| some c => IO.println s!"userData={c.userData} res={c.res}"
| none   => IO.println "timeout"

-- read/write（offset -1 = 目前位置，socket 必須 -1）
r.submitRead connFd 4096 10
r.submitWrite connFd "hello".toUTF8 11
let cqes ← r.waitCqes 2        -- 批次收割

-- fixed buffers（註冊後不可更改，需 close 重建）
r.registerBuffers 64 4096
r.submitReadFixed connFd 0 4096 20
-- 完成後：r.fixedGet 0 cqe.res.toUInt32
-- write 前：r.fixedPut 0 data; r.submitWriteFixed connFd 0 len 21

r.close
```

`Cqe.res`：read/write = bytes 數、accept = 新 fd、nop = 0，負值 = `-errno`。
`Cqe.data` 僅 read 非空（C 側配置 buffer、完成時複製回 Lean 並釋放）。

fd 輔助（避免依賴 Net/Sys）：`openFileFd`、`closeFd`、`tcpListenFd`
（127.0.0.1，回 `(fd, port)`）、`tcpConnectFd`、`sendFd`、`recvFd`。

## v1.2 擴充 API

```lean
-- multishot accept：一個 SQE 多個 CQE，cqe.hasMore=false 表示終止需重 arm
r.submitAcceptMultishot listenFd 1
-- provided buffer ring recv：核心選 buffer，bid = cqe.bufferId?
r.registerPbufRing 7 256 16384          -- bgid, count(2 的冪), bufSize
r.submitRecvProvided connFd 7 2         -- multishot:=true 需 kernel >= 6.0
let data ← r.pbufGet 7 bid cqe.res.toUInt32
r.pbufRecycle 7 bid                     -- 取完必須 recycle，否則 -ENOBUFS
-- linked SQE：前者失敗後者 -ECANCELED（hard:=true 則必執行）
r.submitWrite connFd data 3; r.linkLast; r.submitClose connFd 4
r.submitCancel targetUserData 5         -- 取消 op
let feats ← r.features                  -- IORING_FEAT_* 位元
```

核心需求：multishot accept / pbuf ring >= 5.19、multishot recv >= 6.0。
舊核心 accept 以 -EINVAL 完成，UringServer 狀態機自動 fallback 單發。

## UringServer 用法

```lean
import Srv.UringServer
open Srv
def main : IO Unit := do
  let _ ← UringServer.serveUring { port := 8080 }
    (fun req => return Response.text 200 "hello\n")
```

設定 `UringServer.UringConfig`：port/entries/bgid/bufCount/bufSize/
backlog/reusePort（多 worker 各一 ring）/maxConns/maxRequests。
file body 會讀入記憶體送出（不走 sendfile，大檔請用 epoll 版）；
handler 同步執行於事件迴圈（同 epoll 版限制）。

## 測試

```sh
sh srv/tests/run-uring.sh          # Uring 低階 op（含 v1.2 新 op）
sh srv/tests/run-uring-server.sh   # 狀態機模擬 27/27 + 實機冒煙
sh srv/tests/bench-uring.sh        # wrk benchmark（實機）
```

涵蓋：setup、nop、批次、timeout、檔案/fixed buffer read/write、
TCP echo、multishot accept ×2、pbuf recv+recycle、linked chain、
cancel -ENOENT、submitClose；UringServer 狀態機模擬涵蓋
accept/recv/send/handlerDone 全轉移、pipelining、half-close、
ENOBUFS rearm、EINVAL fallback、maxConns、parse error 400。

### 實機驗證步驟（無 seccomp 限制的 Linux）

1. 確認可用：`cat /proc/sys/kernel/io_uring_disabled` 應為 0；
   容器需 `--security-opt seccomp=unconfined`（或放行 io_uring_* syscall）。
2. `sh srv/tests/run-uring.sh` — 應全 PASS（16 項）。
3. `sh srv/tests/run-uring-server.sh` — 模擬 27/27 + 實機冒煙 PASS
   （curl /hello、POST /echo、404、maxRequests 自行結束）。
4. `sh srv/tests/bench-uring.sh 5 16` — wrk 數字與 epoll 版
   （README-perf.md：單 worker ~47k RPS）同條件對照後回填本檔。

### ⚠️ 目前環境限制（誠實標示）

雲端 VM（kernel 7.0.0-57-generic、`io_uring_disabled=0`）2026-12-17
重測：`io_uring_setup` 仍回 **EPERM（errno=1）**——sandbox seccomp
filter（`Seccomp: 2`、5 個 filter）擋下 io_uring syscall，與權限無關
（bpf/AF_XDP/AF_PACKET 同樣 EPERM，見 README-ebpf-afxdp-eval.md）。
因此：UringCheck 在此環境誠實回報 `0/1`；UringServer 的 **IO 路徑
未實測**，但純狀態機模擬測試 27/27 全過、全部程式碼編譯連結
無警告（`lake build Srv.UringServer` 通過）。實機驗證照上方步驟。

## 限制與後續

- 單一 ring 非 thread-safe：一個 ring 一個執行緒提交/收割
  （多 worker 模型請每 worker 一個 ring + SO_REUSEPORT）。
- accept 不回 peer 位址（addr 留空）；需要時再擴充。
- v1.2 已做：multishot accept、provided buffer ring、linked SQE、
  cancel/close op、features 查詢（皆待實機驗證，見上）。
- 未做：registered files、multishot recv 的 server 整合
  （API 已備 `submitRecvProvided (multishot:=true)`，server 用單發
  rearm 較穩）、send zero-copy（IORING_OP_SEND_ZC）、SQPOLL 實測
  （開關已留 `Uring.create entries true`）。
- UringServer：單執行緒單 ring；accept 錯誤 rearm 無延遲
  （EMFILE 持續時可能忙迴圈）；無 idle timeout / signal 優雅停止
  （maxRequests 或外部 kill）；listen 只綁 127.0.0.1。
- shim pending buffer 以 userData 為鍵：in-flight op 的 userData
  必須唯一（UringServer 以 kind|connId|seq 編碼保證）。
