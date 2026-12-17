/-! # Ipc.Shm — memfd shared memory + SCM_RIGHTS fd 傳遞（leanux v0.7）

- `memfd_create` 建立匿名共享記憶體 fd（可 seal、可傳遞給其他 process）。
- mmap 區域以 handle 表示（C registry），`read`/`write` 以 offset 存取；
  MAP_SHARED 時多個映射（同 process 或經 fd 傳遞的對端）看見同一內容。
- `sendFd`/`recvFd`：經 unix socket 以 SCM_RIGHTS 傳遞任意 fd
  （memfd、eventfd、socket…），附帶 1 byte payload。
-/

namespace Ipc

@[extern "leanux_ipc_last_error"] opaque lastErrorFF : IO String
@[extern "leanux_ipc_close_fd"] opaque closeFdFF (fd : Int32) : IO Bool
@[extern "leanux_ipc_memfd_create"]
opaque memfdCreateFF (name : @& String) (flags : UInt32) : IO Int32
@[extern "leanux_ipc_ftruncate"]
opaque ftruncateFF (fd : Int32) (size : UInt64) : IO Bool
@[extern "leanux_ipc_mmap_fd"]
opaque mmapFdFF (fd : Int32) (size : UInt64) (prot : UInt32) (shared : UInt8) : IO Int32
@[extern "leanux_ipc_map_read"]
opaque mapReadFF (h : Int32) (off : UInt64) (len : UInt32) : IO ByteArray
@[extern "leanux_ipc_map_write"]
opaque mapWriteFF (h : Int32) (off : UInt64) (data : @& ByteArray) : IO Bool
@[extern "leanux_ipc_map_close"] opaque mapCloseFF (h : Int32) : IO Bool
@[extern "leanux_ipc_socketpair"] opaque socketpairFF : IO Int64
@[extern "leanux_ipc_send_fd"]
opaque sendFdFF (sock : Int32) (fd : Int32) (byte : UInt8) : IO Bool
@[extern "leanux_ipc_recv_fd"] opaque recvFdFF (sock : Int32) : IO Int64

/-- 擲出帶 shim last_error 的 IO 例外。 -/
def throwLast (what : String) : IO α := do
  let e ← lastErrorFF
  throw (IO.userError (if e.isEmpty then what else s!"{what}：{e}"))

/-- memfd flags（Linux）。 -/
def MFD_CLOEXEC : UInt32 := 0x0001
def MFD_ALLOW_SEALING : UInt32 := 0x0002

/-- mmap prot（Linux PROT_*）。 -/
def PROT_READ : UInt32 := 0x1
def PROT_WRITE : UInt32 := 0x2

/-- 一塊 mmap 映射（handle 由 C registry 管理，close 後失效）。 -/
structure Mapping where
  handle : Int32
  size : Nat
deriving Repr

namespace Mapping

/-- 自 offset 讀至多 len bytes（超出映射範圍自動截斷）。 -/
def read (m : Mapping) (off : Nat := 0) (len : Nat := 0) : IO ByteArray := do
  let n := if len == 0 then m.size - off else len
  mapReadFF m.handle off.toUInt64 n.toUInt32

/-- 寫入 offset；超出映射範圍擲例外（不部分寫入）。 -/
def write (m : Mapping) (off : Nat) (data : ByteArray) : IO Unit := do
  unless ← mapWriteFF m.handle off.toUInt64 data do throwLast "map_write"

/-- munmap 並釋放 handle。 -/
def close (m : Mapping) : IO Unit := do
  unless ← mapCloseFF m.handle do throwLast "munmap"

end Mapping

/-- memfd 共享記憶體：fd + 已設定大小。 -/
structure Shm where
  fd : Int32
  size : Nat
deriving Repr

namespace Shm

/-- 建立 memfd 並 ftruncate 至 size bytes。name 僅供 /proc/<pid>/fd 顯示。 -/
def create (name : String) (size : Nat) (allowSealing : Bool := false) : IO Shm := do
  let flags := MFD_CLOEXEC ||| (if allowSealing then MFD_ALLOW_SEALING else 0)
  let fd ← memfdCreateFF name flags
  if fd < 0 then throwLast s!"memfd_create({name})"
  unless ← ftruncateFF fd size.toUInt64 do
    let _ ← closeFdFF fd
    throwLast "ftruncate(memfd)"
  return ⟨fd, size⟩

/-- 由既有 fd 包裝（例如 recvFd 收到的 memfd）；size 需呼叫端已知。 -/
def ofFd (fd : Int32) (size : Nat) : Shm := ⟨fd, size⟩

/-- mmap 整塊（預設 PROT_READ|PROT_WRITE + MAP_SHARED）。 -/
def map (s : Shm) (prot : UInt32 := PROT_READ ||| PROT_WRITE)
    (shared : Bool := true) : IO Mapping := do
  let h ← mmapFdFF s.fd s.size.toUInt64 prot (if shared then 1 else 0)
  if h < 0 then throwLast "mmap(memfd)"
  return ⟨h, s.size⟩

def close (s : Shm) : IO Unit := do
  unless ← closeFdFF s.fd do throwLast "close(memfd)"

end Shm

/-- unix socketpair（SOCK_STREAM），回 (fdA, fdB)；fd 傳遞通道。 -/
def socketpair : IO (Int32 × Int32) := do
  let v ← socketpairFF
  if v < 0 then throwLast "socketpair"
  return ((v >>> 32).toInt32, (v &&& 0xffffffff).toInt32)

/-- 經 unix socket 傳遞 fd（SCM_RIGHTS）+ 1 byte payload。 -/
def sendFd (sock : Int32) (fd : Int32) (byte : UInt8 := 0) : IO Unit := do
  unless ← sendFdFF sock fd byte do throwLast "sendmsg(SCM_RIGHTS)"

/-- 接收傳遞來的 fd + payload byte；回 (fd, byte)。EOF/無控制訊息擲例外。 -/
def recvFd (sock : Int32) : IO (Int32 × UInt8) := do
  let v ← recvFdFF sock
  if v < 0 then throwLast "recvmsg(SCM_RIGHTS)"
  return ((v >>> 8).toInt32, UInt8.ofNat (v &&& 0xff).toNatClampNeg)

/-- 關閉任意 fd（socketpair/eventfd 等共用）。 -/
def closeFd (fd : Int32) : IO Unit := do
  unless ← closeFdFF fd do throwLast s!"close({fd})"

/-- 純函數：socketpair 打包/解包往返（shim 格式 (a<<32)|b）。 -/
theorem socketpair_pack_sample :
    ((Int64.ofNat 5 <<< 32) ||| Int64.ofNat 7) >>> 32 = 5 ∧
    ((Int64.ofNat 5 <<< 32) ||| Int64.ofNat 7) &&& 0xffffffff = 7 := by
  decide

end Ipc
