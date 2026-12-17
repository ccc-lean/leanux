import Proc.Parse

/-!
# Svc.Cgroup — cgroup v2 讀取（leanux v0.3）

- 純 Lean 解析：cpu.max（"MAX PERIOD" 或 "max PERIOD"）、
  memory.max/current（bytes 或 "max"）、cpu.stat（key value 行）、
  cgroup.controllers（空白分隔清單）、/proc/self/cgroup（"0::/path"）。
- IO 讀取：本 process 所屬 cgroup 路徑、該 cgroup 與根 cgroup 的
  限制/用量。檔案不存在回 `none`（例如根 cgroup 無 memory.max，
  VM 實測本 process 就在根 cgroup `/`），不假裝有值。
- 只讀不寫：寫入限制需權限且影響全系統，不在 v0.3 範圍。
-/

namespace Svc

/-- cgroup 限制值：`max` 表示無限制。 -/
inductive CgroupLimit where
  | max
  | bytes (n : Nat)
deriving Repr, DecidableEq, Inhabited

/-- 解析 memory.max / memory.current 內容。 -/
def parseMemoryLimit (text : String) : Except String CgroupLimit :=
  let t := Proc.trimWs text
  if t == "max" then .ok .max
  else match t.toNat? with
    | some n => .ok (.bytes n)
    | none => .error s!"無法解析 memory 限制：{t}"

/-- cpu.max：quota（µs/period 或 max）與 period（µs）。 -/
structure CpuMax where
  quotaUsec : Option Nat  -- none = max（無限制）
  periodUsec : Nat
deriving Repr, DecidableEq, Inhabited

def parseCpuMax (text : String) : Except String CpuMax :=
  match (Proc.trimWs text).splitOn " " |>.filter (fun s => !s.isEmpty) with
  | [q, p] =>
    match p.toNat? with
    | none => .error s!"cpu.max period 非數字：{p}"
    | some period =>
      if q == "max" then .ok ⟨none, period⟩
      else match q.toNat? with
        | some quota => .ok ⟨some quota, period⟩
        | none => .error s!"cpu.max quota 非數字/max：{q}"
  | _ => .error s!"cpu.max 格式應為 '<quota|max> <period>'：{Proc.trimWs text}"

/-- cpu.stat：key value 行集合。 -/
structure CpuStat where
  usageUsec : Nat
  userUsec : Nat
  systemUsec : Nat
  fields : List (String × Nat)
deriving Repr, Inhabited

def parseCpuStat (text : String) : Except String CpuStat := do
  let mut fields : List (String × Nat) := []
  for line in text.splitOn "\n" do
    let parts := (Proc.trimWs line).splitOn " " |>.filter (fun s => !s.isEmpty)
    match parts with
    | [k, v] =>
      match v.toNat? with
      | some n => fields := fields ++ [(k, n)]
      | none => throw s!"cpu.stat 值非數字：{line}"
    | [] => continue
    | _ => throw s!"cpu.stat 行格式錯誤：{line}"
  let get k := (fields.find? (·.1 == k)).map (·.2) |>.getD 0
  return ⟨get "usage_usec", get "user_usec", get "system_usec", fields⟩

/-- 解析 /proc/<pid>/cgroup 內容，回 cgroup v2 路徑（"0::/path" 的 /path）。
    cgroup v1 多行格式回 error（leanux 只支援 v2 unified）。 -/
def parseProcCgroup (text : String) : Except String String := do
  let lines := text.splitOn "\n" |>.filter (fun l => !(Proc.trimWs l).isEmpty)
  for line in lines do
    if line.startsWith "0::" then
      return String.ofList (line.toList.drop 3)
  throw "找不到 cgroup v2 路徑（0:: 行）；可能為 cgroup v1 系統"

/-- cgroup v2 掛載根。 -/
def cgroupRoot : System.FilePath := "/sys/fs/cgroup"

private def readFile? (path : System.FilePath) : IO (Option String) := do
  try
    return some (← IO.FS.readFile path)
  catch _ =>
    return none

/-- 本 process 所屬 cgroup 路徑（相對 cgroupRoot，如 "/" 或 "/user.slice/..."）。 -/
def selfCgroupPath : IO (Except String String) := do
  match ← readFile? "/proc/self/cgroup" with
  | none => return .error "無法讀 /proc/self/cgroup"
  | some text => return parseProcCgroup text

/-- 一個 cgroup 目錄的快照；缺檔欄位為 none。 -/
structure CgroupInfo where
  path : String
  controllers : List String
  cpuMax : Option CpuMax
  cpuStat : Option CpuStat
  memoryMax : Option CgroupLimit
  memoryCurrent : Option Nat
deriving Repr, Inhabited

/-- 讀取指定 cgroup 路徑（相對 cgroupRoot）的資訊。 -/
def readCgroup (relPath : String) : IO CgroupInfo := do
  let dir := if relPath == "/" then cgroupRoot
             else cgroupRoot / (String.ofList (relPath.toList.dropWhile (· == '/')))
  let controllers := match ← readFile? (dir / "cgroup.controllers") with
    | some t => (Proc.trimWs t).splitOn " " |>.filter (fun s => !s.isEmpty)
    | none => []
  let cpuMax := (← readFile? (dir / "cpu.max")).bind
    (fun t => (parseCpuMax t).toOption)
  let cpuStat := (← readFile? (dir / "cpu.stat")).bind
    (fun t => (parseCpuStat t).toOption)
  let memoryMax := (← readFile? (dir / "memory.max")).bind
    (fun t => (parseMemoryLimit t).toOption)
  let memoryCurrent := (← readFile? (dir / "memory.current")).bind
    (fun t => (Proc.trimWs t).toNat?)
  return ⟨relPath, controllers, cpuMax, cpuStat, memoryMax, memoryCurrent⟩

/-- 本 process 所屬 cgroup 的資訊。 -/
def readSelfCgroup : IO (Except String CgroupInfo) := do
  match ← selfCgroupPath with
  | .error e => return .error e
  | .ok p => return .ok (← readCgroup p)

end Svc
