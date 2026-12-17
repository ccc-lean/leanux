# leanux

Lean 在 Linux 上的大總匯：系統程式設計、系統工具、高效能 server。
Linux-only，與跨平台的 [leanai](https://github.com/ccc-lean/leanai) 分工：
leanux 是系統層（對應 Python os/subprocess/psutil、Rust nix，
加上 coreutils/systemd 工具生態）。

原則：純 Lean 解析優先、syscall 才用薄 C shim；工具與 GNU/procps
原版交叉驗證；純函數附定理；未驗證介面誠實標示。見 doc/roadmap.md。

## v1.8

- Web 生產化（rate limit/metrics/log/設定檔/graceful shutdown）、TLS 多 worker
- PG SSL + 連線池、容器 seccomp 自動套用、strace struct 解碼

## v1.7

- PostgreSQL client 純 Lean（SCRAM）、eBPF bytecode 組裝器、子命令補齊、教學 49 頁

## v1.6

- admin/：storage/coredump/initramfs/unit 產生器、SAT 套件求解、SELinux/PAM 解析
- 桌面系統服務 dbus（通知/Secret/mDNS/IPP）

## v1.4

- proto/：DHCP/DNS/NTP/TFTP/syslog/MQTT server、BGP/OSPF、nft/WG/WiFi/CAN/BT 解析

## v1.3

- kern/：ptrace strace 子集 + ELF/DWARF、FUSE 邏輯層、perf/fanotify/udev/KVM 探測

## v1.2

- io_uring server（狀態機 27/27，實機待驗證）、容器 runtime（OCI/overlay/veth 25/25）
- lean-sh 完整化（控制結構/函數/算術，ShCheck 112/112、bash 對照 33/33）

## v1.1

- SQLite 綁定 + Web CRUD、Redis client（雙邊互通 27/27）、PG 純 Lean 評估
- cron 排程/任務佇列、leanai 互通設計

## v1.0

- 解析器 fuzz 16 萬案例 0 違規、安全稽核修正（走私/slowloris/穿越/session）
- API 凍結文件、CHANGELOG、標準化 benchmark

## v0.9

- Web：型別化路由/OpenAPI/WebSocket/SSE/multipart/gzip/JWT、session 接 Cache
- HTTP/2 over TLS 雙協定同 port；tools 第四批（regex/sed/awk/tar/gzip/curl/nc/ss/ip/watch/crontab）

## v0.8

- 文件網站產生器（34 頁、壞連結 0）+ 教學 10 章
- CI workflow、.deb 打包、release tarball

## v0.7

- ipc/（memfd/eventfd/timerfd/signalfd/mq）+ 容器子集（namespace/chroot/pivot_root）
- tools 第三批 18 工具（find/cut/tr/sha256sum/base64/diff/patch…，GNU 對照 44/44）
- lean-sh &&/||/glob/job control/歷史、lean-top per-CPU/kill/顏色、eBPF 列舉

## v0.6

- TLS server（OpenSSL，HTTPS ~31k RPS）、HTTP/2 h2c（HPACK+Huffman，h2load ~50k req/s）
- D-Bus client（純 Lean 編解碼）+ seccomp/landlock 沙箱實測

## v0.5

- `web/` 網站框架：Flask 式路由/模板/middleware/session，留言板範例（WebCheck 17/17）
- srv 多 worker + splice proxy + fd 快取：單 worker ~47k RPS（nginx ~65k，0.72 倍）
- netlink socket + IPv6（NetCheck 38/38，與 ip 指令對照一致）

## v0.4

- `app/` — lean-top（`leanux top`）、lean-sh（獨立 shell 執行檔）、log 分析器（`leanux log`）
- wrk 對照：leanux ~47k RPS vs nginx ~66k RPS（loopback，同機）

## v0.3

- `svc/` — systemd unit 解析、journal 查詢、cgroup v2、namespace
- `pkg/` — dpkg/apt 解析（與 dpkg -l 數量一致）
- `tty/` — termios raw mode、ANSI、TUI 元件（table/progress/sparkline）

## v0.2.5

- `srv/` — epoll HTTP server + sendfile 靜態檔（~29–38k RPS loopback）、
  io_uring（VM seccomp 擋 syscall，待實機驗證）、TCP proxy、RESP cache

## v0.2

- `net/` — socket/epoll/unix socket、介面與路由資訊
- `fs/` — inotify、stat/chmod/xattr、walk/glob
- tools 第二批：grep/sort/uniq/du

## v0.1

- `sys/`：syscall FFI（spawn/kill/pipe/fd/poll/statvfs/uname/sysconf）
- `proc/`：純 Lean 解析 /proc（stat/meminfo/process/net-dev/system）
- `tools/`：multi-call CLI `leanux <cat|wc|head|tail|ls|ps|free|df>`

建置與測試（Linux、Lean 4.36.0）：

```sh
lake build && lake build leanux
sh sys/tests/run.sh
lake env lean --run proc/tests/ProcCheck.lean
lake env lean --run tools/tests/ToolsCheck.lean
.lake/build/bin/leanux ps
```

與 GNU 差異：`wc -w` 以 Unicode 空白切分（同 Python；GNU 在 C locale
不計純中文 token）、`ls -l` 只印類型/大小/名、`df` 每路徑一行。
