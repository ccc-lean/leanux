# leanux API 凍結（v1.0）

生效版本：1.0.0（Lean 4.36.0，Linux x86_64 / Ubuntu 24.04 為主要驗證環境）。
本文件列出各層公開 API 與穩定性承諾。未列出的定義（內部輔助函數、
`tests/`、`examples/`、C shim 符號）不屬公開 API，可任意變更。

## 相容政策（1.x）

- **1.x 內不做破壞性變更**：公開型別/函數不刪除、不改名、不改簽名；
  結構體新增欄位必須有預設值；列舉新增建構子視為非破壞（但 exhaustive
  match 使用者需注意，文件會標示）。
- 新增功能走 minor 版（1.1、1.2…）；修正走 patch 版（1.0.1…）。
- 破壞性變更只能進 2.0，且須：(1) 先在 minor 版標 `@[deprecated]` 並
  提供替代 API 至少一個 minor 週期；(2) CHANGELOG 明列遷移方式；
  (3) 本文件同步更新。
- CLI（`leanux <子命令>`、`lean-sh`）的旗標與 exit code 比照 API：
  1.x 內只加不改；輸出格式屬「人類可讀」介面，欄位增減可能發生，
  程式化使用請改用函式庫 API。
- 定理名稱屬公開 API 的一部分（可引用），但證明內容可變。

## 各層公開 API

### Sys（`sys/`，lean_lib Sys）
- `Sys.Process`：`spawn`、`spawnCapture`、`spawnCaptureStr`、`getpid`、`getppid`
- `Sys.Signal`：訊號常數、`kill`
- `Sys.Fd`：`pipe`、`openFd`、`read`、`writeAll`、`close`、`poll`（單 fd）、旗標常數
- `Sys.Env`：`getuid`、`getgid`、`uname`、`sysconf`、`statvfs`、`Statvfs`

### Proc（`proc/`，純 Lean 解析 /proc）
- `Proc.Stat`：`CpuTimes`、`Stat`、`parseStat`、`readStat`、`usageBetween`
- `Proc.Meminfo`：`Meminfo`、`parseMeminfo`、`readMeminfo`
- `Proc.Process`：`ProcStat`、`ProcStatus`、`ProcessInfo`、`parseProcStat`、
  `listPids`、`readProcess`、`readAllProcesses`
- `Proc.NetDev` / `Proc.System`：`readNetDev`、`readUptime`、`readLoadAvg`、
  `readCpuInfo`、`readSystemInfo`
- `Proc.Parse`：解析輔助（`fields`、`keyValue`、`parseNat` 等）

### Fs（`fs/`）
- `Fs.Stat`：`FileInfo`、`stat`、`lstat`、`chmod`、`readlink`、`symlink`、`permString`
- `Fs.Watch`：inotify 事件常數與 watcher（`IN_*`）
- `Fs.Walk`：`globMatch`、`globWalk`
- `Fs.Xattr`：`get`/`set`/`list`/`remove`（含 String 版）

### Net（`net/`）
- `Net.Socket`：`resolve`/`resolve6`/`resolveAll`、`Stream`（send/recv/close）、
  TCP/UDP/unix socket 建立與連線（IPv4 與 IPv6 分開 API）
- `Net.Epoll`：`Epoll.create/add/modify/remove/wait`、`EpollEvent`、`runLoop`
- `Net.Netlink`：`nlLinks`、`nlAddrs`、`nlRoutes`、`nlWaitEvents`（只讀）、
  舊 `listInterfaces`/`listRoutes`/`defaultGateway`（/proc+/sys 版保留）

### Srv（`srv/`，高效能 server）
- `Srv.Http`：`Request`、`Response`（`text`/`html`/`notFound`）、`parseRequest`、`renderResponse`
- `Srv.Server`：`Config`、`bindServer`、`Server.run`、`serve`、`serveWorkers`（多 worker）
- `Srv.Static`：`staticHandler`（sendfile/ETag/Range）、`mimeOf`、`parseRange`
- `Srv.Tls`：`TlsConfig`、`serveTls`、`bindTls`、`serveH2Tls`（ALPN h2）、`ktlsProbe`
- `Srv.H2`：`serveH2c`、frame/HPACK 解析與編碼（`Frame` 等）
- `Srv.Proxy`：`Upstream`、`serve`（splice + 連線池）、`Server.stats`
- `Srv.Cache`：RESP `parse`/`encode`、`Store`、`exec`、server `start/run`
- `Srv.Uring`：`Uring.create/withUring/submit*/waitCqe(s)`（**未實機驗證**，見下）

### Svc（`svc/`）
- `Svc.Unit`：`UnitFile`、`parseUnit`、`renderUnit`
- `Svc.Journal`：`JournalEntry`、`parseJournalJson`、`queryJournal`
- `Svc.Cgroup`：`readCgroup`、`readSelfCgroup`、`parseCpuMax` 等
- `Svc.Namespace`：`listNamespaces`、`readNsStatus`、`sameNamespace`
- `Svc.Dbus`：`Value`、`Message`、client `connect`/`callRaw`/`listNames`/
  `getNameOwner`/`propertiesGet`（session bus 已驗；system bus 未驗）
- `Svc.Sandbox`：`seccompInstall`、`landlockVersion`、`landlockReadonly`

### Pkg（`pkg/`）
- `Pkg.Dpkg`：`Package`、`parseStatus`、`readStatus`、`installed`、`find`、相依解析
- `Pkg.Apt`：`parsePackagesIndex`、`findInIndex`、`policyOf`

### Tty（`tty/`）
- `Tty.Ansi`：顏色/樣式、游標控制
- `Tty.Term`：`isTTY`、`terminalSize`、`withRawMode`、`Key`、`readKey(s)`
- `Tty.Widget`：`table`、`progressBar`、`sparkline`、`box`、`displayWidth`

### Ipc（`ipc/`）
- `Ipc.Shm`：`Shm.create/map`、`Mapping.read/write`、fd 傳遞 `sendFd`/`recvFd`
- `Ipc.Event`：`EventFd`、`TimerFd`、`SignalFd`
- `Ipc.Mq`：POSIX message queue（`create/send/receive`，環境相依）
- `Ipc.Container`：namespace/cgroup 子集（`Config`、`run`、`cgroup*`）

### Web（`web/`，網站框架）
- `Web.Core`：`router`、`get/post/put/delete`（`:param`、`*`）、`Request`
  （`param/query/form/header/cookie/json`）、`Response` 助手
  （`html/text/json/redirect/status/withHeader/withCookie`）、
  middleware（`logger/cors/static/session/recover`）、`serve`/`serveConfig`
- `Web.Json`：`Json`、`parse`、render
- `Web.Template`：`template`（`{{var}}` 跳脫、`#each`、`#if`）、`escapeHtml`
- `Web.Typed`：型別化參數（`getNat` 等）、`routerWithDocs`、OpenAPI
- `Web.Ws`：WebSocket（`ws`、`WsConn`、`WsHub`）、SSE `sseEvent`、`serveFull`
- `Web.Multipart`：`Request.multipart`、`Request.file`
- `Web.Gzip`：`gzip` middleware；`Web.Crypto`：JWT `jwtSign/jwtVerify`、HMAC
- `Web.SessionCache`：`sessionCache`（Srv.Cache 後端）

### App / Tools（執行檔）
- `leanux` 子命令：cat/wc/head/tail/ls/ps/free/df、grep/sort/uniq/du、
  top/log、第三/四批工具（find/xargs/cut/tr/seq/date/stat/file/
  md5sum/sha256sum/base64/hexdump/diff/watch/tar/gzip/curl/nc/ss/ip 等，
  以 `leanux --help` 為準）
- `lean-sh`：小型 shell（pipeline/redirect/背景/builtin/&&/||/glob/job control）
- `App.Top` / `App.Log` / `App.Bpf`：`runTopArgs`、log 分析、bpftool 列舉解析

## 已知不穩定面（誠實標示）

以下部分**不**在 1.x 相容承諾內，可能於 minor 版調整：

- `Srv.Uring`：VM seccomp 擋 io_uring，僅編譯連結驗證，實機驗證後 API 可能修正。
- `Svc.Dbus` 的 systemd/system bus 路徑：未驗證（VM 無 system bus）。
- `Ipc.Container`、`Ipc.Mq`：受權限/環境影響大，行為可能隨實測修正。
- handler 同步執行模型：`Srv.Server`/`Web.serve` 的 handler 在事件迴圈
  同步執行；未來若引入非同步 handler，將以新 API 加入，舊 API 保留。
- C shim 符號（`leanux_*_` 前綴）與 `*/build/` 產物：內部實作，非公開 API。
- benchmark 數字與效能特性：非 API 承諾，僅供回歸比較（見 benchmarks.md）。
- 未文件化的定義（本文件未列）即使可 import，也不保證穩定。
