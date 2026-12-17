# Changelog

格式：每版摘要（依 git log 與 doc/roadmap.md）。日期皆 2026-12-17（雲端 VM 開發）。

## v1.9（2026-12-18）
- 監控棧 mon/：/proc 採集（cpu/mem/load/net/disk，node_exporter 命名）、
  Prometheus exposition 解析/渲染 + HTTP scrape、時序儲存（記憶體 ring +
  append-log 持久化、retention、downsample 1m/5m/1h、range/rate/avg 查詢；
  MonCheck 60 PASS）
- Svc.Alert 告警：規則解析、pending/firing/resolved 狀態機、hysteresis、
  silence/inhibit、log/webhook/exec sinks（AlertCheck 32/32）
- Web dashboard 範例（SVG sparkline、/api/metrics JSON、top processes）
  + `leanux top --dashboard` 入口

## v1.8（2026-12-18）
- Web 生產化：rate limit（token bucket/429）、Prometheus metrics + /metrics、
  結構化 JSON access log、設定檔、graceful shutdown（SIGTERM drain）
- TLS 多 worker（SO_REUSEPORT+fork、worker 重生、優雅退出；含 H2 over TLS）
- PostgreSQL SSL（sslMode disable/prefer/require/verify-ca/verify-full，
  TLSv1.3 實測）+ 連線池（有界/健康檢查/checkin rollback/壞連線重建）
- 容器 seccomp profile 自動套用（容器內 mount/keyctl/ptrace 被擋實測）
- strace struct 參數解碼（sockaddr/stat/timespec/pollfd/iovec，與系統 strace 對照）

## v1.7
- PostgreSQL client 純 Lean wire protocol（trust/cleartext/MD5/SCRAM-SHA-256）
- eBPF bytecode 組裝器 + bpf(2) shim（VM bpf() 被擋，實際載入未驗證）
- leanux 子命令補齊（strace/bpf/perf/fuse/dhcpd/dnsd/mqttd/sqlite/pg）、教學擴充

## v1.6
- admin/：storage 解析（btrfs/LVM/RAID）、ELF coredump 解析 + backtrace、
  cpio initramfs 產生/解析（GNU cpio 互通）、systemd unit 型別化產生器
- Admin.Sat DPLL solver（soundness 已證）+ PkgSolve 套件相依求解
  （與 apt-get -s 對照一致）；SELinux/AppArmor/PAM/NSS 只讀解析
- Svc.Desktop 桌面系統服務：通知、Secret Service、Avahi/NetworkManager
  骨架、mDNS 純 Lean、CUPS IPP（假服務冒煙 25/25）

## v1.5
- 硬體嵌入式（GPIO/I2C/V4L2/音訊等）：使用者決定先不要做，整版跳過

## v1.4
- proto/ 網路服務：DHCP、DNS 權威、NTP、TFTP、syslog、MQTT broker 子集
- BGP-4 / OSPFv2 學習版（編解碼、FSM、best path、SPF Dijkstra）
- Net2 解析/探測：nftables、WireGuard、nl80211、SocketCAN、Bluetooth
  （VM 多數介面被權限/硬體擋，誠實標示）

## v1.3
- kern/：ptrace strace 子集（x86_64 全 syscall 表、-f/-e/-c/attach）、
  ELF64/DWARF 純 Lean 解析（readelf 對照）
- FUSE：MemFS 純函數檔案系統 + libfuse3 傳輸（VM 無 /dev/fuse，
  實際掛載未驗證）
- perf_event/fanotify/audit/uevent/KVM 探測（被擋誠實回報）

## v1.2
- io_uring server（Srv.UringServer）與 shim 擴充
- 容器 runtime：OCI image 解包、overlay、namespace+veth 子集
  （權限允許範圍）
- lean-sh 完整化（函數/控制結構等，bash 對照測試）

## v1.1
- data/：SQLite 綁定（參數化 bind、交易、型別化解碼）、Redis client
  （複用 Srv.Cache RESP，與自家 cache 互通）、PostgreSQL wire
  protocol 評估（建議純 Lean，未實作）
- Svc.Sched：cron 排程 + 任務佇列（延遲/優先級/退避重試/恢復）
- Web urlDecode 中文修正；leanai 互通文件

## v1.0.0
- API 凍結文件（doc/api-freeze.md）與 1.x 相容政策
- 效能回歸基準：packaging/bench.sh + doc/benchmarks.md（退化門檻 80%）
- 安全稽核與解析器 fuzz（同版其他工作線）

## v0.9
- Web 成熟化：型別化路由 + OpenAPI /docs、WebSocket + SSE、multipart 上傳、
  gzip middleware、session 接 Srv.Cache、JWT 範例
- HTTP/2 over TLS（ALPN h2）
- tools 第四批：watch、grep regex、sed/awk 子集、tar/gzip、curl/nc/ss/ip 子集等

## v0.8
- 文件網站 + 教學章節、GitHub Actions CI、.deb 打包、release 流程文件

## v0.7
- ipc/ 層：memfd shared memory、eventfd/timerfd/signalfd、message queue、容器子集
- tools 第三批：find/xargs/tee/cut/tr/paste/seq/date/stat/file/
  md5sum/sha256sum/base64/hexdump/diff 等
- lean-sh 進階（&&/||、glob、job control、歷史）、lean-top 進階
  （per-CPU、kill、顏色、寬度自適應）、eBPF 唯讀列舉

## v0.6
- TLS server（OpenSSL shim、epoll 狀態機、SNI/ALPN；HTTPS ~31k RPS）
- HTTP/2 h2c 子集（HPACK 完整 Huffman、stream 多工；h2load ~50k req/s）
- D-Bus client（純 Lean 編解碼，session bus 實測）+ seccomp/landlock 沙箱

## v0.5
- 網站框架 Web（Flask 式路由/模板/middleware/session，留言板範例）
- srv 多 worker（SO_REUSEPORT + fork）、splice 零拷貝 proxy + 連線池、
  靜態檔 fd/stat 快取（單 worker ~47k RPS，約 nginx 0.72 倍）
- 真 netlink socket（介面/位址/路由/事件）+ IPv6

## v0.4
- 旗艦應用：lean-top（TUI 監控）、lean-sh（小型 shell）、log 分析器
- wrk 對照 nginx：leanux ~47k RPS vs nginx ~66k RPS（loopback）

## v0.3
- svc/：systemd unit 解析、journal 查詢、cgroup v2、namespace 列舉
- pkg/：dpkg status / apt index 解析（與 dpkg -l 對照一致）
- tty/：termios raw mode、ANSI、TUI widgets

## v0.2.5
- srv/ 高效能 server：epoll HTTP/1.1（keep-alive/pipelining/chunked）、
  sendfile 靜態檔（ETag/Range）、TCP reverse proxy、RESP KV cache
- io_uring shim（直接 syscall；VM seccomp 擋，待實機驗證）

## v0.2
- net/：TCP/UDP/unix socket、epoll、介面/路由資訊（/proc+/sys 子集）
- fs/：inotify、stat/chmod/xattr、walk/glob
- tools 第二批：grep/sort/uniq/du（與 GNU 對照）

## v0.1
- sys/：C shim syscall 層（spawn/kill/pipe/fd/poll/statvfs/uname/sysconf）
- proc/：純 Lean /proc 解析（stat/meminfo/process/net-dev/uptime/cpuinfo）+ 定理
- tools/：multi-call CLI 第一批（cat/wc/head/tail/ls/ps/free/df）
