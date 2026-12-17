/-! # fd 操作：pipe、open/read/write/close、dup2、poll。
    flags 為 Linux open(2) 常數；read 回空 ByteArray 代表 EOF 或錯誤
    （錯誤訊息見 `Sys.Signal.lastErrorFF`）。 -/
namespace Sys.Fd

/-- open flags（Linux）。 -/
def O_RDONLY : Int32 := 0
def O_WRONLY : Int32 := 1
def O_RDWR : Int32 := 2
def O_CREAT : Int32 := 0o100
def O_EXCL : Int32 := 0o200
def O_TRUNC : Int32 := 0o1000
def O_APPEND : Int32 := 0o2000
def O_NONBLOCK : Int32 := 0o4000
def O_CLOEXEC : Int32 := 0o2000000

/-- poll events（Linux）。 -/
def POLLIN : Int32 := 0x1
def POLLOUT : Int32 := 0x4
def POLLERR : Int32 := 0x8
def POLLHUP : Int32 := 0x10

@[extern "leanux_sys_pipe"] opaque pipeFF : IO Int64
@[extern "leanux_sys_fd_open"]
opaque openFF (path : @& String) (flags : Int32) (mode : Int32) : IO Int32
@[extern "leanux_sys_fd_read"]
opaque readFF (fd : Int32) (n : UInt32) : IO ByteArray
@[extern "leanux_sys_fd_write"]
opaque writeFF (fd : Int32) (data : @& ByteArray) : IO Int64
@[extern "leanux_sys_fd_close"] opaque closeFF (fd : Int32) : IO Bool
@[extern "leanux_sys_dup2"] opaque dup2FF (oldfd : Int32) (newfd : Int32) : IO Int32
@[extern "leanux_sys_poll"]
opaque pollFF (fd : Int32) (events : Int32) (timeoutMs : Int32) : IO Int32

/-- 建立 pipe，回 (readFd, writeFd)。 -/
def pipe : IO (Int32 × Int32) := do
  let v ← pipeFF
  if v < 0 then throw (IO.userError "pipe 失敗")
  return ((v >>> 32).toInt32, (v &&& 0xffffffff).toInt32)

/-- 開檔，回 fd；失敗擲 IO 例外。mode 僅 O_CREAT 時用（預設 0o644）。 -/
def openFd (path : String) (flags : Int32 := O_RDONLY) (mode : Int32 := 0o644) :
    IO Int32 := do
  let fd ← openFF path flags mode
  if fd < 0 then throw (IO.userError s!"open({path}) 失敗")
  return fd

/-- 讀至多 n bytes；EOF 回空。 -/
def read (fd : Int32) (n : Nat := 8192) : IO ByteArray := readFF fd n.toUInt32

/-- 寫入全部 bytes（迴圈處理 partial write），回寫入總數。 -/
def writeAll (fd : Int32) (data : ByteArray) : IO Nat := do
  let mut off := 0
  while off < data.size do
    let n ← writeFF fd (data.extract off data.size)
    if n < 0 then throw (IO.userError "write 失敗")
    if n == 0 then break
    off := off + n.toNatClampNeg
  return off

def close (fd : Int32) : IO Unit := do
  unless ← closeFF fd do throw (IO.userError s!"close({fd}) 失敗")

def dup2 (oldfd : Int32) (newfd : Int32) : IO Int32 := do
  let r ← dup2FF oldfd newfd
  if r < 0 then throw (IO.userError s!"dup2({oldfd}, {newfd}) 失敗")
  return r

/-- 等待 fd 事件；回 revents（0=逾時）。 -/
def poll (fd : Int32) (events : Int32) (timeoutMs : Int32 := -1) : IO Int32 := do
  let r ← pollFF fd events timeoutMs
  if r < 0 then throw (IO.userError s!"poll({fd}) 失敗")
  return r

end Sys.Fd
