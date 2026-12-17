import Net.Socket

/-! # Net.Epoll — edge-triggered epoll 事件迴圈骨架（leanux v0.2）
    register fd + 事件 → wait 回傳就緒事件陣列 → handler 處理。
    ET 模式下 handler 必須把 fd 讀到 EAGAIN（recv 回空）為止。 -/
namespace Net

@[extern "leanux_net_epoll_create"] opaque epollCreateFF : IO Int32
@[extern "leanux_net_epoll_ctl"]
opaque epollCtlFF (epfd : Int32) (op : Int32) (fd : Int32) (events : UInt32) : IO Bool
@[extern "leanux_net_epoll_wait"]
opaque epollWaitFF (epfd : Int32) (maxEvents : UInt32) (timeoutMs : Int32) : IO ByteArray

/-- epoll 事件常數（Linux）。 -/
def EPOLLIN : UInt32 := 0x001
def EPOLLOUT : UInt32 := 0x004
def EPOLLERR : UInt32 := 0x008
def EPOLLHUP : UInt32 := 0x010
def EPOLLRDHUP : UInt32 := 0x2000
def EPOLLET : UInt32 := 0x80000000
def EPOLLONESHOT : UInt32 := 0x40000000

private def EPOLL_CTL_ADD : Int32 := 1
private def EPOLL_CTL_DEL : Int32 := 2
private def EPOLL_CTL_MOD : Int32 := 3

/-- 就緒事件：fd + 事件位元。 -/
structure EpollEvent where
  fd : Int32
  events : UInt32
deriving Repr, Inhabited

namespace EpollEvent
def readable (e : EpollEvent) : Bool := e.events &&& EPOLLIN != 0
def writable (e : EpollEvent) : Bool := e.events &&& EPOLLOUT != 0
def error (e : EpollEvent) : Bool := e.events &&& (EPOLLERR ||| EPOLLHUP) != 0
end EpollEvent

/-- epoll 實例。 -/
structure Epoll where
  fd : Int32
deriving Repr

namespace Epoll

def create : IO Epoll := do
  let fd ← epollCreateFF
  if fd < 0 then throwLast "epoll_create1"
  return ⟨fd⟩

/-- 註冊 fd（預設 EPOLLIN | EPOLLET）。fd 應先設 nonblock。 -/
def add (ep : Epoll) (fd : Int32) (events : UInt32 := EPOLLIN ||| EPOLLET) : IO Unit := do
  unless ← epollCtlFF ep.fd EPOLL_CTL_ADD fd events do throwLast s!"epoll_ctl(ADD, {fd})"

def modify (ep : Epoll) (fd : Int32) (events : UInt32) : IO Unit := do
  unless ← epollCtlFF ep.fd EPOLL_CTL_MOD fd events do throwLast s!"epoll_ctl(MOD, {fd})"

def remove (ep : Epoll) (fd : Int32) : IO Unit := do
  unless ← epollCtlFF ep.fd EPOLL_CTL_DEL fd 0 do throwLast s!"epoll_ctl(DEL, {fd})"

/-- 等待事件；timeoutMs -1 = 無限、0 = 立即回。逾時回空陣列。 -/
def wait (ep : Epoll) (timeoutMs : Int32 := -1) (maxEvents : Nat := 64) :
    IO (Array EpollEvent) := do
  let raw ← epollWaitFF ep.fd maxEvents.toUInt32 timeoutMs
  let n := raw.size / 8
  let mut evs : Array EpollEvent := #[]
  for i in [0:n] do
    let b := i * 8
    let fdNat : Nat := (raw.get! b).toNat ||| ((raw.get! (b + 1)).toNat <<< 8) |||
      ((raw.get! (b + 2)).toNat <<< 16) ||| ((raw.get! (b + 3)).toNat <<< 24)
    let fd : Int32 := Int32.ofNat fdNat
    let events : UInt32 := (raw.get! (b + 4)).toUInt32 |||
      ((raw.get! (b + 5)).toUInt32 <<< 8) ||| ((raw.get! (b + 6)).toUInt32 <<< 16) |||
      ((raw.get! (b + 7)).toUInt32 <<< 24)
    evs := evs.push ⟨fd, events⟩
  return evs

/-- 事件迴圈骨架：跑 maxIter 輪 wait（-1 = 無限），每事件呼叫 handler；
    handler 回 false 表示停止迴圈。回實際跑的輪數。 -/
def runLoop (ep : Epoll) (handler : EpollEvent → IO Bool)
    (maxIter : Int := -1) (timeoutMs : Int32 := -1) : IO Nat := do
  let mut iter : Nat := 0
  let mut running := true
  while running && (maxIter < 0 || iter < maxIter.toNat) do
    let evs ← ep.wait timeoutMs
    iter := iter + 1
    for ev in evs do
      if running then
        running ← handler ev
  return iter

def close (ep : Epoll) : IO Unit := do
  unless ← closeFF ep.fd do throwLast "close"

end Epoll

end Net
