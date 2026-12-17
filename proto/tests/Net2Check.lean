import Proto.Nft
import Proto.WireGuard
import Proto.Wifi
import Proto.Can
import Proto.Bluetooth

/-! Net2Check：解析樣本（定理已在模組內 native_decide 驗證，
    此處再跑執行期斷言）+ 環境權限探測（結果印出，不假設可用）。 -/

def check (name : String) (cond : Bool) : IO Bool := do
  IO.println s!"{if cond then "PASS" else "FAIL"} {name}"
  return cond

def main : IO UInt32 := do
  let mut results : Array Bool := #[]
  -- nft JSON 解析
  let rs := Proto.Nft.parseRulesetJson
    "{\"nftables\":[{\"metainfo\":{\"version\":\"1.0\"}},\
     {\"table\":{\"family\":\"inet\",\"name\":\"fw\"}},\
     {\"chain\":{\"family\":\"inet\",\"table\":\"fw\",\"name\":\"input\",\"hook\":\"input\"}},\
     {\"chain\":{\"family\":\"inet\",\"table\":\"fw\",\"name\":\"output\",\"hook\":\"output\"}},\
     {\"rule\":{\"family\":\"inet\",\"table\":\"fw\",\"chain\":\"input\",\"handle\":5}}]}"
  results := results.push (← check "nft parse tables/chains/rules"
    (rs.tables.size == 1 && rs.chains.size == 2 && rs.rules.size == 1
      && (rs.chains.getD 0 default).hook == "input"))
  -- wg dump
  let devs := Proto.WireGuard.parseWgDump
    "wg0\t(priv)\tPUB=\t51820\toff\nwg0\tPEER=\t(none)\t1.2.3.4:51820\t10.0.0.0/24\t1700000000\t10\t20\t0\n"
  results := results.push (← check "wg dump parse"
    (devs.size == 1 && (devs.getD 0 default).peers.size == 1))
  -- iw dev/scan
  results := results.push (← check "iw dev parse"
    ((Proto.Wifi.parseIwDev "phy#0\n\tInterface wlan0\n\t\ttype managed\n").size == 1))
  results := results.push (← check "iw scan parse"
    ((Proto.Wifi.parseIwScan "BSS 00:11:22:33:44:55(on wlan0)\n\tSSID: X\n").size == 1))
  -- CAN codec
  let f : Proto.Can.Frame := ⟨0x7DF, false, false, ⟨#[2, 1, 0]⟩⟩
  results := results.push (← check "can encode/decode"
    (Proto.Can.decode (Proto.Can.encode f) == some f))
  results := results.push (← check "candump parse"
    ((Proto.Can.parseCandump "vcan0  123#R").map (·.2.rtr) == some true))
  -- Bluetooth 解析
  results := results.push (← check "bt mac/uuid"
    ((Proto.Bluetooth.parseMac "00:11:22:33:44:55").isSome
      && Proto.Bluetooth.expandUuid "1101"
        == some "00001101-0000-1000-8000-00805f9b34fb"))
  results := results.push (← check "bt devices parse"
    ((Proto.Bluetooth.parseBluetoothctlDevices
      "Device AA:BB:CC:DD:EE:FF My Phone\n").size == 1))
  -- 環境探測（印出實測，不斷言可用性）
  let nftErr ← Proto.Nft.probe
  IO.println s!"PROBE nftables NFNL errno={nftErr} (0=可用)"
  let wgId ← Proto.WireGuard.familyId
  IO.println s!"PROBE wireguard genl family={wgId} (>0=id, <0=-errno)"
  let wifiId ← Proto.Wifi.familyId
  IO.println s!"PROBE nl80211 genl family={wifiId} (>0=id, <0=-errno)"
  let canErr ← Proto.Can.probe
  IO.println s!"PROBE SocketCAN errno={canErr} (0=可用, 97=EAFNOSUPPORT)"
  let hciErr ← Proto.Bluetooth.probeHci
  IO.println s!"PROBE Bluetooth HCI errno={hciErr} (0=可用, 97=EAFNOSUPPORT)"
  match ← Proto.Bluetooth.bluezNames with
  | .ok names => IO.println s!"PROBE BlueZ dbus names={names}"
  | .error e => IO.println s!"PROBE BlueZ dbus 不可用：{e}"
  let passed := (results.filter id).size
  IO.println s!"{passed}/{results.size} passed"
  return if passed == results.size then 0 else 1
