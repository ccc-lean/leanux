import Proc.Parse

/-!
# Proc.System — /proc/uptime、loadavg、version、cpuinfo
-/

namespace Proc

/-- /proc/uptime：系統運行秒數與 idle 秒數（多核加總）。 -/
structure Uptime where
  upSeconds : Float
  idleSeconds : Float
deriving Repr, Inhabited

def parseUptime (content : String) : Except String Uptime :=
  match fields content with
  | [a, b] =>
      match parseDecimal? a, parseDecimal? b with
      | some up, some idle => .ok { upSeconds := up, idleSeconds := idle }
      | _, _ => .error "uptime 數字解析失敗"
  | _ => .error "uptime 格式不合（應為兩個數字）"

def readUptime : IO Uptime := readParsed "/proc/uptime" parseUptime

/-- /proc/loadavg：1/5/15 分鐘平均負載 + runnable/total 執行緒 + 最近 pid。 -/
structure LoadAvg where
  one : Float
  five : Float
  fifteen : Float
  running : Nat
  total : Nat
  lastPid : Nat
deriving Repr, Inhabited

def parseLoadAvg (content : String) : Except String LoadAvg := do
  match fields content with
  | [a, b, c, rt, lp] =>
      let one ← (parseDecimal? a).elim (.error "loadavg 1min 解析失敗") .ok
      let five ← (parseDecimal? b).elim (.error "loadavg 5min 解析失敗") .ok
      let fifteen ← (parseDecimal? c).elim (.error "loadavg 15min 解析失敗") .ok
      let (running, total) ← match rt.splitOn "/" with
        | [r, t] =>
            match parseNat? r, parseNat? t with
            | some r, some t => .ok (r, t)
            | _, _ => .error "loadavg running/total 解析失敗"
        | _ => .error "loadavg running/total 格式不合"
      let lastPid ← (parseNat? lp).elim (.error "loadavg lastPid 解析失敗") .ok
      return { one, five, fifteen, running, total, lastPid }
  | _ => .error "loadavg 格式不合（應為五個欄位）"

def readLoadAvg : IO LoadAvg := readParsed "/proc/loadavg" parseLoadAvg

/-- /proc/version 全文（trim 後）。 -/
def readVersion : IO String := do
  let content ← IO.FS.readFile "/proc/version"
  return trimWs content

/-- /proc/cpuinfo 摘要。 -/
structure CpuInfo where
  modelName : String
  cores : Nat
deriving Repr, Inhabited

/-- 解析 /proc/cpuinfo：model name 取第一個，cores 數 processor 行。
    非 x86（如 ARM）可能無 model name，此時為空字串。 -/
def parseCpuInfo (content : String) : CpuInfo := Id.run do
  let mut modelName := ""
  let mut cores := 0
  for line in lines content do
    if let some (key, value) := keyValue line then
      if key == "model name" && modelName.isEmpty then modelName := value
      else if key == "processor" then cores := cores + 1
  return { modelName, cores }

def readCpuInfo : IO CpuInfo := do
  let content ← IO.FS.readFile "/proc/cpuinfo"
  return parseCpuInfo content

/-- 系統摘要（一次讀齊）。 -/
structure SystemInfo where
  uptime : Uptime
  loadAvg : LoadAvg
  version : String
  cpuInfo : CpuInfo
deriving Repr, Inhabited

def readSystemInfo : IO SystemInfo := do
  return { uptime := ← readUptime, loadAvg := ← readLoadAvg,
           version := ← readVersion, cpuInfo := ← readCpuInfo }

end Proc
