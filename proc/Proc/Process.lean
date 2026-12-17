import Proc.Parse

/-!
# Proc.Process — /proc/<pid>/ 解析與列舉

- stat：comm 以括號包住且可含空白/括號，解析以「第一個 '(' 與
  最後一個 ')'」切分（proc(5) 建議作法）。
- status：Name/State/Uid/VmRSS 等 key: value 行。
- cmdline：argv 以 '\0' 分隔，結尾亦有 '\0'；kernel thread 為空。
-/

namespace Proc

/-- /proc/<pid>/stat 解析結果（取常用欄位；時間單位 tick）。 -/
structure ProcStat where
  pid : Nat
  comm : String
  state : Char
  ppid : Nat
  utime : Nat
  stime : Nat
  numThreads : Nat
  starttime : Nat
  vsize : Nat
  /-- RSS 頁數（可為負，見 proc(5)）。 -/
  rssPages : Int
deriving Repr, Inhabited

/-- 解析 /proc/<pid>/stat 內容。
    comm 後欄位序（proc(5) field 3 起）：state ppid pgrp session tty_nr
    tpgid flags minflt cminflt majflt cmajflt utime stime cutime cstime
    priority nice num_threads itrealvalue starttime vsize rss … -/
def parseProcStat (content : String) : Except String ProcStat := do
  let chars := content.toList
  let openIdx ← (chars.findIdx? (· == '(')).elim (.error "stat 缺 '('") .ok
  let revIdx ← (chars.reverse.findIdx? (· == ')')).elim
    (.error "stat 缺 ')'" : Except String Nat) .ok
  let closeIdx := chars.length - 1 - revIdx
  if closeIdx ≤ openIdx then .error "stat 括號位置不合理"
  let pidStr := String.ofList (chars.take openIdx) |> trimWs
  let pid ← (parseNat? pidStr).elim (.error s!"pid 解析失敗：{pidStr}") .ok
  let comm := String.ofList ((chars.drop (openIdx + 1)).take (closeIdx - openIdx - 1))
  let rest := fields (String.ofList (chars.drop (closeIdx + 1)))
  let natAt (i : Nat) : Except String Nat :=
    ((rest[i]?).bind parseNat?).elim (.error s!"stat 第 {i} 欄位缺失/非數字") .ok
  let stateStr ← (rest[0]?).elim (.error "stat 缺 state") .ok
  let state ← (stateStr.toList.head?).elim (.error "stat state 為空") .ok
  return { pid, comm, state,
           ppid := ← natAt 1, utime := ← natAt 11, stime := ← natAt 12,
           numThreads := ← natAt 17, starttime := ← natAt 19,
           vsize := ← natAt 20,
           rssPages := ((rest[21]?).bind parseInt?).getD 0 }

/-- /proc/<pid>/status 取常用欄位。 -/
structure ProcStatus where
  name : String
  state : String
  uid : Nat
  /-- VmRSS bytes；kernel thread 無此欄位時為 none。 -/
  vmRssBytes : Option Nat
deriving Repr, Inhabited

/-- 解析 /proc/<pid>/status 內容。 -/
def parseProcStatus (content : String) : ProcStatus := Id.run do
  let mut name := ""
  let mut state := ""
  let mut uid := 0
  let mut vmRss : Option Nat := none
  for line in lines content do
    if let some (key, value) := keyValue line then
      match key with
      | "Name" => name := value
      | "State" => state := value
      | "Uid" => uid := ((fields value).head?.bind parseNat?).getD 0
      | "VmRSS" =>
          vmRss := ((fields value).head?.bind parseNat?).map (· * 1024)
      | _ => pure ()
  return { name, state, uid, vmRssBytes := vmRss }

/-- 解析 /proc/<pid>/cmdline（'\0' 分隔的 argv；空字串回空陣列）。 -/
def parseCmdline (content : String) : Array String :=
  (content.splitOn "\x00").filter (· != "") |>.toArray

/-- 彙整的 process 資訊（stat + status + cmdline）。 -/
structure ProcessInfo where
  pid : Nat
  comm : String
  state : Char
  ppid : Nat
  uid : Nat
  utime : Nat
  stime : Nat
  numThreads : Nat
  vmRssBytes : Option Nat
  cmdline : Array String
deriving Repr, Inhabited

namespace ProcessInfo

/-- 顯示用命令列：cmdline 以空白連接；空（kernel thread）則 [comm]。 -/
def command (p : ProcessInfo) : String :=
  if p.cmdline.isEmpty then s!"[{p.comm}]"
  else String.intercalate " " p.cmdline.toList

end ProcessInfo

/-- 列舉 /proc 下所有 pid（數字目錄名），升冪排序。 -/
def listPids : IO (Array Nat) := do
  let entries ← ("/proc" : System.FilePath).readDir
  let pids := entries.filterMap (fun e => parseNat? e.fileName)
  return pids.qsort (· < ·)

/-- 讀取單一 process；不存在或讀取途中消失回 none。 -/
def readProcess (pid : Nat) : IO (Option ProcessInfo) := do
  try
    let statContent ← IO.FS.readFile s!"/proc/{pid}/stat"
    let stat ← match parseProcStat statContent with
      | .ok s => pure s
      | .error _ => return none
    let statusContent ← IO.FS.readFile s!"/proc/{pid}/status"
    let status := parseProcStatus statusContent
    let cmdlineContent ← IO.FS.readFile s!"/proc/{pid}/cmdline"
    return some { pid := stat.pid, comm := stat.comm, state := stat.state,
                  ppid := stat.ppid, uid := status.uid,
                  utime := stat.utime, stime := stat.stime,
                  numThreads := stat.numThreads,
                  vmRssBytes := status.vmRssBytes,
                  cmdline := parseCmdline cmdlineContent }
  catch _ =>
    return none

/-- 讀取全部 process（讀取途中消失者自動略過）。 -/
def readAllProcesses : IO (Array ProcessInfo) := do
  let pids ← listPids
  let mut result : Array ProcessInfo := #[]
  for pid in pids do
    if let some p ← readProcess pid then
      result := result.push p
  return result

end Proc
