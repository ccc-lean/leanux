/-! # Proto.Wifi — nl80211 探測與 iw 輸出解析子集（leanux v1.4）

    實測（2026-12-17 VM）：無無線裝置（`iw dev` 空輸出 exit 0，
    /sys/class/net 只有 lo/host0）。本模組：
    - `familyId`：genetlink "nl80211" family 解析探測；
    - `parseIwDev`：`iw dev` 輸出解析（phy/介面/type/channel）；
    - `parseIwScan`：`iw dev <if> scan` 輸出子集（BSS/SSID/signal/freq）。 -/
namespace Proto.Wifi

/-- genetlink family 解析：>0 family id，<0 為 -errno。 -/
@[extern "leanux_proto_genl_family"]
opaque genlFamily (name : @& String) : IO Int32

/-- "nl80211" family id 探測。 -/
def familyId : IO Int32 := genlFamily "nl80211"

-- nl80211 常數子集（linux/nl80211.h）
def cmdGetWiphy : Nat := 1
def cmdGetInterface : Nat := 5
def cmdTriggerScan : Nat := 33
def cmdNewScanResults : Nat := 34
namespace Attr
def wiphy : Nat := 1
def wiphyName : Nat := 2
def ifindex : Nat := 3
def ifname : Nat := 4
def iftype : Nat := 5
def mac : Nat := 6
def ssid : Nat := 52
end Attr

structure Interface where
  phy : String
  name : String
  iftype : String := ""
  channel : Nat := 0
deriving Repr, Inhabited, DecidableEq

structure Bss where
  mac : String
  ssid : String := ""
  freq : Nat := 0
  signalDbm : Int := 0
deriving Repr, Inhabited, DecidableEq

private def trimWs (s : String) : String :=
  String.ofList ((s.toList.dropWhile Char.isWhitespace).reverse
    |>.dropWhile Char.isWhitespace |>.reverse)

/-- 解析 `iw dev`：phy#N / Interface name / type / channel。 -/
def parseIwDev (s : String) : Array Interface := Id.run do
  let mut out : Array Interface := #[]
  let mut phy := ""
  for raw in s.splitOn "\n" do
    let line := trimWs raw
    if line.startsWith "phy#" then
      phy := line
    else if line.startsWith "Interface " then
      out := out.push ⟨phy, trimWs ((line.drop 10).toString), "", 0⟩
    else if line.startsWith "type " then
      out := out.mapIdx fun i it =>
        if i == out.size - 1 then { it with iftype := trimWs ((line.drop 5).toString) }
        else it
    else if line.startsWith "channel " then
      let n := (((line.drop 8).toString).splitOn " ").getD 0 ""
      out := out.mapIdx fun i it =>
        if i == out.size - 1 then { it with channel := n.toNat?.getD 0 }
        else it
  return out

/-- 解析 `iw scan` 子集：BSS mac / freq / signal / SSID。 -/
def parseIwScan (s : String) : Array Bss := Id.run do
  let mut out : Array Bss := #[]
  for raw in s.splitOn "\n" do
    let line := trimWs raw
    if line.startsWith "BSS " then
      let mac := (((line.drop 4).toString).splitOn " ").getD 0 ""
      out := out.push ⟨mac, "", 0, 0⟩
    else if line.startsWith "freq: " then
      let n := trimWs ((line.drop 6).toString)
      out := out.mapIdx fun i b =>
        if i == out.size - 1 then { b with freq := n.toNat?.getD 0 } else b
    else if line.startsWith "signal: " then
      -- "signal: -42.00 dBm" → -42
      let tok := ((trimWs ((line.drop 8).toString)).splitOn " ").getD 0 ""
      let intPart := (tok.splitOn ".").getD 0 ""
      out := out.mapIdx fun i b =>
        if i == out.size - 1 then { b with signalDbm := intPart.toInt?.getD 0 }
        else b
    else if line.startsWith "SSID: " then
      out := out.mapIdx fun i b =>
        if i == out.size - 1 then { b with ssid := trimWs ((line.drop 6).toString) }
        else b
  return out

theorem parseIwDev_sample :
    let ifs := parseIwDev
      "phy#0\n\tInterface wlan0\n\t\tifindex 3\n\t\ttype managed\n\t\tchannel 6 (2437 MHz), width: 20 MHz\n"
    ifs.size = 1 ∧ (ifs.getD 0 default).name = "wlan0"
      ∧ (ifs.getD 0 default).iftype = "managed"
      ∧ (ifs.getD 0 default).channel = 6 := by native_decide

theorem parseIwScan_sample :
    let bss := parseIwScan
      "BSS aa:bb:cc:dd:ee:ff(on wlan0)\n\tfreq: 2437\n\tsignal: -42.00 dBm\n\tSSID: HomeNet\n"
    bss.size = 1 ∧ (bss.getD 0 default).ssid = "HomeNet"
      ∧ (bss.getD 0 default).signalDbm = -42
      ∧ (bss.getD 0 default).freq = 2437 := by native_decide

end Proto.Wifi
