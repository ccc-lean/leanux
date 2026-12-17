# 00 導覽：leanux 是什麼

leanux 是 **Lean 的 Linux 系統層**：系統程式設計、系統工具與高效能
server 的大總匯，專為 Linux 設計、不做跨平台抽象。它與
[leanai](https://github.com/ccc-lean/leanai)（跨平台 AI/通用函式庫）互補：
leanai 回答「Python 能做的 Lean 能不能做」，leanux 回答
「Linux 系統程式能用 Lean 寫到什麼程度」。

## 設計原則

1. **純 Lean 解析優先**：/proc、HTTP、HPACK、RESP、dbus 訊息等解析
   全是純函數，可單元測試、可附定理；C shim 只做 syscall 薄層。
2. **與原版對照**：工具對照 GNU coreutils/procps、網路對照 iproute2、
   server 對照 nginx，差異誠實寫進各層 README。
3. **定理附在純函數核心**：wc 計數、排序長度、HPACK 整數、
   log 計數總和等都有無 sorry 的定理。
4. **未驗證就標示**：io_uring 被 VM seccomp 擋、kTLS 模組不存在、
   cgroup 限制寫入無委派——都明說，不假裝測過。

## 分層一覽

| 層 | 內容 | 章節 |
|---|---|---|
| `sys/` | syscall 薄層：spawn/kill/pipe/fd/poll/statvfs | 01 |
| `proc/` | /proc 純 Lean 解析 | 01 |
| `tools/` | coreutils 風格 multi-call CLI | 02 |
| `net/` `fs/` | socket/epoll/netlink/IPv6、inotify/xattr | 03 |
| `srv/` | epoll HTTP server、sendfile、proxy、RESP cache、io_uring | 04 |
| `web/` | Flask 式網站框架 | 05 |
| `srv/` TLS/H2 | HTTPS、HTTP/2 h2c | 06 |
| `svc/` `pkg/` `tty/` | systemd/journal/cgroup、dpkg/apt、TUI、dbus、沙箱 | 07 |
| `ipc/` | memfd/eventfd/timerfd/signalfd/mq、容器子集 | 08 |
| `app/` | lean-top、lean-sh、log 分析器、eBPF 列舉 | 09 |
| `data/` | SQLite、Redis client、排程佇列（Svc.Sched） | 10 |
| `kern/` | ptrace strace、ELF/DWARF、FUSE、perf/uevent 探測 | 11 |
| `proto/` | DHCP/DNS/NTP/TFTP/syslog/MQTT、BGP/OSPF、Net2 | 12 |
| `admin/` | storage/coredump/initramfs/UnitGen、SAT、桌面服務 | 13 |

## 建置與第一步

需求：Linux、Lean 4.36.0（elan）、gcc；TLS 需 libssl-dev。

```sh
lake build            # 全部函式庫
lake build leanux     # multi-call 工具執行檔
lake build lean-sh    # 小型 shell
.lake/build/bin/leanux --help
.lake/build/bin/leanux ps
.lake/build/bin/leanux top | head
```

注意 FFI 測試模式：`@[extern]` 原生符號在 `lean --run` 直譯器下
找不到，各層測試以 `sh <層>/tests/run.sh` 編譯連結後執行；
純 Lean 層（proc/pkg）可直接 `lake env lean --run`。

## 版本地圖

v0.1 sys/proc/tools → v0.2 net/fs → v0.2.5 srv → v0.3 svc/pkg/tty →
v0.4 旗艦應用 → v0.5 網站框架+效能+netlink → v0.6 TLS/HTTP2/dbus →
v0.7 ipc/容器/tools 第三批 → v0.8 文件/CI/.deb → v0.9 Web 成熟化 →
v1.0 穩定版（API 凍結/fuzz/安全稽核）→ v1.1 資料層 →
v1.2 io_uring server/容器 runtime → v1.3 核心介面 →
v1.4 網路協定 → v1.5 硬體嵌入式（跳過）→ v1.6 系統管理/桌面服務。
後續規劃見 [roadmap](../roadmap.md)。
