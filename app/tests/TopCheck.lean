import App.Top

/-! TopCheck：lean-top 純函數測試 + 真實 /proc 渲染一幀冒煙。
    跑法（app 尚未進 lakefile 前）：sh app/tests/run-top.sh
    主線加 lean_lib App 後可直接 lake env lean --run app/tests/TopCheck.lean
    注意：本測試不呼叫 Tty.Term 的 extern（isTTY/raw mode），
    故 --run 直譯可跑；tty 互動迴圈需連結 tty shim 的執行檔驗證。 -/
open Top Proc

private def cpu (user system idle : Nat) : CpuTimes :=
  { user, nice := 0, system, idle, iowait := 0, irq := 0, softirq := 0, steal := 0 }

private def proc (pid utime rss : Nat) (comm : String) : ProcessInfo :=
  { pid, comm, state := 'R', ppid := 1, uid := 1000, utime, stime := 0,
    numThreads := 1, vmRssBytes := some rss, cmdline := #[comm] }

private def contains (hay needle : String) : Bool :=
  (hay.splitOn needle).length > 1

def main : IO Unit := do
  let total ← IO.mkRef 0
  let passed ← IO.mkRef 0
  let check : String → Bool → IO Unit := fun name ok => do
    total.modify (· + 1)
    if ok then passed.modify (· + 1); IO.println s!"PASS {name}"
    else IO.println s!"FAIL {name}"
  -- cpuPermille / cpuPercent
  check "permille half" (cpuPermille 50 100 == 500)
  check "permille zero total" (cpuPermille 50 0 == 0)
  check "permille clamp" (cpuPermille 200 100 == 1000)
  check "permille floor" (cpuPermille 1 3 == 333)
  check "cpuPercent half" (cpuPercent (cpu 0 0 0) (cpu 30 20 50) == 50.0)
  check "cpuPercent idle" (cpuPercent (cpu 0 0 0) (cpu 0 0 100) == 0.0)
  check "cpuPercent full" (cpuPercent (cpu 0 0 0) (cpu 60 40 0) == 100.0)
  check "cpuPercent self" (cpuPercent (cpu 10 5 85) (cpu 10 5 85) == 0.0)
  -- procCpuPercent：差值 25 tick / total 100 = 25%
  check "proc cpu" (procCpuPercent (some (proc 1 100 0 "a")) (proc 1 125 0 "a") 100 == 25.0)
  check "proc cpu new" (procCpuPercent none (proc 1 125 0 "a") 100 == 0.0)
  -- 排序
  let rows : Array ProcRow := #[
    { pid := 1, state := 'S', cpuPercent := 10.0, memPercent := 50.0,
      rssBytes := 0, threads := 1, command := "a" },
    { pid := 2, state := 'R', cpuPercent := 90.0, memPercent := 5.0,
      rssBytes := 0, threads := 1, command := "b" },
    { pid := 3, state := 'S', cpuPercent := 90.0, memPercent := 30.0,
      rssBytes := 0, threads := 1, command := "c" } ]
  check "sort cpu" ((sortRows .cpu rows).map (·.pid) == #[2, 3, 1])
  check "sort mem" ((sortRows .mem rows).map (·.pid) == #[1, 3, 2])
  -- 格式化
  check "fmt1" (fmt1 12.34 == "12.3" && fmt1 12.35 == "12.4" && fmt1 0.0 == "0.0")
  check "fmtBytes" (fmtBytes 512 == "512B" && fmtBytes 1536 == "1.5KiB" &&
    fmtBytes (5 * 1024 * 1024) == "5.0MiB" &&
    fmtBytes (2 * 1024 * 1024 * 1024) == "2.0GiB")
  check "fmtUptime" (fmtUptime 90061.0 == "1d 1h 1m" &&
    fmtUptime 3661.0 == "1h 1m" && fmtUptime 125.0 == "2m 5s")
  check "truncate" (truncate "abcdef" 4 == "abc…" && truncate "ab" 4 == "ab")
  -- buildFrame + renderFrame（合成資料）
  let stat0 : Stat := ⟨cpu 0 0 0, #[], 0, 0, 0, 1, 0⟩
  let stat1 : Stat := { stat0 with total := cpu 30 20 50 }
  let mem : Meminfo := ⟨1000, 100, 250, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, []⟩
  let frame := buildFrame stat0 stat1 mem
    ⟨1.5, 1.0, 0.5, 1, 100, 9⟩
    ⟨3661.0, 0.0⟩
    #[proc 1 100 100 "init", proc 2 0 500 "worker"]
    #[proc 1 110 100 "init", proc 2 40 500 "worker"]
    [10.0, 20.0] .cpu
  check "frame cpu%" (frame.cpuPercent == 50.0)
  check "frame mem%" (frame.memPercent == 75.0)
  check "frame history" (frame.cpuHistory == [10.0, 20.0, 50.0])
  check "frame top proc" (frame.rows[0]!.pid == 2 && frame.rows[0]!.cpuPercent == 40.0)
  let rendered := renderFrame frame 15
  check "render header" (contains rendered "lean-top" && contains rendered "load 1.5")
  check "render bars" (contains rendered "CPU [" && contains rendered "Mem [")
  check "render table" (contains rendered "PID" && contains rendered "worker" &&
    contains rendered "init")
  check "render maxRows" (!contains (renderFrame frame 1) "init")
  -- v0.7 per-CPU / 顏色 / 寬度
  let statP0 : Stat := { stat0 with perCpu := #[cpu 0 0 0, cpu 0 0 0] }
  let statP1 : Stat := { stat1 with perCpu := #[cpu 50 0 50, cpu 10 0 90] }
  let frameP := buildFrame statP0 statP1 mem ⟨1.5, 1.0, 0.5, 1, 100, 9⟩
    ⟨3661.0, 0.0⟩ #[] #[proc 1 0 100 "init"] [] .cpu
  check "perCpu percents" (frameP.perCpuPercents == #[50.0, 10.0])
  let renderedP := renderFrame frameP 15
  check "render perCpu lines" (contains renderedP "CPU0 [" && contains renderedP "CPU1 ["
    && contains renderedP "50%")
  check "render no color default" (!contains renderedP "\u001b[")
  let renderedC := renderFrame frameP 15 ⟨true, 0⟩
  check "render color" (contains renderedC "\u001b[" && contains renderedC "CPU0")
  check "usageColor" (usageColor 10.0 == .green && usageColor 60.0 == .yellow
    && usageColor 90.0 == .red)
  let renderedW := renderFrame frameP 15 ⟨false, 40⟩
  check "render width truncate"
    ((renderedW.splitOn "\n").all fun l => l.length ≤ 40)
  -- 真實 /proc 冒煙：取樣兩次渲染一幀
  let prev ← takeSample
  IO.sleep 200
  let curr ← takeSample
  let realFrame := frameOf' prev curr
  let realRendered := renderFrame realFrame 10
  check "real frame cpu range" (0.0 ≤ realFrame.cpuPercent && realFrame.cpuPercent ≤ 100.0)
  check "real frame procs" (realFrame.procCount > 0)
  check "real render" (contains realRendered "lean-top" && contains realRendered "COMMAND")
  check "real perCpu" (realFrame.perCpuPercents.size > 0
    && realFrame.perCpuPercents.all (fun p => 0.0 ≤ p && p ≤ 100.0))
  IO.println "---- real /proc frame ----"
  IO.println realRendered
  IO.println "--------------------------"
  let t ← total.get
  let p ← passed.get
  IO.println s!"{p}/{t} passed"
  if p != t then IO.Process.exit 1
where
  frameOf' (prev curr : Sample) : Frame :=
    buildFrame prev.stat curr.stat curr.mem curr.load curr.uptime
      prev.procs curr.procs [] .cpu
