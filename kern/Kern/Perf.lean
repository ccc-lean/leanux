/-!
# Kern.Perf — perf_event 計數 / fanotify / audit 探測（leanux v1.3）

薄 C shim（`kern/c/leanux_perf_shim.c`）只做 syscall，解析/格式化在 Lean。

誠實標示（2026-12-17 VM 實測）：
- `perf_event_paranoid = 4` 且 sandbox seccomp 作用中，perf_event_open
  連 self 計數都回 EPERM；有 CAP_PERFMON 仍被擋。API 因此把
  「探測結果」當一級回傳值：`probe` 回 `Except String Unit`，
  量測函數在被擋時回錯誤訊息而非假數字。
- fanotify_init 回 EPERM（需 CAP_SYS_ADMIN，VM 未給）。
- audit netlink 可綁定並查詢（唯讀探測）。
- 在一般 Linux（paranoid ≤ 2 或有 CAP_PERFMON 且無 seccomp 擋）
  `measure` / `measureCmd` 應直接可用，實機驗證步驟見 README-perf.md。
-/

namespace Kern.Perf

@[extern "leanux_perf_open"]
private opaque perfOpenFFI (type : UInt32) (config : UInt64)
    (pid : Int64) (inherit : UInt8) : Int64

@[extern "leanux_perf_ctl"]
private opaque perfCtlFFI (fd : Int64) (cmd : UInt32) : Int64

@[extern "leanux_perf_read"]
private opaque perfReadFFI (fd : Int64) : Int64

@[extern "leanux_perf_close"]
private opaque perfCloseFFI (fd : Int64) : Int64

@[extern "leanux_perf_measure_cmd"]
private opaque measureCmdFFI (argv : @& String) : String

@[extern "leanux_perf_fanotify_init"]
private opaque fanotifyInitFFI (u : Unit) : Int64

@[extern "leanux_perf_fanotify_mark"]
private opaque fanotifyMarkFFI (fd : Int64) (path : @& String)
    (mask : UInt64) : Int64

@[extern "leanux_perf_fanotify_read"]
private opaque fanotifyReadFFI (fd : Int64) (timeoutMs : UInt32) : String

@[extern "leanux_perf_audit_probe"]
private opaque auditProbeFFI (u : Unit) : String

/-- errno → 說明（常見者；其餘回數字）。 -/
def errnoStr (e : Int) : String :=
  match e with
  | 1 => "EPERM (Operation not permitted)"
  | 2 => "ENOENT (No such file or directory)"
  | 13 => "EACCES/EPERM (Permission denied)"
  | 22 => "EINVAL (Invalid argument)"
  | 38 => "ENOSYS (Function not implemented)"
  | _ => s!"errno {e}"

/-- 硬體計數事件（PERF_COUNT_HW_*）。 -/
inductive HwEvent where
  | cycles | instructions | cacheReferences | cacheMisses
  | branchInstructions | branchMisses | busCycles
  deriving Repr, DecidableEq

def HwEvent.config : HwEvent → UInt64
  | .cycles => 0 | .instructions => 1 | .cacheReferences => 2
  | .cacheMisses => 3 | .branchInstructions => 4 | .branchMisses => 5
  | .busCycles => 6

def HwEvent.name : HwEvent → String
  | .cycles => "cycles" | .instructions => "instructions"
  | .cacheReferences => "cache-references" | .cacheMisses => "cache-misses"
  | .branchInstructions => "branch-instructions"
  | .branchMisses => "branch-misses" | .busCycles => "bus-cycles"

/-- 軟體計數事件（PERF_COUNT_SW_*）。 -/
inductive SwEvent where
  | cpuClock | taskClock | pageFaults | contextSwitches | cpuMigrations
  deriving Repr, DecidableEq

def SwEvent.config : SwEvent → UInt64
  | .cpuClock => 0 | .taskClock => 1 | .pageFaults => 2
  | .contextSwitches => 3 | .cpuMigrations => 4

/-- 一個已開啟的計數器（fd 由 shim 管理，`close` 釋放）。 -/
structure Counter where
  fd : Int64
  label : String
  deriving Repr

/-- 開啟硬體計數器。pid=0 為 self，>0 為指定行程（需權限）。
    被 paranoid/seccomp 擋時回 `Except.error` 含 errno 說明。 -/
def openHw (ev : HwEvent) (pid : Int := 0) (inherit : Bool := false) :
    Except String Counter :=
  let fd := perfOpenFFI 0 ev.config pid.toInt64 (if inherit then 1 else 0)
  if fd < 0 then .error s!"perf_event_open {ev.name}: {errnoStr (-fd).toInt}"
  else .ok ⟨fd, ev.name⟩

def openSw (ev : SwEvent) (pid : Int := 0) : Except String Counter :=
  let fd := perfOpenFFI 1 ev.config pid.toInt64 0
  if fd < 0 then .error s!"perf_event_open sw: {errnoStr (-fd).toInt}"
  else .ok ⟨fd, "sw"⟩

def Counter.enable (c : Counter) : IO Unit := do
  let _ := perfCtlFFI c.fd 0

def Counter.disable (c : Counter) : IO Unit := do
  let _ := perfCtlFFI c.fd 1

def Counter.reset (c : Counter) : IO Unit := do
  let _ := perfCtlFFI c.fd 2

/-- 讀目前計數值（負值轉錯誤）。 -/
def Counter.read (c : Counter) : Except String Nat :=
  let v := perfReadFFI c.fd
  if v < 0 then .error s!"read {c.label}: {errnoStr (-v).toInt}"
  else .ok v.toNatClampNeg

def Counter.close (c : Counter) : IO Unit := do
  let _ := perfCloseFFI c.fd

/-- 探測 perf_event 是否可用（開 cycles 計數器後立刻關閉）。 -/
def probe : Except String Unit :=
  match openHw .cycles with
  | .ok c => let _ := perfCloseFFI c.fd; .ok ()
  | .error e => .error e

/-- 讀 /proc/sys/kernel/perf_event_paranoid（讀不到回 none）。 -/
def paranoid : IO (Option Int) := do
  try
    let s ← IO.FS.readFile "/proc/sys/kernel/perf_event_paranoid"
    return s.trimAscii.toString.toInt?
  catch _ => return none

/-- 三個核心計數的量測結果。 -/
structure Counts where
  cycles : Nat
  instructions : Nat
  cacheMisses : Nat
  deriving Repr

/-- IPC（instructions per cycle），以千分之一為單位避免浮點。 -/
def Counts.ipcPermille (c : Counts) : Nat :=
  if c.cycles = 0 then 0 else c.instructions * 1000 / c.cycles

/-- 數字加千分位逗號（純函數）。 -/
def formatCount (n : Nat) : String :=
  let chars := (toString n).toList
  let len := chars.length
  if len ≤ 3 then toString n
  else
    let head := chars.take (len % 3)
    let rest := chars.drop (len % 3)
    let groups := (List.range (rest.length / 3)).map fun i =>
      String.ofList ((rest.drop (i * 3)).take 3)
    (if head.isEmpty then groups
     else String.ofList head :: groups) |> String.intercalate ","

theorem formatCount_sample : formatCount 1234567 = "1,234,567" := by
  native_decide

theorem formatCount_small_sample : formatCount 42 = "42" := by
  native_decide

def Counts.format (c : Counts) : String :=
  s!"cycles={formatCount c.cycles} instructions={formatCount c.instructions} " ++
  s!"cache-misses={formatCount c.cacheMisses} ipc={c.ipcPermille / 1000}.{c.ipcPermille % 1000}"

/-- 量測一段 IO 的 self 計數。perf 被擋時回 error（不給假數字）。 -/
def measure (act : IO α) : IO (Except String (Counts × α)) := do
  match openHw .cycles, openHw .instructions, openHw .cacheMisses with
  | .ok c1, .ok c2, .ok c3 =>
    c1.enable; c2.enable; c3.enable
    let a ← act
    c1.disable; c2.disable; c3.disable
    let r := match c1.read, c2.read, c3.read with
      | .ok x, .ok y, .ok z => .ok (⟨x, y, z⟩, a)
      | .error e, _, _ => .error e
      | _, .error e, _ => .error e
      | _, _, .error e => .error e
    c1.close; c2.close; c3.close
    return r
  | .error e, _, _ => return .error e
  | _, .error e, _ => return .error e
  | _, _, .error e => return .error e

/-- 量測外部命令（fork + inherit 計數，見 shim 說明）。
    回 (Counts, exitCode) 或 error。 -/
def measureCmd (argv : List String) : IO (Except String (Counts × Int)) := do
  let out := measureCmdFFI (String.intercalate "\x1f" argv)
  if out.startsWith "ERR " then
    return .error s!"measureCmd: {(out.drop 4).toString}"
  match out.splitOn " " |>.map String.toNat? with
  | [some c, some i, some m, some code] =>
    return .ok (⟨c, i, m⟩, code)
  | _ => return .error s!"measureCmd: 無法解析 shim 回傳 {out}"

/-! ## fanotify -/

/-- fanotify 事件遮罩常用值。 -/
def FAN_ACCESS : UInt64 := 0x1
def FAN_MODIFY : UInt64 := 0x2
def FAN_CLOSE_WRITE : UInt64 := 0x8
def FAN_OPEN : UInt64 := 0x20
def FAN_ONDIR : UInt64 := 0x40000000

structure Fanotify where
  fd : Int64
  deriving Repr

/-- 初始化 fanotify（需 CAP_SYS_ADMIN；VM 實測 EPERM）。 -/
def fanotifyInit : Except String Fanotify :=
  let fd := fanotifyInitFFI ()
  if fd < 0 then .error s!"fanotify_init: {errnoStr (-fd).toInt}"
  else .ok ⟨fd⟩

def Fanotify.mark (f : Fanotify) (path : String) (mask : UInt64) :
    Except String Unit :=
  let r := fanotifyMarkFFI f.fd path mask
  if r < 0 then .error s!"fanotify_mark {path}: {errnoStr (-r).toInt}"
  else .ok ()

structure FanEvent where
  mask : Nat
  pid : Int
  deriving Repr

/-- 等 timeoutMs 讀事件；逾時回空清單。 -/
def Fanotify.readEvents (f : Fanotify) (timeoutMs : Nat) :
    IO (Except String (List FanEvent)) := do
  let out := fanotifyReadFFI f.fd timeoutMs.toUInt32
  if out.startsWith "ERR " then return .error s!"fanotify_read: {(out.drop 4).toString}"
  let evs := out.splitOn "\n" |>.filterMap fun line =>
    match line.splitOn " " with
    | [m, p] => do pure ⟨← m.toNat?, ← p.toInt?⟩
    | _ => none
  return .ok evs

def Fanotify.close (f : Fanotify) : IO Unit := do
  let _ := perfCloseFFI f.fd

/-! ## audit -/

/-- audit netlink 唯讀探測：回 "OK enabled=.. pid=.." 或 error 說明。 -/
def auditProbe : Except String String :=
  let out := auditProbeFFI ()
  if out.startsWith "ERR " then .error s!"audit: {(out.drop 4).toString}"
  else .ok out

end Kern.Perf
