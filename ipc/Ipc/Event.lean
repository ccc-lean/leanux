import Ipc.Shm
import Net.Epoll

/-! # Ipc.Event — eventfd / timerfd / signalfd（leanux v0.7）

三者皆為「可 epoll 的 fd」：eventfd 計數信號、timerfd 定時到期、
signalfd 把訊號變成 fd 讀取。`epollDemo` 示範 eventfd+timerfd
同迴圈（Net.Epoll level-triggered 註冊）。
-/

namespace Ipc

@[extern "leanux_ipc_eventfd"]
opaque eventfdFF (initval : UInt32) (nonblock : UInt8) : IO Int32
@[extern "leanux_ipc_eventfd_write"]
opaque eventfdWriteFF (fd : Int32) (val : UInt64) : IO Bool
@[extern "leanux_ipc_eventfd_read"] opaque eventfdReadFF (fd : Int32) : IO Int64
@[extern "leanux_ipc_timerfd_create"] opaque timerfdCreateFF (nonblock : UInt8) : IO Int32
@[extern "leanux_ipc_timerfd_settime"]
opaque timerfdSettimeFF (fd : Int32) (initialMs : UInt64) (intervalMs : UInt64) : IO Bool
@[extern "leanux_ipc_timerfd_read"] opaque timerfdReadFF (fd : Int32) : IO Int64
@[extern "leanux_ipc_signalfd_create"]
opaque signalfdCreateFF (signo : Int32) (nonblock : UInt8) : IO Int32
@[extern "leanux_ipc_signalfd_read"] opaque signalfdReadFF (fd : Int32) : IO Int32
@[extern "leanux_ipc_raise_signal"] opaque raiseSignalFF (signo : Int32) : IO Bool

/-- 常用訊號編號（Linux x86_64/aarch64 通用子集）。 -/
def SIGINT : Int32 := 2
def SIGTERM : Int32 := 15
def SIGUSR1 : Int32 := 10
def SIGUSR2 : Int32 := 12
def SIGCHLD : Int32 := 17

/-- eventfd：uint64 計數器 fd。write 累加、read 讀出並歸零。 -/
structure EventFd where
  fd : Int32
deriving Repr

namespace EventFd

def create (initval : Nat := 0) (nonblock : Bool := false) : IO EventFd := do
  let fd ← eventfdFF initval.toUInt32 (if nonblock then 1 else 0)
  if fd < 0 then throwLast "eventfd"
  return ⟨fd⟩

/-- 累加計數（預設 +1，信號語意）。 -/
def signal (e : EventFd) (n : Nat := 1) : IO Unit := do
  unless ← eventfdWriteFF e.fd n.toUInt64 do throwLast "eventfd write"

/-- 讀出累計計數並歸零；nonblock 且計數 0 時回 none（EAGAIN）。 -/
def read? (e : EventFd) : IO (Option Nat) := do
  let v ← eventfdReadFF e.fd
  if v < 0 then return none
  return some v.toNatClampNeg

def close (e : EventFd) : IO Unit := closeFd e.fd

end EventFd

/-- timerfd：CLOCK_MONOTONIC 定時器 fd。 -/
structure TimerFd where
  fd : Int32
deriving Repr

namespace TimerFd

def create (nonblock : Bool := false) : IO TimerFd := do
  let fd ← timerfdCreateFF (if nonblock then 1 else 0)
  if fd < 0 then throwLast "timerfd_create"
  return ⟨fd⟩

/-- 武裝：initialMs 後首次到期，intervalMs 為週期（0 = one-shot）。
    initialMs = 0 解除武裝。 -/
def arm (t : TimerFd) (initialMs : Nat) (intervalMs : Nat := 0) : IO Unit := do
  unless ← timerfdSettimeFF t.fd initialMs.toUInt64 intervalMs.toUInt64 do
    throwLast "timerfd_settime"

def disarm (t : TimerFd) : IO Unit := t.arm 0 0

/-- 讀出到期次數（阻塞至到期；nonblock 未到期回 none）。 -/
def read? (t : TimerFd) : IO (Option Nat) := do
  let v ← timerfdReadFF t.fd
  if v < 0 then return none
  return some v.toNatClampNeg

def close (t : TimerFd) : IO Unit := closeFd t.fd

end TimerFd

/-- signalfd：訊號以 fd 讀取（建立時在目前執行緒封鎖該訊號）。
    注意：外部 process 送來的訊號若被其他未封鎖執行緒接收，
    仍走預設 handler；要完整攔截需在 runtime 產生執行緒前封鎖，
    或只用 raiseSignal（pthread_kill 目前執行緒）自送。 -/
structure SignalFd where
  fd : Int32
  signo : Int32
deriving Repr

namespace SignalFd

def create (signo : Int32) (nonblock : Bool := false) : IO SignalFd := do
  let fd ← signalfdCreateFF signo (if nonblock then 1 else 0)
  if fd < 0 then throwLast "signalfd"
  return ⟨fd, signo⟩

/-- 讀一個待處理訊號，回訊號編號；nonblock 無訊號回 none。 -/
def read? (s : SignalFd) : IO (Option Int32) := do
  let v ← signalfdReadFF s.fd
  if v < 0 then return none
  return some v

def close (s : SignalFd) : IO Unit := closeFd s.fd

end SignalFd

/-- 對目前執行緒送訊號（pthread_kill）；配合 signalfd 測試/喚醒用。 -/
def raiseSignal (signo : Int32) : IO Unit := do
  unless ← raiseSignalFF signo do throwLast "kill(self)"

/-- epoll 整合範例：timerfd 週期到期 + eventfd 信號同迴圈。
    跑至收到 `ticks` 次 timer 事件或 eventfd 信號為止；
    回 (timer 到期總次數, 是否收到 eventfd 信號)。
    呼叫端需自行在別處（或預先）對 eventfd signal。 -/
def epollDemo (intervalMs : Nat) (ticks : Nat) (ev : EventFd) :
    IO (Nat × Bool) := do
  let timer ← TimerFd.create (nonblock := true)
  timer.arm intervalMs intervalMs
  let ep ← Net.Epoll.create
  ep.add timer.fd Net.EPOLLIN
  ep.add ev.fd Net.EPOLLIN
  let mut total := 0
  let mut gotEvent := false
  let mut rounds := 0
  while total < ticks && !gotEvent && rounds < ticks * 4 + 16 do
    rounds := rounds + 1
    let evs ← ep.wait (intervalMs * 4 + 100).toInt32
    for e in evs do
      if e.fd == timer.fd then
        match ← timer.read? with
        | some n => total := total + n
        | none => pure ()
      else if e.fd == ev.fd then
        match ← ev.read? with
        | some _ => gotEvent := true
        | none => pure ()
  timer.close
  closeFd ep.fd
  return (total, gotEvent)

end Ipc
