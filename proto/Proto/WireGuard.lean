/-! # Proto.WireGuard — WireGuard 探測與解析子集（leanux v1.4）

    實測（2026-12-17 VM）：generic netlink socket 可開，但無 wireguard
    family/裝置（`wg show` 空輸出 exit 0）。本模組：
    - `familyId`：genetlink CTRL_CMD_GETFAMILY "wireguard" 解析
      （>0 = family id，<0 = -errno；VM 實測結果見 README-net2）；
    - `parseWgDump`：`wg show all dump` TSV 解析；
    - `parseDeviceAttrs`：WG_CMD_GET_DEVICE 回應的 nlattr TLV 純 Lean
      解析（合成樣本驗證，有裝置時可直接接 raw 回應）。 -/
namespace Proto.WireGuard

/-- genetlink family 解析：>0 family id，<0 為 -errno。 -/
@[extern "leanux_proto_genl_family"]
opaque genlFamily (name : @& String) : IO Int32

/-- "wireguard" family id 探測。 -/
def familyId : IO Int32 := genlFamily "wireguard"

-- WG genl 常數（linux/wireguard.h）
def cmdGetDevice : Nat := 0
def cmdSetDevice : Nat := 1
namespace DeviceAttr
def ifname : Nat := 1
def ifindex : Nat := 2
def privateKey : Nat := 3
def publicKey : Nat := 4
def listenPort : Nat := 6
def fwmark : Nat := 7
def peers : Nat := 8
end DeviceAttr
namespace PeerAttr
def publicKey : Nat := 1
def endpoint : Nat := 4
def lastHandshake : Nat := 6
def rxBytes : Nat := 7
def txBytes : Nat := 8
def allowedIps : Nat := 9
end PeerAttr

structure Peer where
  publicKey : String
  endpoint : String := ""
  allowedIps : String := ""
  lastHandshake : Nat := 0
  rxBytes : Nat := 0
  txBytes : Nat := 0
deriving Repr, Inhabited, DecidableEq

structure Device where
  name : String
  publicKey : String := ""
  listenPort : Nat := 0
  fwmark : String := ""
  peers : Array Peer := #[]
deriving Repr, Inhabited

private def fields (line : String) : List String := line.splitOn "\t"

/-- 解析 `wg show all dump`：介面列
    （name, private, public, listen-port, fwmark）與 peer 列
    （name, public, preshared, endpoint, allowed-ips, handshake, rx, tx, keepalive）。
    private key 不保存。 -/
def parseWgDump (s : String) : Array Device := Id.run do
  let mut devs : Array Device := #[]
  for line in s.splitOn "\n" do
    if line.isEmpty then continue
    let f := fields line
    if f.length == 5 then
      devs := devs.push ⟨f.getD 0 "", f.getD 2 "",
        (f.getD 3 "0").toNat?.getD 0, f.getD 4 "", #[]⟩
    else if f.length ≥ 9 then
      let peer : Peer := ⟨f.getD 1 "", f.getD 3 "", f.getD 4 "",
        (f.getD 5 "0").toNat?.getD 0, (f.getD 6 "0").toNat?.getD 0,
        (f.getD 7 "0").toNat?.getD 0⟩
      devs := devs.map fun d =>
        if d.name == f.getD 0 "" then { d with peers := d.peers.push peer }
        else d
  return devs

/-- nlattr TLV 解析：回 (type, payload) 陣列（4-byte 對齊）。 -/
def parseAttrs (b : ByteArray) : Array (Nat × ByteArray) := Id.run do
  let mut out : Array (Nat × ByteArray) := #[]
  let mut off := 0
  while off + 4 ≤ b.size do
    let len := (b.get! off).toNat + (b.get! (off + 1)).toNat * 256
    let typ := (b.get! (off + 2)).toNat + (b.get! (off + 3)).toNat * 256
    if len < 4 || off + len > b.size then break
    out := out.push (typ, b.extract (off + 4) (off + len))
    off := off + ((len + 3) / 4) * 4
  return out

private def attrString (attrs : Array (Nat × ByteArray)) (typ : Nat) :
    Option String :=
  attrs.find? (·.1 == typ) |>.map fun (_, v) =>
    String.ofList ((v.toList.filter (· != 0)).map
      (fun c => Char.ofNat c.toNat))

private def attrU16 (attrs : Array (Nat × ByteArray)) (typ : Nat) : Nat :=
  match attrs.find? (·.1 == typ) with
  | some (_, v) =>
    if v.size ≥ 2 then (v.get! 0).toNat + (v.get! 1).toNat * 256 else 0
  | none => 0

/-- WG_CMD_GET_DEVICE 回應 attrs → Device（name/listenPort；
    publicKey 為 32-byte 原始金鑰，此處以 hex 呈現）。 -/
def parseDeviceAttrs (b : ByteArray) : Device :=
  let attrs := parseAttrs b
  let hexKey := match attrs.find? (·.1 == DeviceAttr.publicKey) with
    | some (_, v) => String.join (v.toList.map
        (fun c => (if c.toNat < 16 then "0" else "") ++
          String.ofList (Nat.toDigits 16 c.toNat)))
    | none => ""
  ⟨attrString attrs DeviceAttr.ifname |>.getD "", hexKey,
   attrU16 attrs DeviceAttr.listenPort, "", #[]⟩

/-- 樣本：wg dump 一介面一 peer。 -/
theorem parseWgDump_sample :
    let devs := parseWgDump
      "wg0\t(priv)\tPUBKEY=\t51820\toff\n\
       wg0\tPEERKEY=\t(none)\t1.2.3.4:51820\t10.0.0.2/32\t1700000000\t1024\t2048\t25\n"
    devs.size = 1 ∧ (devs.getD 0 default).listenPort = 51820
      ∧ (devs.getD 0 default).peers.size = 1
      ∧ ((devs.getD 0 default).peers.getD 0 default).rxBytes = 1024 := by
  native_decide

/-- 樣本：合成 nlattr（ifname="wg0", listen-port=51820）解析。 -/
theorem parseDeviceAttrs_sample :
    let b : ByteArray := ⟨#[
      8, 0, 1, 0, 119, 103, 48, 0,        -- type1 len8 "wg0\0"
      6, 0, 6, 0, 108, 202, 0, 0]⟩        -- type6 len6 port 51820=0xCA6C LE
    let d := parseDeviceAttrs b
    d.name = "wg0" ∧ d.listenPort = 51820 := by native_decide

end Proto.WireGuard
