import Ipc.Shm

/-! # Ipc.Mq — POSIX message queue 子集（leanux v0.7）

mq_open/send/receive/close/unlink。訊息帶 priority（高者先收）。
佇列存在 /dev/mqueue（mqueue 檔案系統需掛載；VM 實測可用）。
名稱須以 '/' 開頭且不含其他 '/'。
-/

namespace Ipc

@[extern "leanux_ipc_mq_open"]
opaque mqOpenFF (name : @& String) (maxmsg : UInt32) (msgsize : UInt32)
  (create : UInt8) (nonblock : UInt8) : IO Int32
@[extern "leanux_ipc_mq_send"]
opaque mqSendFF (mq : Int32) (data : @& ByteArray) (prio : UInt32) : IO Bool
@[extern "leanux_ipc_mq_receive"]
opaque mqReceiveFF (mq : Int32) (bufsize : UInt32) : IO ByteArray
@[extern "leanux_ipc_mq_close"] opaque mqCloseFF (mq : Int32) : IO Bool
@[extern "leanux_ipc_mq_unlink"] opaque mqUnlinkFF (name : @& String) : IO Bool

/-- POSIX 訊息佇列。msgsize 為建立時上限（receive buffer 依此配置）。 -/
structure Mq where
  fd : Int32
  name : String
  msgsize : Nat
deriving Repr

namespace Mq

/-- 建立或開啟佇列（O_CREAT 語意：已存在則開啟，屬性以既有為準）。 -/
def create (name : String) (maxmsg : Nat := 10) (msgsize : Nat := 8192)
    (nonblock : Bool := false) : IO Mq := do
  let fd ← mqOpenFF name maxmsg.toUInt32 msgsize.toUInt32 1
    (if nonblock then 1 else 0)
  if fd < 0 then throwLast s!"mq_open({name})"
  return ⟨fd, name, msgsize⟩

/-- 開啟既有佇列（不存在擲例外）。msgsize 須 >= 佇列實際 msgsize。 -/
def openExisting (name : String) (msgsize : Nat := 8192) (nonblock : Bool := false) :
    IO Mq := do
  let fd ← mqOpenFF name 0 msgsize.toUInt32 0 (if nonblock then 1 else 0)
  if fd < 0 then throwLast s!"mq_open({name})"
  return ⟨fd, name, msgsize⟩

/-- 送一則訊息（priority 0..31，高者先被 receive）。 -/
def send (q : Mq) (data : ByteArray) (prio : Nat := 0) : IO Unit := do
  unless ← mqSendFF q.fd data prio.toUInt32 do throwLast "mq_send"

/-- 收一則訊息，回 (priority, payload)；nonblock 且佇列空回 none。 -/
def receive? (q : Mq) : IO (Option (Nat × ByteArray)) := do
  let raw ← mqReceiveFF q.fd q.msgsize.toUInt32
  if raw.size < 4 then return none
  let prio := (raw.get! 0).toNat ||| ((raw.get! 1).toNat <<< 8) |||
    ((raw.get! 2).toNat <<< 16) ||| ((raw.get! 3).toNat <<< 24)
  return some (prio, raw.extract 4 raw.size)

def close (q : Mq) : IO Unit := do
  unless ← mqCloseFF q.fd do throwLast "mq_close"

/-- 移除佇列名稱（所有開啟者關閉後佇列銷毀）。 -/
def unlink (name : String) : IO Unit := do
  unless ← mqUnlinkFF name do throwLast s!"mq_unlink({name})"

end Mq

/-- 純函數：mq_receive 打包格式（4 bytes LE priority + payload）解包樣本。 -/
theorem mq_prio_unpack_sample :
    (let raw : ByteArray := ⟨#[5, 0, 0, 0, 65]⟩
     (raw.get! 0).toNat ||| ((raw.get! 1).toNat <<< 8)) = 5 := by
  decide

end Ipc
