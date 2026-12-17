import Proc.Parse

/-!
# Proc.NetDev — /proc/net/dev 解析

每介面一行：`iface: rxBytes rxPackets rxErrs rxDrop … txBytes txPackets
txErrs txDrop …`（receive 8 欄 + transmit 8 欄）。
-/

namespace Proc

/-- 單一網路介面統計。 -/
structure IfaceStats where
  name : String
  rxBytes : Nat
  rxPackets : Nat
  rxErrs : Nat
  rxDrop : Nat
  txBytes : Nat
  txPackets : Nat
  txErrs : Nat
  txDrop : Nat
deriving Repr, Inhabited

/-- 解析 /proc/net/dev 內容（跳過兩行表頭；格式不合的行略過）。
    一行介面都沒有時 error。 -/
def parseNetDev (content : String) : Except String (Array IfaceStats) := do
  let mut result : Array IfaceStats := #[]
  for line in lines content do
    if let some (name, value) := keyValue line then
      if let some ns := parseNatList (fields value) then
        if ns.length ≥ 16 then
          let nth (i : Nat) : Nat := ns.getD i 0
          result := result.push
            { name, rxBytes := nth 0, rxPackets := nth 1, rxErrs := nth 2,
              rxDrop := nth 3, txBytes := nth 8, txPackets := nth 9,
              txErrs := nth 10, txDrop := nth 11 }
  if result.isEmpty then .error "無介面資料行" else .ok result

/-- 讀取並解析 /proc/net/dev。 -/
def readNetDev : IO (Array IfaceStats) := readParsed "/proc/net/dev" parseNetDev

end Proc
