import Proc.Parse

/-!
# Proc.Stat — /proc/stat 解析

cpu 行欄位（單位 USER_HZ tick，通常 100/s）：
user nice system idle iowait irq softirq steal guest guest_nice。
另取 ctxt（context switch 總數）、btime（開機 epoch 秒）、
processes（fork 總數）、procs_running / procs_blocked。
-/

namespace Proc

/-- 一組 CPU 時間（tick）。 -/
structure CpuTimes where
  user : Nat
  nice : Nat
  system : Nat
  idle : Nat
  iowait : Nat
  irq : Nat
  softirq : Nat
  steal : Nat
  guest : Nat := 0
  guestNice : Nat := 0
deriving Repr, Inhabited

namespace CpuTimes

/-- 總 tick（guest 已含在 user、guestNice 已含在 nice，不重複計）。 -/
def total (c : CpuTimes) : Nat :=
  c.user + c.nice + c.system + c.idle + c.iowait + c.irq + c.softirq + c.steal

/-- 忙碌 tick（total - idle - iowait）。 -/
def busy (c : CpuTimes) : Nat := c.total - c.idle - c.iowait

/-- 兩次取樣間的 CPU 使用率 0.0–1.0（無進展時回 0）。 -/
def usageBetween (before after : CpuTimes) : Float :=
  let dt := after.total - before.total
  if dt == 0 then 0.0
  else (after.busy - before.busy).toFloat / dt.toFloat

end CpuTimes

/-- /proc/stat 解析結果。 -/
structure Stat where
  total : CpuTimes
  perCpu : Array CpuTimes
  ctxt : Nat
  btime : Nat
  processes : Nat
  procsRunning : Nat
  procsBlocked : Nat
deriving Repr, Inhabited

private def cpuTimesOf (ns : List Nat) : Except String CpuTimes :=
  match ns with
  | u :: n :: s :: i :: io :: irq :: soft :: steal :: rest =>
      .ok { user := u, nice := n, system := s, idle := i, iowait := io,
            irq := irq, softirq := soft, steal := steal,
            guest := rest.getD 0 0, guestNice := rest.getD 1 0 }
  | _ => .error s!"cpu 行欄位不足（{ns.length} 個，至少需 8）"

private def isCpuN (name : String) : Bool :=
  name.startsWith "cpu" && name.length > 3 && (name.drop 3).toString.all Char.isDigit

/-- 解析 /proc/stat 內容。缺 cpu 總行則 error；其他欄位缺省為 0。 -/
def parseStat (content : String) : Except String Stat := do
  let mut total : Option CpuTimes := none
  let mut perCpu : Array CpuTimes := #[]
  let mut ctxt := 0
  let mut btime := 0
  let mut processes := 0
  let mut procsRunning := 0
  let mut procsBlocked := 0
  for line in lines content do
    match fields line with
    | [] => pure ()
    | name :: rest =>
      if name == "cpu" || isCpuN name then
        let ns ← (parseNatList rest).elim
          (.error s!"{name} 行有非數字欄位") .ok
        let ct ← cpuTimesOf ns
        if name == "cpu" then total := some ct else perCpu := perCpu.push ct
      else if name == "ctxt" then ctxt := (rest.head?.bind parseNat?).getD 0
      else if name == "btime" then btime := (rest.head?.bind parseNat?).getD 0
      else if name == "processes" then processes := (rest.head?.bind parseNat?).getD 0
      else if name == "procs_running" then procsRunning := (rest.head?.bind parseNat?).getD 0
      else if name == "procs_blocked" then procsBlocked := (rest.head?.bind parseNat?).getD 0
      else pure ()
  match total with
  | none => .error "缺 cpu 總行"
  | some t => .ok { total := t, perCpu, ctxt, btime, processes, procsRunning, procsBlocked }

/-- 讀取並解析 /proc/stat。 -/
def readStat : IO Stat := readParsed "/proc/stat" parseStat

end Proc
