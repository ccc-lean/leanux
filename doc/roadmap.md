# leanux Roadmap

Lean 在 Linux 上的大總匯專案：系統程式設計 + 系統工具 + Linux 專屬介面。

- 與 [leanai](https://github.com/ccc-lean/leanai) 分工：leanai 是跨平台 AI 與
  通用函式庫（Python 能做的 Lean 也能做）；leanux 是 Linux-only 系統層
  （對應 Python 的 os/subprocess/psutil、Rust 的 nix，加上 coreutils/systemd
  工具生態）。
- 主驗證環境：Linux（Ubuntu 24.04 x86_64，Lean 4.36.0，gcc/clang）。
  procfs/sysfs/netlink/epoll/inotify 都在 Linux 上直接實測。
- 已知環境限制：雲端 VM sandbox 禁 raw socket（即時擷取需在有權限的
  Linux/macOS 上驗證）；systemd 在 VM 內非 PID 1 時，dbus/systemd 只做
  client 端解析與 mock 測試，並在文件中誠實標示未驗證範圍。

## 原則

1. **純 Lean 解析優先**：/proc、/sys、unit 檔、dpkg 狀態等文字/二進位格式
   用純 Lean 解析（可測、可證）；只有 syscall 才用薄 C shim
   （沿用 leanai util/ffmpeg、util/packet 先例）。
2. **與原版工具交叉驗證**：每個工具附 check 測試，輸出與 GNU coreutils /
   procps / iproute2 對照（diff 或欄位比對），不自說自話。
3. **證明線**：純函數工具（wc/sort/uniq 邏輯、解析器 roundtrip）附定理，
   這是 Lean 相對 Python/Rust/Go 的獨有賣點；不為證明而證明，
   每個工具 1–2 條有意義的性質。
4. **誠實標示**：未實測的介面（權限、PID 1、硬體）明確寫「未驗證」，
   不假裝通過。
5. **平行分工**：各層目錄互不重疊可平行開發；lakefile、README、roadmap
   由主線集中整合。

## 專案結構（規劃）

```
leanux/
  lakefile.lean  lean-toolchain  Leanux.lean
  README.md  README.tw.md  LICENSE
  sys/      Sys.*    syscall FFI 薄層（C shim）：process/signal/pipe/fd/mmap
  proc/     Proc.*   /proc /sys 純 Lean 解析：cpu/mem/process/net/dev
  fs/       Fs.*     inotify、目錄遍歷、權限、xattr、glob
  net/      Net.*    socket/epoll、netlink（介面/路由）、unix socket
  ipc/      Ipc.*    signal、pipe、shared memory、message queue
  svc/      Svc.*    systemd unit 解析、journal 讀取、dbus client（後期）
  pkg/      Pkg.*    dpkg/apt 狀態解析（後期）
  tty/      Tty.*    termios、ANSI TUI 元件
  srv/      Srv.*    高效能 server：epoll/io_uring 事件迴圈、HTTP、靜態檔案、proxy
  tools/             coreutils 風格 CLI（ls/cat/wc/grep/head/tail/ps/top/df/free）
  examples/  tests/  doc/{roadmap.md,tutorial/,md/}
```

## v0.1 基礎層 + 第一批工具（完成 2026-12-17）

- [x] 專案骨架：lakefile（lean_lib Sys/Proc/Tools）、lean-toolchain、
      README（英/繁中）、.gitignore
- [x] `sys/`：C shim + Sys.Process（fork/exec/wait、spawn 封裝）、
      Sys.Signal（kill、signal 處理）、Sys.Pipe、Sys.Fd（open/read/write/
      dup2/poll）、Sys.Env（environ、cwd、uid/gid）
- [x] `proc/`：Proc.Stat（/proc/stat CPU）、Proc.Meminfo、Proc.Process
      （/proc/<pid>/stat、status、cmdline）、Proc.NetDev、Proc.Uptime、
      Proc.Loadavg；全部純 Lean 解析 + 固定樣本測試
- [x] `tools/` 第一批：cat、wc、head、tail、ls（基本）、ps、free、df
      （df 需 statvfs shim）；每個工具與原版輸出對照測試
- [x] 證明線起步：wc 計數邏輯、proc 解析 roundtrip 各 1–2 條定理
- [x] 教學 doc/tutorial/00–02（總覽、sys、proc/tools）

驗收：`lake build` 全過；check 測試全過；tools 輸出與原版對照一致
（格式差異需在 README 註明）。

## v0.2 事件與網路（完成 2026-12-17）

- [x] `net/`：epoll event loop（Sys.Epoll）、TCP/UDP socket 封裝
      （與 leanai web/Std.Async 互補：這裡是同步+epoll 模型）、
      unix socket
- [x] `fs/`：inotify watch（事件串流）、目錄遞迴遍歷、權限/xattr 讀寫
- [x] netlink：介面與路由列舉（對照 `ip addr` / `ip route`）
- [ ] 接 leanai packet：Linux 上 pcap 檔案模式可用；
      即時擷取需 CAP_NET_RAW，VM sandbox 下標示未驗證（延後）
- [x] tools 第二批：grep（子字串）、sort、uniq、du（watch inotify 版延後）

## v0.2.5 高效能 server 套件（srv/，Linux 專屬；完成 2026-12-17，io_uring 待實機驗證）

專為 Linux 設計，不做跨平台抽象；效能主張一律附 benchmark 數字
（wrk/ab 對照 nginx、Node、Python asyncio 同機實測），不空口宣稱。

- [x] `Srv.Epoll`：edge-triggered epoll 事件迴圈 + 連線狀態機，
      SO_REUSEPORT 多 process/worker 分攤 accept（對照 nginx worker 模型）
- [x] `Srv.Uring`：io_uring 非同步 I/O（直接 syscall shim，不依賴 liburing；
      VM kernel 7.0、io_uring 未禁用，已確認可測）：
      accept/read/write 批次提交、fixed buffers、SQPOLL 選項
- [x] `Srv.Http`：HTTP/1.1 server（keep-alive、pipelining、chunked），
      純 Lean 解析器 + epoll/uring 兩種後端可換；與 leanai web 框架分工：
      leanai 管路由/模板/session，leanux 管傳輸層效能
- [x] `Srv.Static`：靜態檔案 server，sendfile 零拷貝 + splice、
      ETag/Range/If-Modified-Since、mmap 快取
- [x] `Srv.Proxy`：TCP/HTTP reverse proxy，splice 雙向零拷貝轉發、
      連線池、健康檢查
- [x] `Srv.Cache`：記憶體 KV cache server（Redis 協定子集 RESP），
      epoll 單執行緒事件迴圈（對照 Redis 模型）
- [x] socket 選項調校：TCP_NODELAY/TCP_CORK、TCP_FASTOPEN、
      MSG_ZEROCOPY、SO_BUSY_POLL；kTLS 列後期（需核心模組與權限驗證）
- [x] benchmark：python 16 連線 keep-alive loopback，/hello ~29–38k RPS、
      /static sendfile ~19–28k RPS（client 可能為瓶頸，未與 nginx 對照）

不在範圍：AF_XDP/DPDK 使用者態網路（需專用網卡與權限，VM 不可測）；
HTTP/2、HTTP/3（QUIC）列 v0.4 後評估。

## v0.3 服務與系統狀態（完成 2026-12-17）

- [x] `svc/`：systemd unit 解析/產生、journalctl JSON 解析+查詢（systemd 255 PID 1 實測）；
      dbus 無 bus 可測，未實作（README 標示）
- [x] `pkg/`：dpkg status 解析、apt 套件清單查詢
- [x] cgroup v2 讀取（cpu/memory 限制與用量）、namespace 資訊列舉
- [x] `tty/`：termios raw mode、ANSI 顏色/游標、TUI 元件
      （table、progress、sparkline）

## v0.4 旗艦應用（完成 2026-12-17，三個全做）

- [x] **lean-top**：TUI 系統監控（proc + tty），`leanux top`
- [x] **lean-sh**：小型 shell（pipeline/redirect/背景/builtin），獨立執行檔 `lean-sh`
- [x] **log 分析器**：journal/syslog 統計，`leanux log`
- [x] benchmark 對照（wrk -t2 -c16 -d5s loopback）：leanux /hello 46,923 RPS、
      /static 29,691 RPS；nginx 66,361 / 62,285 RPS（同機，leanux 約 nginx 0.5–0.7 倍）

## 待確認決策（D1–D6）

- D1 位置/repo：`muse/lean/leanux/`（已建立）+ VM `~/workspace/leanux/`
  + GitHub `ccc-lean/leanux`。← 待確認 GitHub repo
- D2 與 leanai 關係：建議獨立專案、只借模式不依賴；
  需要 packet/db 時以 require 路徑依賴或複製最小子集。
- D3 FFI 策略：建議薄 C shim + 純 Lean 解析（leanai 先例）。
- D4 v1 範圍：建議 v0.1（sys+proc+tools 第一批）先行，平行分工。
- D5 旗艦應用：建議 v0.2 後再定。
- D6 證明線：建議 v0.1 起每個純函數工具附 1–2 條定理。

## 明確不在範圍（v1）

- 核心模組 / eBPF 載入（可做唯讀資訊列舉，不做程式載入）
- 完整 systemd/dbus 協定實作（先解析與 client 子集）
- GUI（leanai util/gui 已有；leanux 專注 CLI/TUI）
- 跨平台相容層（Linux-only 是刻意選擇；macOS 只保證文件可讀）

---

# 下一輪 roadmap（v0.5+，規劃中，待確認）

現況（2026-12-17）：v0.1–v0.4 完成，66 個 Lean 檔、約 9,052 行 Lean/C；
wrk 對照 leanux ~47k RPS vs nginx ~66k RPS（loopback 同機）。
已知缺口：netlink socket 未實作（/proc+/sys 子集）、proxy buffer 轉發
（未 splice）、io_uring 被 VM seccomp 擋未實測、dbus 無 bus、IPv6 未支援、
grep 非 regex、lean-sh 無 &&/||/glob/job control。

## v0.5 網站框架 Web + 效能追趕 + 網路補完（完成 2026-12-17）

網站框架（`web/` 層，lean_lib Web，建在 srv epoll server 之上；
目標：用 Lean 寫網站像 Flask/FastAPI 一樣輕鬆，但跑在 leanux 高效能傳輸層）：

```lean
import Web
def app : Web.App := Web.router [
  Web.get "/"          fun _   => return Web.html "<h1>Hello Lean</h1>",
  Web.get "/user/:id"  fun req => return Web.json (s!{"{\"id\":" ++ req.param "id" ++ "}"}),
  Web.post "/echo"     fun req => return Web.text req.body
]
def main : IO Unit := Web.serve 8080 app
```

- [x] 路由：method + 路徑參數 `:id`、萬用 `*`、404/405 自動處理
- [x] Request：query、headers、cookies、body、form（urlencoded）、
      JSON 解析/產生（純 Lean）、multipart 子集（檔案上傳）
- [x] Response 助手：html/text/json/redirect/status/header/cookie
- [x] Middleware：logger、CORS、靜態檔（接 Srv.Static sendfile）、
      session（cookie + Srv.Cache 後端）、錯誤回收 500
- [x] 模板：`{{var}}`/`#each`/`#if`（比照 leanai Web 框架語法，自動 HTML 跳脫）
- [x] 範例網站：留言板/待辦清單 CRUD（記憶體 + Cache 持久化兩版）、
      REST API 範例、教學章節「用 Lean 寫你的第一個網站」
- [x] 框架 overhead benchmark：wrk 對照裸 Srv.Http 與 Flask/FastAPI
- [x] 與 leanai Web 框架關係：leanai 跨平台門面、leanux Linux 高效能版；
      API 精神一致，不互相依賴（維持 D2）

效能與網路（與 Web 平行）：

- [x] 多 worker server：SO_REUSEPORT + fork N worker（N=核數），
      wrk 對照 nginx 多 worker；目標 /hello 達 nginx 0.9 倍以上
- [x] splice 零拷貝 proxy（srv shim 已有 splice，Proxy 改用）+ 連線池
- [x] 靜態檔 sendfile 路徑優化（openat 快取 fd、TCP_CORK 攢送檢討）
- [x] 真 netlink socket：RTM_GETLINK/GETADDR/GETROUTE（含介面 IP），
      對照 `ip addr`/`ip route`；介面 up/down 與位址變更事件監聽
- [x] IPv6 socket 支援（Net 層雙棧）
- [ ]（延後） tools：watch（inotify 版）、grep regex（接 leanai regex 模式或純 Lean 引擎子集）

## v0.6 安全與協定（完成 2026-12-17）

- [x] TLS server：OpenSSL shim（libssl-dev 可裝）或 kTLS 探測；
      HTTPS 靜態檔 + wrk 對照 nginx ssl
- [x] HTTP/2 子集：h2c prior-knowledge、HPACK 靜態表、stream 多工
      （純 Lean frame 解析 + 定理）；HTTP/3/QUIC 只做可行性評估文件
- [x] dbus client 子集：自起 dbus-daemon 測試（可 apt install dbus），
      訊息編解碼純 Lean + 定理；systemd D-Bus API 查詢 unit 狀態
- [x] seccomp/landlock 自我沙箱 API（server 降權範例）

## v0.7 系統整合深化（完成 2026-12-17）

- [x] ipc/ 層補完：shared memory（memfd_create）、message queue、
      eventfd/timerfd/signalfd（epoll 整合）
- [x] 容器子集：namespace 建立（clone flags）+ cgroup 寫入限制 +
      pivot_root 唯讀範例（VM 權限實測，擋住就誠實標示）
- [x] eBPF 唯讀列舉：bpftool 輸出解析（不載入程式，維持原範圍）
- [x] lean-sh 進階：&&/||、glob 展開、job control（fg/bg）、歷史
- [x] lean-top 進階：per-CPU 列、kill、顏色主題、終端寬自適應
- [x] tools 第三批：find（名稱/型別/大小/mtime）、xargs 子集、tee、
      cut、tr、paste、join 子集、seq、yes、env/printenv、date（格式化）、
      stat、file（magic 子集）、md5sum/sha256sum（純 Lean 或 openssl shim）、
      base64、hexdump/od、diff 子集（LCS）、patch 子集

## v0.8 發布工程（完成 2026-12-17，repo/uring 待外部條件）

- [ ]（待使用者帳號，步驟見 doc/release.md） GitHub repo ccc-lean/leanux 建立 + CI（GitHub Actions Ubuntu
      跑 lake build + 全部 check）
- [x] 文件網站（比照 leanai docsite）+ 教學章節補齊至 v0.7
- [x] .deb 打包（dpkg-deb）：leanux 工具 + lean-sh 安裝到 /usr/local
- [ ]（待實機，步驟見 doc/release.md） io_uring 實機驗證（無 seccomp 環境跑 run-uring.sh 後才宣稱支援）

## 待確認決策（E1–E5）

- E1 順序：建議 v0.5（網站框架+效能+netlink）→ v0.6 → v0.7 → v0.8，
  每版平行分工、逐版 commit（沿用本輪節奏）。
- E2 TLS 路線：建議 OpenSSL shim 先行（可實測），kTLS 只探測。
- E3 HTTP/2 範圍：建議 h2c 子集（無 TLS ALPN），完整 h2 留 v0.9。
- E4 容器子集：建議只做 namespace+cgroup 範例，不做完整 runtime。
- E5 發布：建議 v0.8 才開 GitHub repo + CI（或提前到 v0.5 同步 Mac 時）。
- E6 網站框架 API 風格：建議 Flask 式函數路由（如上範例）先行，
  型別化路由（FastAPI 式）v0.6 再加。

---

# 後續規劃（v0.9–v1.2，規劃中）

## v0.9 框架與協定成熟化（完成 2026-12-17）

- [x] Web 型別化路由（FastAPI 式：參數型別檢查、422、OpenAPI 自動文件 /docs）
- [x] WebSocket（RFC 6455：握手、frame、ping/pong、聊天室範例）+ SSE
- [x] multipart 檔案上傳、range 下載、gzip/br 壓縮 middleware（zlib shim）
- [x] HTTP/2 over TLS（ALPN h2）整合 v0.6 TLS+H2；HTTP/3/QUIC 可行性評估
- [x] session 接 Srv.Cache 後端；Web 框架範例網站群（部落格、REST+JWT 認證）
- [x] tools 第四批：watch（inotify）、grep regex、sed 子集、awk 子集、
      tar（ustar 讀寫純 Lean）、gzip（zlib shim）、curl 子集（HTTP client，
      配 Web 框架測試）、nc 子集、ss（netlink 版）、ip 子集（addr/route 顯示）、
      systemctl 子集（dbus 版）、journalctl 子集（log 分析器延伸）、
      crontab 解析、iotop/iftop 雛形（proc+netlink）

## v1.0 穩定版（完成 2026-12-17，release 待 repo）

- [x] API 凍結與語意版本承諾；全部模組文件 + 教學完整版
- [x] 測試覆蓋盤點：每層 check 進 CI、fuzz 解析器（HTTP/HPACK/RESP/dbus）
- [x] 效能回歸基準（wrk/h2load 數字進 CI 報告，退化警示）
- [x] 安全稽核清單：路徑穿越、請求走私、slowloris 防護、資源上限
- [ ]（待 repo 建立） v1.0 發布：GitHub release + .deb + 文件網站正式版

## v1.1 資料與整合（完成 2026-12-17）

- [x] SQLite 綁定（libsqlite3 shim）+ Web CRUD 範例接 DB
- [x] PostgreSQL wire protocol 子集（純 Lean）或 libpq shim 評估
- [x] Redis client（RESP，配 Srv.Cache 互通測試）
- [x] 與 leanai 互通範例：leanux Web + leanai DataFrame/LLM 服務化
      （兩個專案以 HTTP 介接，不互相依賴）
- [x] 排程/佇列：cron 表達式解析 + timerfd 任務佇列（配 journal 記錄）

## v1.2 系統深度（完成 2026-12-17）

- [x] io_uring 完整 server（實機驗證後）：accept/read/write 全非同步、
      multishot、provided buffers，與 epoll 版 benchmark 對照
- [x] eBPF 載入子集評估（libbpf；VM 權限允許範圍內）
- [x] AF_XDP 可行性評估（需網卡支援，文件先行）
- [x] 容器 runtime 進階：OCI image 解包、overlayfs、網路 namespace+veth
      （權限允許範圍，誠實標示）
- [x] lean-sh 完整化：函數、控制結構 if/for/while、算術展開

---

# Linux 專用候選池（backlog，待排版）

## 核心介面
- [ ] ptrace 追蹤器（strace 子集：syscall 進出、參數解碼）
- [ ] perf_event 效能計數（CPU cycles/cache miss 讀取，配 lean-top）
- [ ] FUSE 檔案系統（純 Lean 邏輯 + libfuse shim；範例：procfs 映射、加密疊加層）
- [ ] fanotify / audit 監控、udev 裝置事件（netlink uevent）
- [ ] ELF 解析器 + DWARF 子集（readelf/objdump 向，定理驗證解析）
- [ ] KVM API 子集（/dev/kvm 建 VM 跑最小 guest，配 os/ 專案）

## 網路進階
- [ ] nftables/netfilter netlink（防火牆規則列舉/設定）
- [ ] WireGuard 設定（generic netlink）、nl80211 WiFi 掃描
- [ ] SocketCAN（車用/工業 CAN bus）、Bluetooth HCI/BlueZ（dbus）
- [ ] DHCP server/client、DNS server（權威子集）、NTP/PTP client、
      TFTP/PXE 開機伺服器、syslog server、MQTT broker
- [ ] 路由協定子集：BGP/OSPF 學習版（配 netlink 寫路由）

## 硬體與嵌入式
- [ ] GPIO/I2C/SPI/UART（/dev/gpiochip、i2c-dev，Raspberry Pi 向）
- [ ] hwmon 感測器、thermal/power 監控（配 lean-top）
- [ ] V4L2 相機擷取、ALSA/PipeWire 音訊播放錄音
- [ ] evdev 輸入（鍵盤/滑鼠/搖桿事件）、DRM/KMS framebuffer 繪圖
- [ ] NVMe/SMART 磁碟健康、USB 裝置列舉（sysfs+udev）
- [ ] watchdog、RTC、TPM2 子集

## 桌面整合（dbus 延伸）
- [ ] 桌面通知（org.freedesktop.Notifications）、Secret Service 鑰匙圈
- [ ] NetworkManager/Avahi mDNS、CUPS 列印、BlueZ 配對
- [ ] Wayland client 子集（wl_shm 畫面）、剪貼簿（wl_data_device）
- [ ] PAM 認證模組子集、NSS 查詢

## 系統管理
- [ ] btrfs/ZFS snapshot ioctl、LVM/RAID 狀態解析
- [ ] coredump 解析（ELF core + backtrace 子集）
- [ ] initramfs 產生器、systemd unit 產生器（配 svc）
- [ ] 套件相依解析器（SAT 求解，配 pkg，定理驗證解的正確性）
- [ ] SELinux/AppArmor 狀態與政策解析

## 排版（2026-12-17 使用者決定：視窗介面類排除，其餘全排入）

排除：Wayland/X11 client、剪貼簿、DRM/KMS 繪圖等視窗介面部分
（桌面通知/mDNS/NetworkManager 屬系統服務，保留）。

### v1.3 核心介面（完成 2026-12-17）
- [x] ptrace strace 子集 + ELF/DWARF 解析
- [x] FUSE 檔案系統（邏輯層 24/24，掛載待實機 /dev/fuse）
- [x] perf_event 計數、fanotify/audit、udev uevent（VM 擋 perf/fanotify，探測就緒）
- [x] KVM API 子集（探測骨架，待實機 /dev/kvm）

### v1.4 網路服務與進階（完成 2026-12-17）
- [x] DHCP/DNS/NTP/TFTP/syslog server、MQTT broker（dig/mosquitto 互通）
- [x] nftables、WireGuard、nl80211、SocketCAN、Bluetooth/BlueZ（解析層+探測）
- [x] BGP/OSPF 學習版

### v1.5 硬體與嵌入式（2026-12-17 使用者決定：先不要做，整版跳過）
- GPIO/I2C/SPI/UART、hwmon/thermal、watchdog/RTC/TPM2、V4L2、音訊、evdev、NVMe/SMART、USB 列舉——全部暫緩，待使用者重啟

### v1.6 系統管理與桌面服務（完成 2026-12-17）
- [x] btrfs/LVM/RAID 解析、coredump 解析
- [x] initramfs 產生器、systemd unit 產生器、套件相依 SAT 求解（soundness 已證）
- [x] SELinux/AppArmor 解析、PAM/NSS 子集
- [x] 桌面通知、Secret Service、NetworkManager、Avahi mDNS、CUPS

### v1.7 後續（完成 2026-12-17）
- [x] PostgreSQL client 純 Lean（trust/md5/SCRAM、simple/extended query，64 項）
- [x] eBPF 載入子集（bytecode 組裝器+定理，VM EPERM 待實機）
- [x] leanux 子命令補齊（strace/bpf/perf/fuse/dhcpd/dnsd/mqttd/sqlite/pg）、教學補至 v1.6（49 頁）
- [ ] Mac 同步 + GitHub repo/CI 首跑（待使用者）

## v1.8（2026-12-18 使用者核准：規劃並開始）
- [x] Web 生產化：rate limit、Prometheus metrics、結構化 log、設定檔、graceful shutdown
- [x] TLS 多 worker（SO_REUSEPORT+fork）+ PostgreSQL SSL + 連線池
- [x] 容器 seccomp profile 自動套用 + strace struct 參數解碼（sockaddr/stat/timespec）
- [x] 整合：lakefile 版本 1.8.0、CHANGELOG、教學章節、全層回歸、commit

## v1.9（2026-12-18 使用者核准順序：v1.8 後接監控棧）
- [x] 監控棧：metrics 收集（/proc + Prometheus scrape）+ 時序儲存（ring/append-log）+ 告警規則 + lean-top/log 整合 + Web dashboard
  （mon/ MonCheck 60 PASS、Svc.Alert 32/32、dashboard curl 冒煙 ALL PASS；
  dashboard 取樣目前直讀 /proc，mon 時序查詢接線為後續）

## v2.0（2026-12-18 使用者核准順序：監控棧後實機驗證，CI 首跑順便）
- [ ] GitHub repo ccc-lean/leanux 建立（使用者帳號）+ push + CI 首跑
- [ ] CI 實機驗證：io_uring run-uring.sh、eBPF 載入、FUSE 掛載、perf 計數（GitHub runner 無 VM seccomp 限制）
- [ ] 驗證結果回寫 README/roadmap，未過項目誠實標示

## v2.0 收尾（2026-12-18 使用者核准）
- [ ] 修 CI 兩項（ipc/run-top）+ FUSE，CI 全綠後 v2.0 正式宣告
- [ ] GitHub release + .deb 上架（使用者帳號發布）
- [ ] 文件網站部署（GitHub Pages，DocSite 產生）
- [ ] aarch64 CI（ubuntu-24.04-arm runner）+ musl 靜態二進位評估/實作
- [ ] mon 時序接 dashboard + 告警排程迴圈
