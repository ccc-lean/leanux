import Svc

/-! SvcCheck：unit/journal/cgroup/namespace 純解析測試 + 真實環境冒煙。
    跑法：lake env lean --run svc/tests/SvcCheck.lean
    （主線將 lean_lib Svc 接入 lakefile 後）
    冒煙測試容忍環境差異：journal/cgroup 讀不到時印 SKIP 不算 FAIL，
    但純解析測試必須全過。 -/

open Svc

def unitSample : String :=
  "# 範例 service\n" ++
  "[Unit]\n" ++
  "Description=範例服務\n" ++
  "After=network.target \\\n" ++
  "  postgresql.service\n" ++
  "; 這是註解\n" ++
  "\n" ++
  "[Service]\n" ++
  "Type=simple\n" ++
  "ExecStart=/usr/bin/myapp --flag=value\n" ++
  "Environment=A=1\n" ++
  "Environment=B=2\n" ++
  "Restart=on-failure\n" ++
  "\n" ++
  "[Install]\n" ++
  "WantedBy=multi-user.target\n"

def journalSample : String :=
  "{\"__REALTIME_TIMESTAMP\":\"1700000000123456\",\"PRIORITY\":\"6\"," ++
  "\"MESSAGE\":\"hello \\\"world\\\"\\nline2\",\"_SYSTEMD_UNIT\":\"demo.service\"," ++
  "\"_PID\":\"4242\",\"_HOSTNAME\":\"vm\"}\n" ++
  "{\"__REALTIME_TIMESTAMP\":\"1700000001000000\",\"PRIORITY\":\"3\"," ++
  "\"MESSAGE\":[104,105],\"UNIT\":\"other.service\"}\n"

def pureChecks : List (String × Bool) :=
  let unit := parseUnit unitSample
  [ ("unit 解析成功", unit.isOk),
    ("unit Description",
      (unit.toOption.bind (·.get? "Unit" "Description")) == some "範例服務"),
    ("unit 續行 After",
      (unit.toOption.bind (·.get? "Unit" "After"))
        == some "network.target postgresql.service"),
    ("unit 多值 Environment",
      (unit.toOption.map (·.getAll "Service" "Environment"))
        == some ["A=1", "B=2"]),
    ("unit ExecStart 含 =",
      (unit.toOption.bind (·.get? "Service" "ExecStart"))
        == some "/usr/bin/myapp --flag=value"),
    ("unit sections",
      (unit.toOption.map (·.sectionNames)) == some ["Unit", "Service", "Install"]),
    ("unit roundtrip",
      unit.toOption.map roundtripOk == some true),
    ("unit 錯誤行報錯", (parseUnit "[Unit]\n沒有等號\n").isOk == false),
    ("unit section 前 key 報錯", (parseUnit "Key=1\n[Unit]\n").isOk == false),
    ("journal 解析", (parseJournalJson journalSample).isOk),
    ("journal message 跳脫",
      ((parseJournalJson journalSample).toOption.bind (·.head?)).map (·.message)
        == some "hello \"world\"\nline2"),
    ("journal 欄位",
      ((parseJournalJson journalSample).toOption.bind (·.head?)).map
        (fun e => (e.unit, e.pid, e.priority, e.realtimeUsec))
        == some (some "demo.service", some 4242, some 6, some 1700000000123456)),
    ("journal 二進位 message",
      ((parseJournalJson journalSample).toOption.bind (·[1]?)).map
        (fun e => (e.message, e.messageBinary, e.unit))
        == some ("hi", true, some "other.service")),
    ("json 尾隨內容報錯", (parseJson "{} extra").isOk == false),
    ("cpu.max max", (parseCpuMax "max 100000\n").toOption == some ⟨none, 100000⟩),
    ("cpu.max quota", (parseCpuMax "50000 100000").toOption == some ⟨some 50000, 100000⟩),
    ("memory.max max", (parseMemoryLimit "max\n").toOption == some .max),
    ("memory.current 數字", (parseMemoryLimit "1048576").toOption == some (.bytes 1048576)),
    ("cpu.stat",
      (parseCpuStat "usage_usec 100\nuser_usec 60\nsystem_usec 40\n").toOption.map
        (fun s => (s.usageUsec, s.userUsec, s.systemUsec)) == some (100, 60, 40)),
    ("proc cgroup 路徑",
      (parseProcCgroup "0::/user.slice/session.scope\n").toOption
        == some "/user.slice/session.scope"),
    ("proc cgroup v1 報錯",
      (parseProcCgroup "12:cpu:/docker/abc\n").isOk == false),
    ("ns link 解析",
      (parseNsLink "net:[4026532499]").toOption == some ⟨"net", 4026532499⟩),
    ("ns link 錯誤", (parseNsLink "net:123").isOk == false),
    ("ns status",
      let st := parseNsStatus
        "Name:\tdemo\nNSpid:\t100\t5\nUid:\t1000\t1000\t1000\t1000\n"
      st.nsPid == [100, 5] && st.uid == [1000, 1000, 1000, 1000]),
    ("sameNamespace",
      sameNamespace [⟨"net", 1⟩] [⟨"net", 1⟩] "net"
      && !sameNamespace [⟨"net", 1⟩] [⟨"net", 2⟩] "net") ]

def main : IO UInt32 := do
  let mut fails := 0
  for (name, ok) in pureChecks do
    if ok then IO.println s!"PASS {name}"
    else
      IO.println s!"FAIL {name}"
      fails := fails + 1
  -- 真實環境冒煙（讀不到印 SKIP，不計 FAIL）
  match ← readSelfCgroup with
  | .ok info =>
    IO.println s!"SMOKE cgroup path={info.path} controllers={info.controllers} cpuStat={info.cpuStat.isSome} memoryMax={repr info.memoryMax}"
  | .error e => IO.println s!"SKIP cgroup：{e}"
  match ← listNamespaces with
  | .ok refs =>
    let names := refs.map (fun r => r.kind ++ ":[" ++ toString r.inode ++ "]")
    IO.println s!"SMOKE namespaces {names}"
    if refs.length < 5 then
      IO.println "FAIL namespaces 數量過少"
      fails := fails + 1
  | .error e => IO.println s!"SKIP namespaces：{e}"
  match ← readNsStatus with
  | .ok st => IO.println s!"SMOKE nsStatus nsPid={st.nsPid} uid={st.uid}"
  | .error e => IO.println s!"SKIP nsStatus：{e}"
  match ← queryJournal 3 with
  | .ok entries =>
    IO.println s!"SMOKE journal {entries.length} 筆，首筆 unit={(entries.head?.bind (·.unit))}"
  | .error e => IO.println s!"SKIP journal：{e}"
  IO.println s!"{pureChecks.length - fails}/{pureChecks.length} pure passed"
  return if fails == 0 then 0 else 1
