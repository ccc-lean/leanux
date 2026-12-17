# ipc/ — Linux IPC 與容器 runtime（leanux v0.7 + v1.2）

`lean_lib Ipc`（srcDir `ipc`），C shim `c/leanux_ipc_shim.c`
（符號前綴 `leanux_ipc_`），建置 `sh ipc/build.sh`，
測試 `sh ipc/tests/run.sh`（IpcCheck 33/33）、
`sh ipc/tests/run-runtime.sh`（RuntimeCheck 30/30，VM 實測）。

## 模組

### Ipc.Shm — memfd shared memory + fd 傳遞
```lean
let shm ← Ipc.Shm.create "name" 4096
let m ← shm.map                 -- MAP_SHARED 映射
m.write 0 "hello".toUTF8
let bytes ← m.read 0 5
let (a, b) ← Ipc.socketpair
Ipc.sendFd a shm.fd 42          -- SCM_RIGHTS 傳 fd + 1 byte
let (fd, byte) ← Ipc.recvFd b
```
mmap 區域以 handle 表示（C registry，上限 64 個同時映射）；
`Mapping.write` 超界擲例外不部分寫入。

### Ipc.Event — eventfd / timerfd / signalfd
```lean
let ev ← Ipc.EventFd.create 0 true   -- nonblock
ev.signal 3
let n ← ev.read?                     -- some 3，讀後歸零
let t ← Ipc.TimerFd.create
t.arm 100 100                        -- 100ms 後、每 100ms
let ticks ← t.read?
let s ← Ipc.SignalFd.create Ipc.SIGUSR1 true
Ipc.raiseSignal Ipc.SIGUSR1          -- pthread_kill 目前執行緒
let sig ← s.read?
let (total, got) ← Ipc.epollDemo 20 3 ev  -- eventfd+timerfd 同 epoll 迴圈
```

### Ipc.Mq — POSIX message queue
```lean
let q ← Ipc.Mq.create "/myqueue" 10 256
q.send "msg".toUTF8 5                -- priority 5
let some (prio, payload) ← q.receive?
q.close; Ipc.Mq.unlink "/myqueue"
```
需 /dev/mqueue 掛載（VM 實測可用）。高 priority 先收。

### Ipc.Container — 容器子集
```lean
let res ← Ipc.Container.run { hostname := "box" }
  ["/bin/sh", "-c", "hostname; id -u; echo pid=$$"]
-- res.exitCode / res.output；預設 flags = USER|UTS|PID|NET|NS
let res2 ← Ipc.Container.run
  { hostname := "box", rootfs := "/path/rootfs", rootMode := .pivotRoot }
  ["/bin/sh", "-c", "cat /marker.txt"]
let steps ← Ipc.Container.cgroupSetup "mybox" (some 104857600)
  (some "50000 100000")              -- 每步 Except 誠實回報
```
user namespace 自動寫 uid/gid map（外層 uid/gid → 內層 root）；
PID namespace 自動再 fork（命令為新 ns 的 pid 1）；
設定失敗 exitCode 126 且輸出含 `[leanux-container] ...` 說明。

### Ipc.Oci — OCI image layout（v1.2）
```lean
let img ← Ipc.Oci.loadImage "/path/layout" "latest"  -- ref annotation 選 manifest
let stats ← Ipc.Oci.assembleRootfs img "/path/rootfs" -- layers 依序套用
```
index/manifest/config 解析、blob sha256+size 驗證、layer tar/gzip
（複用 Tools.Archive）、whiteout（`.wh.`/opaque）、symlink/hardlink、
路徑穿越拒絕。只支援 sha256 digest 與 tar/gzip layer（無 zstd）；
device/fifo 跳過計數；uid/gid/xattr 不還原。

### Ipc.Runtime — 容器生命週期（v1.2）
```lean
let cfg : Ipc.Runtime.Config := {
  name := "box1", imageLayout := "/path/layout", imageRef := "latest",
  hostname := "leanbox",
  binds := [{ hostPath := "/host/data", containerPath := "/data",
              readonly := true }] }
let _ ← Ipc.Runtime.create cfg   -- 組裝 rootfs + state.json
let st ← Ipc.Runtime.start cfg   -- overlay+veth+lo/IP+pivot，init 常駐
let r ← Ipc.Runtime.exec cfg ["/bin/sh", "-c", "hostname"]
let _ ← Ipc.Runtime.stop cfg     -- SIGTERM→逾時 SIGKILL
Ipc.Runtime.remove cfg
```
bundle 在 `<stateDir>/<name>/`（rootfs/upper/work/merged/state.json/log）。
start 雙 fork 脫離父行程；supervisor 留在 namespaces 內經
`exec.sock` 接受 exec（VM seccomp 擋 setns，nsenter 式不可行）。
setup 結果以 key=value 行存 state 的 setupLog（overlay/veth/lo/ip/
readonly/proc 各自 ok 或 error:errno，誠實呈現）。

## VM 權限實測結果（2026-12-17）

- ✅ memfd/mmap、SCM_RIGHTS、eventfd、timerfd、signalfd（自送）、
  POSIX mq、socketpair：全部可用。
- ✅ unshare USER+UTS+PID+NET+MOUNT：可用；hostname 生效、
  userns 內 uid=0、pid ns 內 pid=1、net ns 內只剩 lo（1 介面）。
- ✅ chroot / pivot_root（busybox-static 最小 rootfs）：可用。
- ⚠️ 容器內 mount proc：EPERM（sandbox masked proc 限制），
  失敗不致命，輸出註記後繼續。
- ✅ userns 內 overlay mount（lower/upper/work）、bind mount、
  唯讀 remount（須保留 locked flags nosuid/nodev/noexec，否則 EPERM）、
  netlink 建 veth pair + lo up + IP 設定：全部可用（RuntimeCheck 實測
  ping lo 與 veth peer 皆通、overlay 寫入落 upper 不污染 lower）。
- ❌ host netns 建 veth / setns 加入 namespace：EPERM
  （host 無 CAP_NET_ADMIN；seccomp 擋 setns，連自己 ns 都不行）。
  故 veth peer 留在容器 netns（無 host bridge/NAT），exec 走
  supervisor socket 介導。
- ❌ cgroup v2 限制寫入：子 cgroup 可建立，但 root cgroup
  `cgroup.controllers` 為空、無 controller 委派，
  `memory.max`/`cpu.max` 檔案不存在，寫入 permission denied。
  API 以 Except 誠實回報；在有委派的環境（systemd 委派子樹）應可寫。

## 限制

- signalfd 只封鎖目前執行緒：外部訊號可能被 Lean runtime 其他
  未封鎖執行緒以預設 handler 接收（實測 SIGUSR1 會殺 process）。
  `raiseSignal` 用 pthread_kill 目前執行緒故可自送自收；
  完整攔截外部訊號需在 runtime 產生執行緒前封鎖（未做）。
- mmap registry 上限 64、單執行緒假設（無鎖）；handle close 後失效，
  重複 close 擲例外。
- fd 傳遞一次一個 fd + 1 byte；無批次 SCM_RIGHTS。
- mq：無 mq_notify、無屬性查詢；receive buffer 依建立時 msgsize。
- 容器為學習子集：無 registry 拉取（OCI layout 本地目錄）、無
  NAT/bridge/port 轉發、seccomp profile 未自動套用（見 Svc.Sandbox）、
  cgroup 限制受 controller 委派限制；exec 輸出 stdout+stderr 合併
  擷取，無互動 tty、無 stdin 餵入；exec 同時只處理一個請求
  （supervisor 循序接受）；init 訊號轉發僅 stop 的 TERM/KILL。
- memfd sealing：可傳 allowSealing 建立，但 seal 操作 API 未做。

## 父層整合需求

- lakefile 加 `ipcShimO` target（比照 sysShimO，跑 `sh ipc/build.sh`，
  產物 `ipc/build/leanux_ipc_shim.o`），leanux exe `moreLinkObjs` 加入；
  連結需 `-lpthread`（linuxLinkArgs 已含）。
- `Leanux.lean` 加 `import Ipc`。
- `.gitignore` 加 `ipc/build/`。

### Ipc.Seccomp — 容器 seccomp profile（v1.8）
```lean
-- Runtime.Config / Container.Config 預設 seccomp := some Seccomp.dockerDefault
let cfg : Ipc.Runtime.Config := { name := "box", rootfs := rootfs,
  seccomp := some { Ipc.Seccomp.dockerDefault with
    extraDeny := ["socket"] } }        -- 自訂：deny 優先
let cfgOff := { cfg with seccomp := none }  -- 關閉
```
- 純 Lean 生成：allowlist 名稱→編號（x86_64 全表）、BPF 程序
  （`bpfProgram`，與 shim 組裝一致）、OCI 風格 JSON（create 寫入
  `bundle/seccomp.json`）、shim 規格字串。
- `dockerDefault`：Docker 預設 profile 子集（約 200 syscall），
  擋 mount/pivot_root/ptrace/bpf/keyctl/unshare/setns/reboot/
  kexec/module/perf/io_uring 等，預設 ERRNO(EPERM)；`strict`
  為最小運算集。未知 syscall 名稱在 create/run 時擲例外。
- 套用點：init（pivot/proc mount 後、exec 前）與每個 exec 子行程
  （chroot 後、exec 前）；supervisor 不套用。setupLog 含
  `seccomp=ok|off`。實測：容器內 mount/chroot/keyctl/ptrace 回
  EPERM、kill 模式 SIGSYS、seccomp=none 時 mount tmpfs 成功（對照）。
- 限制：x86_64 only（非 x86_64 arch KILL）；無參數過濾（clone
  整體允許）；PR_SET_NO_NEW_PRIVS 為前提，setuid 檔案不再提權；
  filter 不可逆、子行程繼承。
