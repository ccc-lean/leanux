# 08 ipc 與容器子集

## shared memory + fd 傳遞

```lean
import Ipc

def main : IO Unit := do
  let shm ← Ipc.Shm.create "name" 4096
  let m ← shm.map                 -- MAP_SHARED 映射
  m.write 0 "hello".toUTF8
  let bytes ← m.read 0 5
  let (a, b) ← Ipc.socketpair
  Ipc.sendFd a shm.fd 42          -- SCM_RIGHTS 傳 fd + 1 byte
  let (fd, byte) ← Ipc.recvFd b
  IO.println s!"got fd={fd} byte={byte}"
```

mmap 以 handle 表示（上限 64 個同時映射），超界寫入擲例外不部分寫入。

## eventfd / timerfd / signalfd

```lean
let ev ← Ipc.EventFd.create 0 true   -- nonblock
ev.signal 3
let n ← ev.read?                     -- some 3，讀後歸零
let t ← Ipc.TimerFd.create
t.arm 100 100                        -- 100ms 後、每 100ms
let ticks ← t.read?
let s ← Ipc.SignalFd.create Ipc.SIGUSR1 true
Ipc.raiseSignal Ipc.SIGUSR1
let sig ← s.read?
```

三者都是 fd，可與 socket 一起進 epoll 迴圈
（`Ipc.epollDemo` 示範 eventfd+timerfd 同迴圈）。signalfd 只封鎖
目前執行緒——外部訊號可能被 runtime 其他執行緒接收，完整攔截未做。

## POSIX message queue

```lean
let q ← Ipc.Mq.create "/myqueue" 10 256
q.send "msg".toUTF8 5                -- priority 5，高 priority 先收
let some (prio, payload) ← q.receive?
q.close; Ipc.Mq.unlink "/myqueue"
```

需 /dev/mqueue 掛載（VM 實測可用）。無 mq_notify。

## 容器子集

namespace + chroot/pivot_root 的學習版容器：

```lean
let res ← Ipc.Container.run { hostname := "box" }
  ["/bin/sh", "-c", "hostname; id -u; echo pid=$$"]
-- res.exitCode / res.output
-- 預設 flags = USER|UTS|PID|NET|NS，userns 自動寫 uid/gid map，
-- PID ns 自動再 fork（命令為新 ns 的 pid 1）

let res2 ← Ipc.Container.run
  { hostname := "box", rootfs := "/path/rootfs", rootMode := .pivotRoot }
  ["/bin/sh", "-c", "cat /marker.txt"]
```

VM 權限實測：unshare USER+UTS+PID+NET+MOUNT 可用（hostname 生效、
內層 uid=0、pid=1、net ns 只剩 lo）；chroot/pivot_root 可用；
容器內 mount proc EPERM（不致命，註記後繼續）；
**cgroup 限制寫入不可用**（root cgroup 無 controller 委派，
`cgroupSetup` 以 Except 誠實回報每步結果）。

限制：無 image 管理、網路設定（veth/NAT）、互動 tty；
seccomp profile 見第 07 章 Svc.Sandbox。
測試：`sh ipc/tests/run.sh`（22/22）。
