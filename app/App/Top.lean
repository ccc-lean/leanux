import Proc
import Tty
import Sys

/-!
# Top — lean-top：leanux v0.4 旗艦應用（TUI 系統監控）

對照 top/htop 的最小可用版：

- 純函數渲染 `renderFrame`：CPU/Mem 進度條、CPU sparkline 歷史、
  process 表格（依 %CPU 或 %MEM 排序），全部回傳 String，可單元測試。
- CPU 使用率由兩次 `Proc.Stat` 取樣差值計算（`cpuPercent`，純函數）；
  process %CPU 同理（utime+stime 差值 / 全核 total tick 差值，
  故上限 100%，多執行緒 process 不會超過——與 top 的 per-core 基準不同，
  README 有註明）。
- IO 主迴圈 `runTop`：
  - 非 tty（管線/重導向/測試）：取樣兩次（間隔 250ms）印一幀就結束。
  - tty：alt screen + raw mode，每 `intervalMs` 刷新，`q`/Esc/Ctrl-C 離開，
    `c` 依 CPU 排序、`m` 依 MEM 排序，sparkline 保留最近 40 幀歷史。

主線接線（本檔不處理）：lakefile 加 `lean_lib App where srcDir := "app"`，
tools/Main.lean 加 `top` 子命令呼叫 `Top.runTopArgs`。
-/

namespace Top

open Proc Tty

/-- process 排序基準。 -/
inductive SortBy where
  | cpu | mem
deriving Repr, BEq, DecidableEq, Inhabited

/-- 表格一列（已計算好百分比的 process）。 -/
structure ProcRow where
  pid : Nat
  state : Char
  cpuPercent : Float
  memPercent : Float
  rssBytes : Nat
  threads : Nat
  command : String
deriving Repr, Inhabited

/-- 一幀畫面的全部資料（純資料，渲染與取樣分離）。 -/
structure Frame where
  cpuPercent : Float
  memPercent : Float
  memUsedBytes : Nat
  memTotalBytes : Nat
  load1 : Float
  load5 : Float
  load15 : Float
  uptimeSeconds : Float
  procsRunning : Nat
  procCount : Nat
  /-- CPU% 歷史（舊→新），供 sparkline。 -/
  cpuHistory : List Float
  /-- 各核使用率百分比（v0.7 per-CPU 列）。 -/
  perCpuPercents : Array Float := #[]
  rows : Array ProcRow
  sortBy : SortBy
deriving Repr, Inhabited

/-! ## CPU 使用率（純函數） -/

/-- 千分比（0–1000）：busyDelta/totalDelta，totalDelta=0 回 0，超出夾住。
    用 Nat 計算使範圍定理可證；`cpuPercent` 再轉 Float。 -/
def cpuPermille (busyDelta totalDelta : Nat) : Nat :=
  if totalDelta == 0 then 0
  else min 1000 (busyDelta * 1000 / totalDelta)

/-- 定理：cpuPermille 永遠在 0–1000（即百分比 0–100）。 -/
theorem cpuPermille_le (busyDelta totalDelta : Nat) :
    cpuPermille busyDelta totalDelta ≤ 1000 := by
  unfold cpuPermille
  split
  · exact Nat.zero_le _
  · exact Nat.min_le_left _ _

/-- 定理：無時間進展（totalDelta=0）時使用率為 0。 -/
theorem cpuPermille_zero_total (busyDelta : Nat) :
    cpuPermille busyDelta 0 = 0 := rfl

/-- 兩次 CPU 時間取樣間的使用率百分比（0.0–100.0）。 -/
def cpuPercent (before after : CpuTimes) : Float :=
  (cpuPermille (after.busy - before.busy) (after.total - before.total)).toFloat / 10.0

/-- 單一 process 的 %CPU：(utime+stime) 差值 / 全核 total tick 差值。
    prev 為 none（新 process 或第一幀）回 0。 -/
def procCpuPercent (prev : Option ProcessInfo) (curr : ProcessInfo)
    (totalDelta : Nat) : Float :=
  match prev with
  | none => 0.0
  | some p =>
    let d := (curr.utime + curr.stime) - (p.utime + p.stime)
    (cpuPermille d totalDelta).toFloat / 10.0

/-! ## 組幀（純函數） -/

/-- 由前後兩次取樣組 process 列（prev 為空陣列時 %CPU 全為 0）。 -/
def buildRows (prev curr : Array ProcessInfo) (prevStat currStat : Stat)
    (memTotalBytes : Nat) : Array ProcRow :=
  let totalDelta := currStat.total.total - prevStat.total.total
  curr.map fun p =>
    let prevP := prev.find? (·.pid == p.pid)
    let rss := p.vmRssBytes.getD 0
    { pid := p.pid, state := p.state,
      cpuPercent := procCpuPercent prevP p totalDelta,
      memPercent := if memTotalBytes == 0 then 0.0
                    else rss.toFloat * 100.0 / memTotalBytes.toFloat,
      rssBytes := rss, threads := p.numThreads, command := p.command }

/-- 依基準降冪排序（同值 pid 升冪，輸出穩定）。 -/
def sortRows (by_ : SortBy) (rows : Array ProcRow) : Array ProcRow :=
  let key : ProcRow → Float := match by_ with
    | .cpu => (·.cpuPercent)
    | .mem => (·.memPercent)
  rows.qsort fun a b =>
    if key a == key b then a.pid < b.pid else key a > key b

/-- 由兩次取樣組一幀（history 為先前 CPU% 清單，本幀會 append）。 -/
def buildFrame (prevStat currStat : Stat) (mem : Meminfo)
    (load : LoadAvg) (uptime : Uptime)
    (prevProcs currProcs : Array ProcessInfo)
    (history : List Float) (sortBy : SortBy) : Frame :=
  let cpu := cpuPercent prevStat.total currStat.total
  let perCpu := currStat.perCpu.mapIdx fun i c =>
    match prevStat.perCpu[i]? with
    | some p => cpuPercent p c
    | none => 0.0
  { cpuPercent := cpu, perCpuPercents := perCpu,
    memPercent := mem.usageRatio * 100.0,
    memUsedBytes := mem.used, memTotalBytes := mem.memTotal,
    load1 := load.one, load5 := load.five, load15 := load.fifteen,
    uptimeSeconds := uptime.upSeconds,
    procsRunning := currStat.procsRunning,
    procCount := currProcs.size,
    cpuHistory := history ++ [cpu],
    rows := sortRows sortBy (buildRows prevProcs currProcs prevStat currStat mem.memTotal),
    sortBy }

/-! ## 格式化（純函數） -/

/-- Float 一位小數（四捨五入；負數夾為 0.0，本應用數值皆非負）。 -/
def fmt1 (x : Float) : String :=
  let n := (max 0.0 x * 10.0 + 0.5).toUInt64.toNat
  s!"{n / 10}.{n % 10}"

/-- bytes 人類可讀（B/KiB/MiB/GiB，一位小數）。 -/
def fmtBytes (b : Nat) : String :=
  if b < 1024 then s!"{b}B"
  else if b < 1024 * 1024 then s!"{fmt1 (b.toFloat / 1024.0)}KiB"
  else if b < 1024 * 1024 * 1024 then s!"{fmt1 (b.toFloat / 1048576.0)}MiB"
  else s!"{fmt1 (b.toFloat / 1073741824.0)}GiB"

/-- uptime 秒數 → "3d 4h 5m" / "4h 5m" / "5m 6s"。 -/
def fmtUptime (seconds : Float) : String :=
  let s := seconds.toUInt64.toNat
  let d := s / 86400
  let h := (s % 86400) / 3600
  let m := (s % 3600) / 60
  if d > 0 then s!"{d}d {h}h {m}m"
  else if h > 0 then s!"{h}h {m}m"
  else s!"{m}m {s % 60}s"

/-- 截斷字串到 maxLen 字元（超出以 … 結尾）。 -/
def truncate (s : String) (maxLen : Nat) : String :=
  if s.length ≤ maxLen then s
  else String.ofList (s.toList.take (maxLen - 1)) ++ "…"

/-! ## 渲染（純函數） -/

/-- 渲染選項（v0.7）：color 顏色主題、width 終端寬（0=不限，表格自適應截斷）。 -/
structure RenderOptions where
  color : Bool := false
  width : Nat := 0
deriving Repr, Inhabited

/-- 使用率顏色：<50 綠、<80 黃、其餘紅。 -/
def usageColor (percent : Float) : Ansi.Color :=
  if percent < 50.0 then .green else if percent < 80.0 then .yellow else .red

/-- 渲染一幀為多行文字。預設不含 ANSI（管線共用）；opts.color 時加顏色主題；
    opts.width > 0 時每行截斷至終端寬、bar 與 COMMAND 欄自適應。
    maxRows 為 process 表格列數上限。 -/
def renderFrame (f : Frame) (maxRows : Nat := 15)
    (opts : RenderOptions := {}) : String :=
  let sortLabel := match f.sortBy with | .cpu => "%CPU" | .mem => "%MEM"
  let barW := if opts.width == 0 then 30
    else min 30 (max 10 (opts.width / 3))
  let paint (c : Ansi.Color) (t : String) : String :=
    if opts.color then Ansi.colorText c t true else t
  let header := [
    (if opts.color then Ansi.boldText else id)
      (s!"lean-top — up {fmtUptime f.uptimeSeconds}, " ++
        s!"load {fmt1 f.load1} {fmt1 f.load5} {fmt1 f.load15}, " ++
        s!"procs {f.procCount} ({f.procsRunning} running), sort {sortLabel}"),
    paint (usageColor f.cpuPercent)
      (s!"CPU {Widget.progressBar (f.cpuPercent / 100.0) barW}") ++
      "  " ++ Widget.sparkline (f.cpuHistory.drop (f.cpuHistory.length - 40)),
    paint .blue
      (s!"Mem {Widget.progressBar (f.memPercent / 100.0) barW}  " ++
        s!"{fmtBytes f.memUsedBytes} / {fmtBytes f.memTotalBytes}")
  ]
  let perCpuLines := f.perCpuPercents.mapIdx fun i p =>
    paint (usageColor p)
      (s!"CPU{i} {Widget.progressBar (p / 100.0) barW}")
  let cmdW := if opts.width == 0 then 56 else max 10 (opts.width - 48)
  let rows := (f.rows.toList.take maxRows).map fun r =>
    [toString r.pid, String.ofList [r.state], fmt1 r.cpuPercent,
     fmt1 r.memPercent, fmtBytes r.rssBytes, toString r.threads,
     truncate r.command cmdW]
  let tbl := Widget.table
    ["PID", "S", "%CPU", "%MEM", "RSS", "THR", "COMMAND"] rows
    [.right, .left, .right, .right, .right, .right, .left]
  let tbl := match tbl with
    | h :: rest => (if opts.color then Ansi.boldText h else h) :: rest
    | [] => []
  let lines := header ++ perCpuLines.toList ++ [""] ++ tbl
  let lines := if opts.width == 0 then lines
    else lines.map fun l =>
      -- 顏色模式下 ANSI 碼佔字元數，截斷以可見寬近似（寧可略短）
      if opts.color then l else truncate l opts.width
  String.intercalate "\n" lines

/-! ## 取樣與主迴圈（IO） -/

/-- 一次取樣。 -/
structure Sample where
  stat : Stat
  mem : Meminfo
  load : LoadAvg
  uptime : Uptime
  procs : Array ProcessInfo

def takeSample : IO Sample := do
  return { stat := ← readStat, mem := ← readMeminfo,
           load := ← readLoadAvg, uptime := ← readUptime,
           procs := ← readAllProcesses }

private def frameOf (prev curr : Sample) (history : List Float)
    (sortBy : SortBy) : Frame :=
  buildFrame prev.stat curr.stat curr.mem curr.load curr.uptime
    prev.procs curr.procs history sortBy

/-- 非 tty：取樣兩次印一幀（%CPU 有實際差值基準）後結束。 -/
def runOnce (sortBy : SortBy := .cpu) (maxRows : Nat := 15)
    (color : Bool := false) : IO Unit := do
  let prev ← takeSample
  IO.sleep 250
  let curr ← takeSample
  let width := (← Term.terminalSize 1).map (·.2) |>.getD 0
  IO.println (renderFrame (frameOf prev curr [] sortBy) maxRows ⟨color, width⟩)

/-- tty 主迴圈：alt screen + raw mode，q/Esc/Ctrl-C 離開，
    c/m 切換排序；iterations 為 none 時無限跑到按 q。 -/
private def runTty (intervalMs : Nat) (iterations : Option Nat)
    (sortBy : SortBy) (maxRows : Nat) (color : Bool := true) : IO Unit := do
  IO.print (Ansi.enterAltScreen ++ Ansi.hideCursor)
  try
    Term.withRawMode 0 do
      let mut prev ← takeSample
      IO.sleep 200
      let mut history : List Float := []
      let mut sort := sortBy
      let mut n : Nat := 0
      let mut quit := false
      let mut status := ""
      let mut killInput : Option String := none
      while !quit && iterations.all (n < ·) do
        let curr ← takeSample
        let frame := frameOf prev curr history sort
        history := frame.cpuHistory
        prev := curr
        n := n + 1
        -- 回到左上逐行重畫，每行清到行尾，避免殘影
        let (termRows, termCols) := (← Term.terminalSize 1).getD (0, 0)
        let rowsFit := if termRows == 0 then maxRows
          else min maxRows (termRows - 8 - frame.perCpuPercents.size)
        let body := (renderFrame frame rowsFit ⟨color, termCols⟩).splitOn "\n"
          |>.map (· ++ Ansi.clearToEndOfLine)
          |> String.intercalate "\r\n"
        let footer := match killInput with
          | some buf => s!"kill pid: {buf} (Enter confirm, Esc cancel)"
          | none => "q quit · c sort CPU · m sort MEM · k kill" ++
              (if status.isEmpty then "" else s!" · {status}")
        IO.print (Ansi.cursorHome ++ body ++ Ansi.clearToEndOfScreen ++
          "\r\n" ++ Ansi.dim ++ footer ++ Ansi.reset)
        (← IO.getStdout).flush
        if iterations.all (n < ·) then
          match killInput, ← Term.readKey 0 intervalMs.toInt32 with
          | some _, some .esc => killInput := none; status := "kill cancelled"
          | some buf, some .enter =>
            killInput := none
            match buf.toNat? with
            | some pid =>
              status := if ← Sys.Signal.killFF pid.toInt32 Sys.Signal.SIGTERM
                then s!"sent SIGTERM to {pid}" else s!"kill {pid} failed"
            | none => status := "kill: invalid pid"
          | some buf, some .backspace =>
            killInput := some (String.ofList buf.toList.dropLast)
          | some buf, some (.char c) =>
            if c.isDigit then killInput := some (buf.push c)
          | none, some (.char 'q') | none, some .esc | none, some (.ctrl 'c') =>
            quit := true
          | none, some (.char 'c') => sort := .cpu
          | none, some (.char 'm') => sort := .mem
          | none, some (.char 'k') => killInput := some ""
          | _, _ => pure ()
  finally
    IO.print (Ansi.showCursor ++ Ansi.exitAltScreen)

/-- lean-top 主入口。
    - stdin/stdout 任一非 tty：印一幀結束（iterations 忽略）。
    - tty：互動迴圈，每 intervalMs 刷新；iterations 有值時跑滿即結束。 -/
def runTop (intervalMs : Nat := 1000) (iterations : Option Nat := none)
    (sortBy : SortBy := .cpu) (maxRows : Nat := 15)
    (color : Bool := true) : IO Unit := do
  if (← Term.isTTY 0) && (← Term.isTTY 1) then
    runTty intervalMs iterations sortBy maxRows color
  else
    runOnce sortBy maxRows color

/-- 命令列參數版（供 leanux top 子命令）：
    `--interval MS`、`-n N`（幀數）、`--sort cpu|mem`、`--rows N`、
    `--no-color`、`--kill PID [--signal N]`、`--help`。
    回傳 exit code。 -/
def runTopArgs (args : List String) : IO UInt32 := do
  let mut intervalMs : Nat := 1000
  let mut iterations : Option Nat := none
  let mut sortBy : SortBy := .cpu
  let mut maxRows : Nat := 15
  let mut color : Bool := true
  let mut rest := args
  while !rest.isEmpty do
    match rest with
    | "--help" :: _ | "-h" :: _ =>
      IO.println "usage: leanux top [--interval MS] [-n N] [--sort cpu|mem] [--rows N] [--no-color] [--dashboard [PORT]]"
      IO.println "       leanux top --kill PID [--signal N]"
      IO.println "  tty: q quit, c sort CPU, m sort MEM, k kill; non-tty prints one frame"
      return 0
    | "--interval" :: v :: tail =>
      intervalMs := v.toNat?.getD 1000; rest := tail
    | "-n" :: v :: tail =>
      iterations := v.toNat?; rest := tail
    | "--sort" :: "mem" :: tail =>
      sortBy := .mem; rest := tail
    | "--sort" :: _ :: tail =>
      sortBy := .cpu; rest := tail
    | "--rows" :: v :: tail =>
      maxRows := v.toNat?.getD 15; rest := tail
    | "--no-color" :: tail =>
      color := false; rest := tail
    | "--dashboard" :: tail =>
      -- v1.9 監控 dashboard 入口：Web 版在 web/examples/Dashboard.lean
      -- （獨立 exe，不讓 App 層依賴 Web；mon/ 完成後改接時序儲存）。
      let port := (tail.head?.bind (·.toNat?)).getD 8080
      IO.println "leanux dashboard（Web 版 lean-top）："
      IO.println s!"  sh web/examples/run-dashboard.sh {port}"
      IO.println s!"  瀏覽器開 http://127.0.0.1:{port}/（JSON: /api/metrics）"
      return 0
    | "--kill" :: v :: tail =>
      let sig : Int32 := match tail with
        | "--signal" :: n :: _ => (n.toNat?.getD 15).toInt32
        | _ => Sys.Signal.SIGTERM
      match v.toNat? with
      | some pid =>
        if ← Sys.Signal.killFF pid.toInt32 sig then
          IO.println s!"sent {Sys.Signal.name sig} to {pid}"
          return 0
        else
          IO.eprintln s!"leanux top: kill {pid} failed"
          return 1
      | none =>
        IO.eprintln s!"leanux top: --kill 需要數字 pid，收到 {v}"
        return 2
    | other :: _ =>
      IO.eprintln s!"leanux top: unknown argument {other} (try --help)"
      return 2
    | [] => rest := []
  runTop intervalMs iterations sortBy maxRows color
  return 0

end Top
