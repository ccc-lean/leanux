import Ipc.Shm
import Ipc.Event
import Ipc.Mq
import Ipc.Seccomp
import Ipc.Container
import Ipc.Oci
import Ipc.Runtime

/-! # Ipc — Linux IPC 與容器子集（leanux v0.7）

- `Ipc.Shm`：memfd shared memory（mmap handle 讀寫）+ SCM_RIGHTS fd 傳遞。
- `Ipc.Event`：eventfd / timerfd / signalfd + epoll 整合範例。
- `Ipc.Mq`：POSIX message queue 子集（priority 訊息）。
- `Ipc.Container`：unshare namespace（USER/UTS/PID/NET/MOUNT…）+
  hostname + chroot/pivot_root + cgroup v2 限制寫入（權限實測）。
- `Ipc.Oci`：OCI image layout 解析（index/manifest/config/layers，
  sha256 驗證）+ rootfs 組裝（whiteout/symlink/hardlink）。
- `Ipc.Runtime`：容器生命週期 create/start/stop/exec/remove，
  overlay/bind/ro mount、netlink veth + lo up + IP、狀態檔。
- `Ipc.Seccomp`：容器 seccomp profile 純 Lean 生成（dockerDefault
  子集/strict/自訂 allow-deny、BPF 程序、OCI JSON）；Runtime 與
  Container 預設自動套用（init/exec 子行程 exec 前安裝）。

底層 C shim：ipc/c/leanux_ipc_shim.c，建置 `sh ipc/build.sh`。
-/
