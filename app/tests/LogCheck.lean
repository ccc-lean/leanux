import App.Log

/-! Log 分析器測試：固定樣本純函數測試 + 真實 journal 冒煙。
    執行：lake env lean --run app/tests/LogCheck.lean
    （需 lakefile 有 lean_lib App srcDir "app"；整合前可用
      LEAN_PATH=app:$LEAN_PATH lake env lean --run app/tests/LogCheck.lean） -/

open Log Svc

def mk (unit : String) (prio : Nat) (ts : Nat) (msg : String) : JournalEntry where
  message := msg
  messageBinary := false
  realtimeUsec := some ts
  priority := some prio
  unit := some unit
  pid := some 1
  hostname := some "host"
  fields := []

def sample : List JournalEntry :=
  [ mk "sshd.service" 6 100 "Accepted password for user from 10.0.0.1 port 51234"
  , mk "sshd.service" 6 200 "Accepted password for user from 10.0.0.2 port 51235"
  , mk "sshd.service" 3 300 "Failed password for root from 10.0.0.9 port 40000"
  , mk "cron.service" 6 400 "session opened for user root"
  , mk "cron.service" 4 500 "job took 123 ms"
  , mk "app.service" 3 600 "job took 45.6 ms"
  , mk "app.service" 6 700 "started" ]

def syslogSample : String :=
  "Dec 17 11:48:42 myhost sshd[1234]: Accepted password for user\n" ++
  "Dec 17 11:49:01 myhost cron: session opened\n" ++
  "2026-12-17T11:50:00+00:00 myhost app.service[99]: started: ok\n" ++
  "這行不是 syslog\n"

def checks : List (String × Bool) :=
  [ ("byUnit sshd=3", (byUnit sample).lookup "sshd.service" == some 3)
  , ("byUnit 排序首位 sshd", (byUnit sample).head?.map Prod.fst == some "sshd.service")
  , ("byPriority err=2", (byPriority sample).lookup "3 err" == some 2)
  , ("byPriority info=4", (byPriority sample).lookup "6 info" == some 4)
  , ("search password=3", (search "password" sample).length == 3)
  , ("search 大小寫不敏感", (search "PASSWORD" sample).length == 3)
  , ("search unit", (search "cron" sample).length == 2)
  , ("timeRange 200-500=4",
      (filterTimeRange (some 200) (some 500) sample).length == 4)
  , ("timeRange 無界全留", (filterTimeRange none none sample).length == 7)
  , ("normalize 數字", normalizeTemplate "took 123 ms" == "took # ms")
  , ("normalize 小數/IP",
      normalizeTemplate "from 10.0.0.1 port 51234" == "from # port #")
  , ("topTemplates 首位",
      (topTemplates 3 sample).head? ==
        some ("Accepted password for user from # port #", 2))
  , ("countBy_sum 實例", countSum (byUnit sample) == sample.length)
  , ("syslog 解析 3 筆", (parseSyslog syslogSample).length == 3)
  , ("syslog unit/pid",
      ((parseSyslog syslogSample).head?.bind (·.unit)) == some "sshd" &&
      ((parseSyslog syslogSample).head?.bind (·.pid)) == some 1234)
  , ("syslog ISO 訊息含冒號",
      ((parseSyslog syslogSample).getLast?.map (·.message)) == some "started: ok")
  , ("report 含總筆數", ((report sample).splitOn "共 7 筆").length > 1)
  ]

def main : IO Unit := do
  let mut fails := 0
  for (name, ok) in checks do
    IO.println s!"{if ok then "PASS" else "FAIL"} {name}"
    if !ok then fails := fails + 1
  -- 真實 journal 冒煙：讀最近 200 筆，統計總和須等於筆數並印報告摘要
  match ← queryJournal 200 with
  | .error e => IO.println s!"SKIP journal 冒煙（{e}）"
  | .ok entries =>
    let ok := countSum (byUnit entries) == entries.length &&
      countSum (byPriority entries) == entries.length
    IO.println s!"{if ok then "PASS" else "FAIL"} journal 冒煙 {entries.length} 筆統計總和"
    if !ok then fails := fails + 1
    IO.println "--- 真實 journal 分析報告（最近 200 筆）---"
    IO.println (report entries)
  if fails > 0 then
    IO.eprintln s!"{fails} 項失敗"
    IO.Process.exit 1
  IO.println s!"全部通過（{checks.length} 項固定樣本 + journal 冒煙）"
