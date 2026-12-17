# eBPF 載入 / AF_XDP 可行性評估（leanux v1.2）

評估日期 2026-12-17，環境：雲端 VM Ubuntu、kernel 7.0.0-57-generic、
介面 `host0`（veth）+ `lo`、seccomp filter ×5。

## 實測結果（本 VM）

| 探測 | 結果 |
|---|---|
| `bpf(BPF_MAP_CREATE)` | **EPERM**（errno=1） |
| `socket(AF_XDP, SOCK_RAW, 0)` | **EPERM** |
| `socket(AF_PACKET, SOCK_RAW, 0)` | **EPERM** |
| `io_uring_setup` | **EPERM**（同 seccomp 政策） |
| 有效 capability | 僅 cap_net_admin / cap_net_raw / cap_sys_ptrace / cap_sys_boot（**無 CAP_BPF / CAP_SYS_ADMIN / CAP_PERFMON**） |
| `kernel.unprivileged_bpf_disabled` | **2**（未特權 eBPF 永久停用） |
| `/sys/kernel/btf/vmlinux` | 存在（CO-RE 可用） |
| clang | 23.1.8 可用（eBPF C 編譯器就緒） |
| libbpf headers（/usr/include/bpf） | 未裝（可 apt install libbpf-dev） |
| 網卡 | host0 = **veth**（4 RX/TX queue）；無實體 NIC |

結論：本 VM 三條路全被 sandbox seccomp + capability 擋死，
與程式碼無關；以下為實機（一般 Linux 主機 / 特權容器）評估。

## eBPF 載入子集

### 能做什麼（leanux 定位）
- 唯讀列舉已在 v0.7（bpftool 輸出解析）。載入子集建議範圍：
  1. map 建立/查改（array/hash）+ 程式載入（socket filter / kprobe / tracepoint）
  2. ringbuf/perf buffer 事件讀取（配 epoll）
  3. XDP 程式 attach（drop/pass/redirect 統計）——AF_XDP 的前置
- Lean 角色：BPF bytecode 由 clang 編 C 產生（或手寫指令序列純 Lean
  組裝，verifier 友善的小程式）；Lean 側做 bpf() syscall shim +
  map/ringbuf 資料解析（純函數 + 定理）。

### 權限/依賴
- 需 CAP_BPF + CAP_PERFMON（載入 tracing 程式另需 CAP_SYS_PTRACE；
  XDP attach 需 CAP_NET_ADMIN）；或 root。
- `unprivileged_bpf_disabled=0` 時未特權 socket filter 可行，但多數
  發行版預設 1/2，不可依賴。
- 依賴：libbpf（apt libbpf-dev）或直接 bpf() syscall shim（比照
  io_uring 路線，零依賴；但 CO-RE relocation 自己做工程量大，
  建議 libbpf 做 skeleton 載入、Lean 做控制面）。
- CO-RE 需 kernel BTF（CONFIG_DEBUG_INFO_BTF，Ubuntu 預設開）。

### 工程量估計
- syscall shim（map/prog load/attach/ringbuf）：約 400–600 行 C
- Lean API + 事件解析：約 300 行；範例（kprobe 計數、XDP 統計）：200 行
- 測試需特權環境；VM 只能做 bytecode 組裝/解析的純函數測試
- 風險：verifier 拒絕的除錯體驗差；不同 kernel 版本 helper 差異

### 建議
排 v1.3 核心介面一起做（與 ptrace/ELF 同批），先做 map + socket
filter + ringbuf 三件套，XDP attach 隨 AF_XDP 一起。VM 內只驗
純函數層，實機驗證 script 比照 io_uring 模式。

## AF_XDP

### 能做什麼
- 使用者空間零拷貝收發 raw packet（UMEM + RX/TX ring），
  需 XDP 程式把流量 redirect 到 XSKMAP。
- leanux 用途：高速 packet 擷取/轉發（接 leanai packet 概念）、
  使用者空間 L2/L3 處理。與 io_uring server 是不同層級
  （AF_XDP 繞過 TCP/IP stack，自己處理協定）。

### 權限/依賴
- 需 CAP_NET_RAW + CAP_NET_ADMIN（XDP attach）+ CAP_BPF；memlock
  上限需調高（UMEM 註冊）。
- 網卡驅動支援分級：
  - **zero-copy**：mlx5、i40e、ice、ixgbe 等實體 NIC 驅動
  - **copy mode**：veth、virtio-net 等通用驅動（本 VM host0 是 veth，
    實機上 copy mode 可跑但效能優勢有限）
- 依賴：libxdp/libbpf（apt libxdp-dev）或手刻 ring（UMEM/FILL/
  COMPLETION/RX/TX 五環，純 syscall + mmap 可行，約 600 行 C）。

### 工程量估計
- 手刻 shim（UMEM + 四 ring + bind）：約 600–800 行 C
- XDP redirect 程式（clang 編）+ Lean 收發 API：約 300 行
- 測試需實體 NIC 或 veth pair + 特權；效能數字只有 zero-copy
  實體網卡才有意義，VM/veth 數字不可宣稱
- 風險：queue id / NAPI / busy-poll 調校、與既有網路設定衝突
  （XDP attach 會接管該 queue 流量，誤用斷網）

### 建議
優先序低於 eBPF 載入與 io_uring 實機驗證。先做 copy-mode
veth 可驗證的最小版（證明 ring 機制正確），zero-copy 與效能
宣稱等有實體 NIC 環境再說。排 v1.4 網路進階後段。

## 總結

| 項目 | VM 可驗 | 實機需求 | 工程量 | 建議時機 |
|---|---|---|---|---|
| eBPF map/filter/ringbuf | 純函數層 | CAP_BPF+PERFMON | 中（~1k 行） | v1.3 |
| XDP attach 統計 | 解析層 | + CAP_NET_ADMIN | 小（併上） | v1.3 |
| AF_XDP copy mode | 否（EPERM） | 特權 + veth pair | 中大（~1k 行） | v1.4 後段 |
| AF_XDP zero-copy | 否 | 實體 NIC | 同上 + 調校 | 有硬體再說 |
