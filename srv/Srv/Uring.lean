/-! # Srv.Uring — io_uring 非同步 I/O（leanux v0.2.5，Linux 專屬）

直接 syscall io_uring_setup/enter/register，不依賴 liburing
（C shim：srv/c/leanux_uring_shim.c）。C 側封裝 ring 與 pending buffer，
Lean 只看 `UInt64` handle。

模型：`submit*` 只填 SQE 不送核心（可批次），`flush` 一次提交，
`waitCqe` 收割完成事件（會先 flush 待提交者）。每個 op 以 `userData`
標識，CQE 回 `(userData, res, data)`；`res < 0` 即 `-errno`，
read 的 `data` 為讀到的 bytes（write/accept/nop 為空，accept 的
新 fd 在 `res`）。

v1.2 擴充：multishot accept、provided buffer ring、linked SQE、
cancel/close op（見檔尾）。限制：單一 ring 非 thread-safe（一個 ring 一個執行緒收割）；
read buffer 由 C 側配置、完成時釋放；fixed buffers 註冊後不可更改
（需 close ring 重建）。 -/
namespace Srv

/-- 最近一次 shim 錯誤訊息（含 errno）。 -/
@[extern "leanux_uring_last_error"] opaque uringLastError : IO String

@[extern "leanux_uring_create"]
opaque uringCreateFF (entries : UInt32) (sqpoll : Bool) : IO UInt64
@[extern "leanux_uring_close"] opaque uringCloseFF (h : UInt64) : IO Bool
@[extern "leanux_uring_submit_nop"]
opaque uringSubmitNopFF (h : UInt64) (userData : UInt64) : IO Bool
@[extern "leanux_uring_submit_accept"]
opaque uringSubmitAcceptFF (h : UInt64) (fd : Int32) (userData : UInt64) : IO Bool
@[extern "leanux_uring_submit_read"]
opaque uringSubmitReadFF (h : UInt64) (fd : Int32) (len : UInt32)
  (offset : Int64) (userData : UInt64) : IO Bool
@[extern "leanux_uring_submit_write"]
opaque uringSubmitWriteFF (h : UInt64) (fd : Int32) (data : @& ByteArray)
  (offset : Int64) (userData : UInt64) : IO Bool
@[extern "leanux_uring_register_buffers"]
opaque uringRegisterBuffersFF (h : UInt64) (count size : UInt32) : IO Bool
@[extern "leanux_uring_submit_read_fixed"]
opaque uringSubmitReadFixedFF (h : UInt64) (fd : Int32) (bufIdx len : UInt32)
  (offset : Int64) (userData : UInt64) : IO Bool
@[extern "leanux_uring_submit_write_fixed"]
opaque uringSubmitWriteFixedFF (h : UInt64) (fd : Int32) (bufIdx len : UInt32)
  (offset : Int64) (userData : UInt64) : IO Bool
@[extern "leanux_uring_fixed_put"]
opaque uringFixedPutFF (h : UInt64) (bufIdx : UInt32) (data : @& ByteArray) : IO Bool
@[extern "leanux_uring_fixed_get"]
opaque uringFixedGetFF (h : UInt64) (bufIdx len : UInt32) : IO ByteArray
@[extern "leanux_uring_flush"] opaque uringFlushFF (h : UInt64) : IO Int32
@[extern "leanux_uring_wait_cqe"]
opaque uringWaitCqeFF (h : UInt64) (timeoutMs : Int32) : IO ByteArray
@[extern "leanux_uring_open_file"]
opaque uringOpenFileFF (path : @& String) (writeMode : Bool) : IO Int32
@[extern "leanux_uring_close_fd"] opaque uringCloseFdFF (fd : Int32) : IO Bool
@[extern "leanux_uring_tcp_listen"] opaque uringTcpListenFF (port : UInt32) : IO Int64
@[extern "leanux_uring_tcp_connect"] opaque uringTcpConnectFF (port : UInt32) : IO Int32
@[extern "leanux_uring_send_fd"]
opaque uringSendFdFF (fd : Int32) (data : @& ByteArray) : IO Int64
@[extern "leanux_uring_recv_fd"]
opaque uringRecvFdFF (fd : Int32) (len : UInt32) : IO ByteArray

/-- 完成事件。`res`：read/write = bytes 數、accept = 新 fd、nop = 0；
    負值 = -errno。`data` 僅 read 非空。 -/
structure Cqe where
  userData : UInt64
  res : Int32
  flags : UInt32
  data : ByteArray
deriving Inhabited

/-- io_uring ring handle。 -/
structure Uring where
  handle : UInt64
deriving Inhabited

private def throwUring (what : String) : IO α := do
  throw (IO.userError s!"{what} 失敗：{← uringLastError}")

/-- 建立 ring。`entries` 會被核心 round up 到 2 的冪；
    `sqpoll` 開 SQPOLL kernel thread（免 enter 提交，需權限/耗 CPU，預設關）。 -/
def Uring.create (entries : UInt32 := 256) (sqpoll : Bool := false) : IO Uring := do
  let h ← uringCreateFF entries sqpoll
  if h == 0 then throwUring "io_uring_setup"
  return ⟨h⟩

def Uring.close (r : Uring) : IO Unit := do
  let _ ← uringCloseFF r.handle

/-- withUring：確保 close。 -/
def withUring (entries : UInt32 := 256) (f : Uring → IO α) : IO α := do
  let r ← Uring.create entries
  try f r finally r.close

private def checkSubmit (ok : Bool) (what : String) : IO Unit := do
  unless ok do throwUring what

def Uring.submitNop (r : Uring) (userData : UInt64) : IO Unit := do
  checkSubmit (← uringSubmitNopFF r.handle userData) "submitNop"

def Uring.submitAccept (r : Uring) (listenFd : Int32) (userData : UInt64) : IO Unit := do
  checkSubmit (← uringSubmitAcceptFF r.handle listenFd userData) "submitAccept"

/-- read：`offset = -1` 用目前位置（socket 必須 -1）；檔案可給絕對 offset。 -/
def Uring.submitRead (r : Uring) (fd : Int32) (len : UInt32)
    (userData : UInt64) (offset : Int64 := -1) : IO Unit := do
  checkSubmit (← uringSubmitReadFF r.handle fd len offset userData) "submitRead"

def Uring.submitWrite (r : Uring) (fd : Int32) (data : ByteArray)
    (userData : UInt64) (offset : Int64 := -1) : IO Unit := do
  checkSubmit (← uringSubmitWriteFF r.handle fd data offset userData) "submitWrite"

/-- 註冊 fixed buffers（count 個 size bytes）；之後用 submitRead/WriteFixed。 -/
def Uring.registerBuffers (r : Uring) (count size : UInt32) : IO Unit := do
  checkSubmit (← uringRegisterBuffersFF r.handle count size) "registerBuffers"

def Uring.submitReadFixed (r : Uring) (fd : Int32) (bufIdx len : UInt32)
    (userData : UInt64) (offset : Int64 := -1) : IO Unit := do
  checkSubmit (← uringSubmitReadFixedFF r.handle fd bufIdx len offset userData)
    "submitReadFixed"

def Uring.submitWriteFixed (r : Uring) (fd : Int32) (bufIdx len : UInt32)
    (userData : UInt64) (offset : Int64 := -1) : IO Unit := do
  checkSubmit (← uringSubmitWriteFixedFF r.handle fd bufIdx len offset userData)
    "submitWriteFixed"

/-- 填 fixed buffer（writeFixed 前）。 -/
def Uring.fixedPut (r : Uring) (bufIdx : UInt32) (data : ByteArray) : IO Unit := do
  checkSubmit (← uringFixedPutFF r.handle bufIdx data) "fixedPut"

/-- 取 fixed buffer 內容（readFixed 完成後，len = CQE res）。 -/
def Uring.fixedGet (r : Uring) (bufIdx len : UInt32) : IO ByteArray :=
  uringFixedGetFF r.handle bufIdx len

/-- 把已填 SQE 一次提交進核心，回提交數。 -/
def Uring.flush (r : Uring) : IO Int32 := do
  let n ← uringFlushFF r.handle
  if n < 0 then throwUring "io_uring_enter submit"
  return n

private def getU64LE (b : ByteArray) (i : Nat) : UInt64 := Id.run do
  let mut v : UInt64 := 0
  for k in [0:8] do
    v := v ||| (b.get! (i + k)).toUInt64 <<< (8 * k).toUInt64
  return v

private def getU32LE (b : ByteArray) (i : Nat) : UInt32 := Id.run do
  let mut v : UInt32 := 0
  for k in [0:4] do
    v := v ||| (b.get! (i + k)).toUInt32 <<< (8 * k).toUInt32
  return v

/-- 等一個 CQE（先 flush 待提交）。`timeoutMs < 0` 無限等、`0` 只收割現有、
    `>0` 逾時回 `none`。 -/
def Uring.waitCqe (r : Uring) (timeoutMs : Int32 := -1) : IO (Option Cqe) := do
  let b ← uringWaitCqeFF r.handle timeoutMs
  if b.size < 16 then return none
  return some {
    userData := getU64LE b 0
    res := (getU32LE b 8).toInt32
    flags := getU32LE b 12
    data := b.extract 16 b.size
  }

/-- 批次提交後收割 n 個 CQE（順序為完成順序）。 -/
def Uring.waitCqes (r : Uring) (n : Nat) (timeoutMs : Int32 := 5000) :
    IO (Array Cqe) := do
  let mut acc : Array Cqe := #[]
  while acc.size < n do
    match ← r.waitCqe timeoutMs with
    | some c => acc := acc.push c
    | none => break
  return acc

/-! ## fd 輔助（server/test 用，避免依賴 Net/Sys 模組） -/

/-- 開檔取 fd（writeMode = 建立/截斷寫入）。 -/
def openFileFd (path : String) (writeMode : Bool := false) : IO Int32 := do
  let fd ← uringOpenFileFF path writeMode
  if fd < 0 then throwUring s!"open {path}"
  return fd

def closeFd (fd : Int32) : IO Unit := do
  let _ ← uringCloseFdFF fd

/-- 綁 127.0.0.1 listen；port 0 = 任意。回 (fd, actualPort)。 -/
def tcpListenFd (port : UInt32 := 0) : IO (Int32 × UInt32) := do
  let v ← uringTcpListenFF port
  if v < 0 then throwUring "tcp listen"
  return ((v >>> 32).toInt32, (v &&& 0xffffffff).toNatClampNeg.toUInt32)

def tcpConnectFd (port : UInt32) : IO Int32 := do
  let fd ← uringTcpConnectFF port
  if fd < 0 then throwUring "tcp connect"
  return fd

def sendFd (fd : Int32) (data : ByteArray) : IO Int64 :=
  uringSendFdFF fd data

def recvFd (fd : Int32) (len : UInt32) : IO ByteArray :=
  uringRecvFdFF fd len

/-! ## v1.2 擴充：multishot accept / provided buffers / linked SQE / cancel

核心版本：multishot accept 與 pbuf ring 需 kernel >= 5.19、
multishot recv >= 6.0；舊核心 op 以 `-EINVAL` 完成，呼叫端 fallback。
CQE flags：`IORING_CQE_F_BUFFER = 1`（bid 在 flags >>> 16）、
`IORING_CQE_F_MORE = 2`（multishot op 還活著，會再產生 CQE）。 -/

@[extern "leanux_uring_features"] opaque uringFeaturesFF (h : UInt64) : IO UInt32
@[extern "leanux_uring_submit_accept_multishot"]
opaque uringSubmitAcceptMultishotFF (h : UInt64) (fd : Int32) (userData : UInt64) : IO Bool
@[extern "leanux_uring_register_pbuf_ring"]
opaque uringRegisterPbufRingFF (h : UInt64) (bgid count bufSize : UInt32) : IO Bool
@[extern "leanux_uring_pbuf_get"]
opaque uringPbufGetFF (h : UInt64) (bgid bid len : UInt32) : IO ByteArray
@[extern "leanux_uring_pbuf_recycle"]
opaque uringPbufRecycleFF (h : UInt64) (bgid bid : UInt32) : IO Bool
@[extern "leanux_uring_submit_recv_provided"]
opaque uringSubmitRecvProvidedFF (h : UInt64) (fd : Int32) (bgid : UInt32)
  (multishot : Bool) (userData : UInt64) : IO Bool
@[extern "leanux_uring_link_last"]
opaque uringLinkLastFF (h : UInt64) (hard : Bool) : IO Bool
@[extern "leanux_uring_submit_cancel"]
opaque uringSubmitCancelFF (h : UInt64) (target userData : UInt64) : IO Bool
@[extern "leanux_uring_submit_close"]
opaque uringSubmitCloseFF (h : UInt64) (fd : Int32) (userData : UInt64) : IO Bool
@[extern "leanux_uring_tcp_listen2"]
opaque uringTcpListen2FF (port backlog : UInt32) (reusePort : Bool) : IO Int64

/-- CQE flags 是否含 IORING_CQE_F_MORE（multishot op 還活著）。 -/
def Cqe.hasMore (c : Cqe) : Bool := c.flags &&& 2 != 0

/-- CQE 的 provided buffer id（flags 含 F_BUFFER 時有效）。 -/
def Cqe.bufferId? (c : Cqe) : Option UInt32 :=
  if c.flags &&& 1 != 0 then some (c.flags >>> 16) else none

/-- ring 的 IORING_FEAT_* 特性位元。 -/
def Uring.features (r : Uring) : IO UInt32 := uringFeaturesFF r.handle

/-- multishot accept：一個 SQE 多個 CQE（同 userData）；
    `cqe.hasMore = false` 表示已終止，需重新 submit。 -/
def Uring.submitAcceptMultishot (r : Uring) (listenFd : Int32)
    (userData : UInt64) : IO Unit := do
  checkSubmit (← uringSubmitAcceptMultishotFF r.handle listenFd userData)
    "submitAcceptMultishot"

/-- 註冊 provided buffer ring（count 須 2 的冪；bgid 自選 0..65535）。 -/
def Uring.registerPbufRing (r : Uring) (bgid count bufSize : UInt32) : IO Unit := do
  checkSubmit (← uringRegisterPbufRingFF r.handle bgid count bufSize)
    "registerPbufRing"

/-- 取 provided buffer 內容（recv CQE 後、recycle 前）。 -/
def Uring.pbufGet (r : Uring) (bgid bid len : UInt32) : IO ByteArray :=
  uringPbufGetFF r.handle bgid bid len

/-- 把 provided buffer 放回 ring 供核心再用（取完資料必須呼叫，
    否則 ring 耗盡後 recv 以 -ENOBUFS 完成）。 -/
def Uring.pbufRecycle (r : Uring) (bgid bid : UInt32) : IO Unit := do
  checkSubmit (← uringPbufRecycleFF r.handle bgid bid) "pbufRecycle"

/-- provided-buffer recv：核心自選 buffer，CQE `bufferId?` 給 bid。
    `multishot = true` 需 kernel >= 6.0（CQE hasMore 表示還活著）。 -/
def Uring.submitRecvProvided (r : Uring) (fd : Int32) (bgid : UInt32)
    (userData : UInt64) (multishot : Bool := false) : IO Unit := do
  checkSubmit (← uringSubmitRecvProvidedFF r.handle fd bgid multishot userData)
    "submitRecvProvided"

/-- 把最近 submit 的 SQE 與下一個 SQE 連結（linked chain）。
    `hard = false`（IO_LINK）：前者失敗後者 -ECANCELED；
    `hard = true`（IO_HARDLINK）：不論成敗都執行。
    須在 flush 前、緊接下一個 submit 之前呼叫。 -/
def Uring.linkLast (r : Uring) (hard : Bool := false) : IO Unit := do
  checkSubmit (← uringLinkLastFF r.handle hard) "linkLast"

/-- 取消 userData 指定的 op（cancel 本身 CQE res 0 / -ENOENT）。 -/
def Uring.submitCancel (r : Uring) (target userData : UInt64) : IO Unit := do
  checkSubmit (← uringSubmitCancelFF r.handle target userData) "submitCancel"

/-- 非同步 close fd（linked chain 收尾常用）。 -/
def Uring.submitClose (r : Uring) (fd : Int32) (userData : UInt64) : IO Unit := do
  checkSubmit (← uringSubmitCloseFF r.handle fd userData) "submitClose"

/-- 127.0.0.1 listen 進階版（backlog / SO_REUSEPORT 多 worker）。 -/
def tcpListenFd2 (port : UInt32 := 0) (backlog : UInt32 := 512)
    (reusePort : Bool := false) : IO (Int32 × UInt32) := do
  let v ← uringTcpListen2FF port backlog reusePort
  if v < 0 then throwUring "tcp listen2"
  return ((v >>> 32).toInt32, (v &&& 0xffffffff).toNatClampNeg.toUInt32)


end Srv
