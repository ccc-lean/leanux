import Proc

/-! ProcCheck：固定樣本解析測試 + 真實 /proc 冒煙測試。
    跑法：lake env lean --run proc/tests/ProcCheck.lean -/

open Proc

def statSample : String :=
  "cpu  100 10 50 800 20 0 5 15 0 0\n" ++
  "cpu0 60 5 30 400 10 0 3 7 0 0\n" ++
  "cpu1 40 5 20 400 10 0 2 8 0 0\n" ++
  "intr 12345 0 0\n" ++
  "ctxt 67890\n" ++
  "btime 1700000000\n" ++
  "processes 4242\n" ++
  "procs_running 2\n" ++
  "procs_blocked 1\n"

def meminfoSample : String :=
  "MemTotal:        8192000 kB\n" ++
  "MemFree:          102400 kB\n" ++
  "MemAvailable:    4096000 kB\n" ++
  "Buffers:            1024 kB\n" ++
  "Cached:           204800 kB\n" ++
  "SwapTotal:       1048576 kB\n" ++
  "SwapFree:        1048576 kB\n" ++
  "HugePages_Total:       0\n"

-- comm 含空白與括號的刁鑽樣本
def procStatSample : String :=
  "1234 (my (weird) proc) S 1 1234 1234 0 -1 4194560 100 0 0 0 " ++
  "50 20 0 0 20 0 3 0 99999 10485760 256 18446744073709551615 0 0 0"

def statusSample : String :=
  "Name:\tmy proc\nState:\tS (sleeping)\nUid:\t1000\t1000\t1000\t1000\n" ++
  "VmRSS:\t    2048 kB\nThreads:\t3\n"

def netDevSample : String :=
  "Inter-|   Receive                                                |  Transmit\n" ++
  " face |bytes    packets errs drop fifo frame compressed multicast|bytes    packets errs drop fifo colls carrier compressed\n" ++
  "    lo: 1000 10 0 0 0 0 0 0 1000 10 0 0 0 0 0 0\n" ++
  "  eth0: 5000000 4000 1 2 0 0 0 0 3000000 2500 0 1 0 0 0 0\n"

def cpuinfoSample : String :=
  "processor\t: 0\nmodel name\t: Test CPU X1\n\n" ++
  "processor\t: 1\nmodel name\t: Test CPU X1\n"

def pureChecks : List (String × Bool) :=
  [ ("fields 切分", fields "  a  b\tc " == ["a", "b", "c"]),
    ("parseNat? ok", parseNat? "42" == some 42),
    ("parseNat? 拒非數字", parseNat? "4x" == none),
    ("parseNat? 拒空", parseNat? "" == none),
    ("parseInt? 負數", parseInt? "-1" == some (-1)),
    ("parseDecimal?", parseDecimal? "0.49" == some 0.49),
    ("keyValue 只切第一個冒號",
      keyValue "model name\t: AMD: EPYC" == some ("model name", "AMD: EPYC")),
    -- stat
    ("stat total user", (parseStat statSample).toOption.map (·.total.user) == some 100),
    ("stat perCpu 數", (parseStat statSample).toOption.map (·.perCpu.size) == some 2),
    ("stat cpu1 idle",
      ((parseStat statSample).toOption.bind (·.perCpu[1]?)).map (·.idle) == some 400),
    ("stat ctxt", (parseStat statSample).toOption.map (·.ctxt) == some 67890),
    ("stat btime", (parseStat statSample).toOption.map (·.btime) == some 1700000000),
    ("stat procsRunning",
      (parseStat statSample).toOption.map (·.procsRunning) == some 2),
    ("stat total tick",
      (parseStat statSample).toOption.map (·.total.total) == some 1000),
    ("stat busy tick",
      (parseStat statSample).toOption.map (·.total.busy) == some 180),
    ("stat 缺 cpu 行 error", (parseStat "ctxt 1\n").toOption.isNone),
    -- meminfo
    ("meminfo total bytes",
      (parseMeminfo meminfoSample).toOption.map (·.memTotal) == some (8192000 * 1024)),
    ("meminfo available",
      (parseMeminfo meminfoSample).toOption.map (·.memAvailable)
        == some (4096000 * 1024)),
    ("meminfo get? cached",
      (parseMeminfo meminfoSample).toOption.bind (·.get? "Cached")
        == some (204800 * 1024)),
    ("meminfo 無單位欄位原值",
      (parseMeminfo meminfoSample).toOption.bind (·.get? "HugePages_Total") == some 0),
    ("meminfo used",
      (parseMeminfo meminfoSample).toOption.map (·.used)
        == some ((8192000 - 4096000) * 1024)),
    ("meminfo 缺 MemTotal error", (parseMeminfo "MemFree: 1 kB\n").toOption.isNone),
    -- process
    ("procstat pid", (parseProcStat procStatSample).toOption.map (·.pid) == some 1234),
    ("procstat comm 含括號空白",
      (parseProcStat procStatSample).toOption.map (·.comm) == some "my (weird) proc"),
    ("procstat state", (parseProcStat procStatSample).toOption.map (·.state) == some 'S'),
    ("procstat ppid", (parseProcStat procStatSample).toOption.map (·.ppid) == some 1),
    ("procstat utime/stime",
      (parseProcStat procStatSample).toOption.map (fun s => (s.utime, s.stime))
        == some (50, 20)),
    ("procstat numThreads",
      (parseProcStat procStatSample).toOption.map (·.numThreads) == some 3),
    ("procstat rssPages",
      (parseProcStat procStatSample).toOption.map (·.rssPages) == some 256),
    ("status name/uid",
      let s := parseProcStatus statusSample
      s.name == "my proc" && s.uid == 1000),
    ("status vmRss bytes",
      (parseProcStatus statusSample).vmRssBytes == some (2048 * 1024)),
    ("cmdline 切分", parseCmdline "ls\x00-la\x00/tmp\x00" == #["ls", "-la", "/tmp"]),
    ("cmdline 空", parseCmdline "" == #[]),
    -- netdev
    ("netdev 介面數", (parseNetDev netDevSample).toOption.map (·.size) == some 2),
    ("netdev eth0 rx/tx",
      ((parseNetDev netDevSample).toOption.bind (·[1]?)).map
        (fun i => (i.name, i.rxBytes, i.txBytes, i.rxErrs))
        == some ("eth0", 5000000, 3000000, 1)),
    -- system
    ("uptime", (parseUptime "5952.47 22588.21\n").toOption.map (·.upSeconds)
        == some 5952.47),
    ("loadavg",
      (parseLoadAvg "0.49 0.28 0.15 2/428 9748\n").toOption.map
        (fun l => (l.one, l.running, l.total, l.lastPid)) == some (0.49, 2, 428, 9748)),
    ("cpuinfo",
      let c := parseCpuInfo cpuinfoSample
      c.modelName == "Test CPU X1" && c.cores == 2),
    ("loadavg 格式錯誤 error", (parseLoadAvg "0.1 0.2\n").toOption.isNone) ]

def main : IO UInt32 := do
  let passedRef ← IO.mkRef 0
  let totalRef ← IO.mkRef 0
  let check (name : String) (ok : Bool) : IO Unit := do
    totalRef.modify (· + 1)
    if ok then
      passedRef.modify (· + 1)
      IO.println s!"PASS {name}"
    else
      IO.println s!"FAIL {name}"
  for (name, ok) in pureChecks do
    check name ok
  -- 真實 /proc 冒煙測試
  try
    let stat ← readStat
    check "real /proc/stat perCpu ≥ 1" (stat.perCpu.size ≥ 1)
    check "real /proc/stat total > 0" (stat.total.total > 0)
    check "real /proc/stat btime > 0" (stat.btime > 0)
    let mem ← readMeminfo
    check "real /proc/meminfo total > 0" (mem.memTotal > 0)
    check "real /proc/meminfo available ≤ total" (mem.memAvailable ≤ mem.memTotal)
    let pids ← listPids
    check "real listPids 非空" (!pids.isEmpty)
    check "real listPids 含 pid 1" (pids.contains 1)
    match ← readProcess 1 with
    | some p =>
        check "real readProcess 1" (p.pid == 1 && !p.comm.isEmpty)
    | none =>
        check "real readProcess 1" false
    let all ← readAllProcesses
    check "real readAllProcesses 非空" (!all.isEmpty)
    let devs ← readNetDev
    check "real /proc/net/dev 非空" (!devs.isEmpty)
    check "real /proc/net/dev 含 lo" (devs.any (·.name == "lo"))
    let sys ← readSystemInfo
    check "real uptime > 0" (sys.uptime.upSeconds > 0)
    check "real cpuinfo cores ≥ 1" (sys.cpuInfo.cores ≥ 1)
    check "real version 非空" (!sys.version.isEmpty)
  catch e =>
    check s!"real /proc 冒煙（例外：{e})" false
  let passed ← passedRef.get
  let total ← totalRef.get
  IO.println s!"{passed}/{total} passed"
  return if passed == total then 0 else 1
