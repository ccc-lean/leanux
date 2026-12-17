import Svc.Dbus

/-! # Proto.Bluetooth — Bluetooth 探測與解析子集（leanux v1.4）

    實測（2026-12-17 VM）：無藍牙硬體（/sys/class/bluetooth 不存在），
    HCI socket（AF_BLUETOOTH/BTPROTO_HCI）回 EAFNOSUPPORT (97)，
    無 system dbus（/run/dbus 無 system_bus_socket），BlueZ 列舉不可。
    本模組：HCI 探測、BlueZ dbus 列舉嘗試（複用 Svc.Dbus，失敗回
    錯誤字串誠實呈現）、MAC/UUID 解析、bluetoothctl 輸出解析。 -/
namespace Proto.Bluetooth

/-- socket(family,type,proto) 探測：0 成功，否則 errno。 -/
@[extern "leanux_proto_probe"]
opaque probeRaw (family type proto : UInt32) : IO UInt32

/-- AF_BLUETOOTH=31, SOCK_RAW=3, BTPROTO_HCI=1。VM 實測回 97。 -/
def probeHci : IO UInt32 := probeRaw 31 3 1

/-- BlueZ 經 system dbus 列舉：連上回名稱清單（含 org.bluez 與否），
    連不上回錯誤訊息（VM 無 system bus 預期失敗）。 -/
def bluezNames : IO (Except String (List String)) := do
  try
    let conn ← Svc.Dbus.connect "unix:path=/run/dbus/system_bus_socket"
    let names ← conn.listNames
    conn.close
    return .ok (names.filter (fun n => n.startsWith "org.bluez"))
  catch e =>
    return .error (toString e)

/-- MAC 位址解析 "AA:BB:CC:DD:EE:FF" → 6 bytes。 -/
def parseMac (s : String) : Option (Array UInt8) := do
  let parts := s.splitOn ":"
  if parts.length != 6 then none
  let bytes ← parts.mapM fun p =>
    if p.length != 2 then none
    else p.toList.foldlM (fun acc c =>
      let v := if '0' ≤ c && c ≤ '9' then some (c.toNat - '0'.toNat)
        else if 'a' ≤ c && c ≤ 'f' then some (c.toNat - 'a'.toNat + 10)
        else if 'A' ≤ c && c ≤ 'F' then some (c.toNat - 'A'.toNat + 10)
        else none
      v.map (acc * 16 + ·)) 0 |>.map (·.toUInt8)
  return bytes.toArray

private def hex2 (n : Nat) : String :=
  let d := Nat.toDigits 16 n
  String.ofList ((if d.length == 1 then ['0'] else []) ++ d)
    |>.map Char.toUpper

/-- MAC bytes → "AA:BB:..."。 -/
def formatMac (b : Array UInt8) : String :=
  String.intercalate ":" (b.toList.map (fun c => hex2 c.toNat))

/-- Bluetooth UUID：16-bit 短碼展開為 base UUID
    （0000XXXX-0000-1000-8000-00805F9B34FB）；完整 UUID 原樣小寫回傳；
    格式不合回 none。 -/
def expandUuid (s : String) : Option String :=
  let isHex (c : Char) := c.isDigit || ('a' ≤ c && c ≤ 'f')
    || ('A' ≤ c && c ≤ 'F')
  if s.length == 4 && s.toList.all isHex then
    some ("0000" ++ s.toLower ++ "-0000-1000-8000-00805f9b34fb")
  else if s.length == 36 && (s.splitOn "-").map String.length == [8, 4, 4, 4, 12]
      && s.toList.all (fun c => isHex c || c == '-') then
    some s.toLower
  else none

structure Adapter where
  mac : String
  name : String := ""
  powered : Bool := false
deriving Repr, Inhabited, DecidableEq

/-- 解析 `bluetoothctl show` 子集：Controller MAC / Name / Powered。 -/
def parseBluetoothctlShow (s : String) : Option Adapter := Id.run do
  let mut mac := ""
  let mut name := ""
  let mut powered := false
  for raw in s.splitOn "\n" do
    let line := String.ofList
      ((raw.toList.dropWhile Char.isWhitespace))
    if line.startsWith "Controller " then
      mac := (((line.drop 11).toString).splitOn " ").getD 0 ""
    else if line.startsWith "Name: " then
      name := (line.drop 6).toString
    else if line.startsWith "Powered: " then
      powered := ((line.drop 9).toString).startsWith "yes"
  if mac.isEmpty then return none
  return some ⟨mac, name, powered⟩

/-- 解析 `bluetoothctl devices`：每列 "Device MAC Name..."。 -/
def parseBluetoothctlDevices (s : String) : Array (String × String) :=
  ((s.splitOn "\n").filterMap fun line =>
    if line.startsWith "Device " then
      let rest := (line.drop 7).toString
      match rest.splitOn " " with
      | mac :: nameParts =>
        some (mac, String.intercalate " " nameParts)
      | _ => none
    else none).toArray

theorem mac_roundtrip_sample :
    (parseMac "AA:BB:CC:DD:EE:FF").map formatMac
      = some "AA:BB:CC:DD:EE:FF" := by native_decide

theorem expandUuid_sample :
    expandUuid "180F" = some "0000180f-0000-1000-8000-00805f9b34fb"
      ∧ expandUuid "xyz" = none := by native_decide

theorem parseShow_sample :
    parseBluetoothctlShow
        "Controller AA:BB:CC:DD:EE:FF (public)\n\tName: myhost\n\tPowered: yes\n"
      = some ⟨"AA:BB:CC:DD:EE:FF", "myhost", true⟩ := by native_decide

end Proto.Bluetooth
