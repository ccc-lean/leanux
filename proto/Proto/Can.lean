/-! # Proto.Can — SocketCAN 探測與 CAN frame 編解碼（leanux v1.4）

    實測（2026-12-17 VM）：PF_CAN socket 建立回 EAFNOSUPPORT (97)，
    核心未啟用 CAN；vcan 需 CAP_NET_ADMIN 亦不可。編解碼純 Lean：
    struct can_frame（16 bytes）與 candump 行格式。 -/
namespace Proto.Can

/-- socket(family,type,proto) 探測：0 成功，否則 errno。 -/
@[extern "leanux_proto_probe"]
opaque probeRaw (family type proto : UInt32) : IO UInt32

/-- PF_CAN=29, SOCK_RAW=3, CAN_RAW=1。VM 實測回 97 (EAFNOSUPPORT)。 -/
def probe : IO UInt32 := probeRaw 29 3 1

def effFlag : Nat := 0x80000000  -- CAN_EFF_FLAG 擴展幀
def rtrFlag : Nat := 0x40000000  -- CAN_RTR_FLAG
def errFlag : Nat := 0x20000000  -- CAN_ERR_FLAG
def sffMask : Nat := 0x7FF
def effMask : Nat := 0x1FFFFFFF

structure Frame where
  id : Nat
  extended : Bool := false
  rtr : Bool := false
  data : ByteArray := ⟨#[]⟩
deriving Inhabited

instance : Repr Frame := ⟨fun f _ => s!"Can.Frame id={f.id} ext={f.extended} rtr={f.rtr} data={f.data.data}"⟩

instance : DecidableEq Frame := fun a b =>
  if h1 : a.id = b.id then
    if h2 : a.extended = b.extended then
      if h3 : a.rtr = b.rtr then
        if h4 : a.data.data = b.data.data then
          isTrue (by cases a; cases b; simp_all [ByteArray.ext_iff])
        else isFalse (fun h => h4 (by rw [h]))
      else isFalse (fun h => h3 (by rw [h]))
    else isFalse (fun h => h2 (by rw [h]))
  else isFalse (fun h => h1 (by rw [h]))

private def u32le (n : Nat) : Array UInt8 :=
  #[(n % 256).toUInt8, ((n / 256) % 256).toUInt8,
    ((n / 65536) % 256).toUInt8, ((n / 16777216) % 256).toUInt8]

/-- 編碼 struct can_frame：can_id u32 LE（含旗標）、len u8、pad/reserved
    3 bytes、data 8 bytes（不足補 0）。data 超過 8 截斷（經典 CAN）。 -/
def encode (f : Frame) : ByteArray :=
  let rawId := (f.id &&& (if f.extended then effMask else sffMask))
    ||| (if f.extended then effFlag else 0)
    ||| (if f.rtr then rtrFlag else 0)
  let data := f.data.extract 0 8
  ⟨u32le rawId ++ #[data.size.toUInt8, 0, 0, 0]
    ++ data.data ++ Array.replicate (8 - data.size) 0⟩

/-- 解碼 struct can_frame（至少 16 bytes）。 -/
def decode (b : ByteArray) : Option Frame := do
  if b.size < 16 then none
  let rawId := (b.get! 0).toNat + (b.get! 1).toNat * 256
    + (b.get! 2).toNat * 65536 + (b.get! 3).toNat * 16777216
  let len := min (b.get! 4).toNat 8
  let extended := rawId &&& effFlag != 0
  return ⟨rawId &&& (if extended then effMask else sffMask), extended,
    rawId &&& rtrFlag != 0, b.extract 8 (8 + len)⟩

private def hexVal (c : Char) : Option Nat :=
  if '0' ≤ c && c ≤ '9' then some (c.toNat - '0'.toNat)
  else if 'a' ≤ c && c ≤ 'f' then some (c.toNat - 'a'.toNat + 10)
  else if 'A' ≤ c && c ≤ 'F' then some (c.toNat - 'A'.toNat + 10)
  else none

private def parseHex (s : String) : Option Nat :=
  s.toList.foldlM (fun acc c => hexVal c |>.map (acc * 16 + ·)) 0

/-- 解析 candump 行：`can0  123#DEADBEEF` 或 `can0  12345678#R`（RTR）。
    回 (介面, frame)。 -/
def parseCandump (line : String) : Option (String × Frame) := do
  let parts := (line.splitOn " ").filter (· != "")
  if parts.length < 2 then none
  let iface := parts.getD 0 ""
  let spec := parts.getD 1 ""
  match spec.splitOn "#" with
  | [idStr, dataStr] =>
    let id ← parseHex idStr
    if dataStr == "R" || dataStr == "r" then
      return (iface, ⟨id, id > sffMask, true, ⟨#[]⟩⟩)
    if dataStr.length % 2 != 0 then none
    let bytes ← (List.range (dataStr.length / 2)).mapM fun i =>
      parseHex (String.ofList ((dataStr.toList.drop (i * 2)).take 2))
        |>.map (fun (x : Nat) => x.toUInt8)
    return (iface, ⟨id, id > sffMask, false, ⟨bytes.toArray⟩⟩)
  | _ => none

theorem encode_decode_sample :
    decode (encode ⟨0x123, false, false, ⟨#[0xDE, 0xAD]⟩⟩)
      = some ⟨0x123, false, false, ⟨#[0xDE, 0xAD]⟩⟩ := by native_decide

theorem encode_extended_sample :
    (encode ⟨0x1234567, true, true, ⟨#[]⟩⟩).size = 16
      ∧ decode (encode ⟨0x1234567, true, true, ⟨#[]⟩⟩)
        = some ⟨0x1234567, true, true, ⟨#[]⟩⟩ := by native_decide

theorem parseCandump_sample :
    parseCandump "can0  123#DEADBEEF"
      = some ("can0", ⟨0x123, false, false, ⟨#[0xDE, 0xAD, 0xBE, 0xEF]⟩⟩) := by
  native_decide

end Proto.Can
