import Svc.Alert

/-! AlertCheck：規則解析、狀態機（pending/firing/resolved/hysteresis/
    repeat/stale）、silence/inhibit、log/webhook/exec sinks。
    跑法：sh svc/tests/run-alert.sh -/

open Svc.Alert

def check (name : String) (cond : Bool) : IO Bool := do
  IO.println s!"{if cond then "PASS" else "FAIL"} {name}"
  return cond

def sampleRules : String :=
  "# 範例\n" ++
  "alert HighCpu\n" ++
  "  expr: cpu_usage > 90 for 5m\n" ++
  "  severity: critical\n" ++
  "  labels: team=infra, host=web1\n" ++
  "  hysteresis: 5\n" ++
  "  repeat: 1h\n" ++
  "  sink: log:/tmp/leanux-alert-test.log\n" ++
  "  sink: webhook:http://127.0.0.1:9093/hook\n" ++
  "  sink: exec:/usr/local/bin/notify --channel ops\n" ++
  "\n" ++
  "alert HighMem mem_usage >= 85.5 for 2m severity=warning labels team=infra,host=web1 hysteresis=2 repeat=30m\n" ++
  "alert DiskFull disk_used > 95\n"

def main : IO UInt32 := do
  let mut results : List Bool := []

  -- 解析：區塊 + 單行簡寫
  let parsed := parseRules sampleRules
  results := results ++ [← check "parse 3 rules" (match parsed with
    | .ok rs => rs.length == 3 | .error _ => false)]
  let rules := match parsed with | .ok rs => rs | .error _ => []
  let cpu := rules[0]?.getD default
  results := results ++ [← check "block rule fields"
    (cpu.name == "HighCpu" && cpu.metric == "cpu_usage" && cpu.op == .gt &&
     cpu.threshold == 90.0 && cpu.forSec == 300 && cpu.severity == .critical &&
     cpu.hysteresis == 5.0 && cpu.repeatSec == 3600 && cpu.sinks.length == 3 &&
     cpu.label? "host" == some "web1")]
  let mem := rules[1]?.getD default
  results := results ++ [← check "one-line rule fields"
    (mem.metric == "mem_usage" && mem.op == .ge && mem.threshold == 85.5 &&
     mem.forSec == 120 && mem.repeatSec == 1800 && mem.hysteresis == 2.0)]
  results := results ++ [← check "default severity/for"
    ((rules[2]?.getD default).severity == .warning &&
     (rules[2]?.getD default).forSec == 0)]
  -- 解析錯誤
  for (label, text) in [
      ("bad expr", "alert X\n  expr: cpu >> 90\n"),
      ("missing expr", "alert X\n  severity: warning\n"),
      ("unknown field", "alert X\n  expr: m > 1\n  bogus: 1\n"),
      ("dup name", "alert X m > 1\nalert X m > 2\n"),
      ("https sink rejected", "alert X\n  expr: m > 1\n  sink: webhook:https://example.com/h\n"),
      ("field outside block", "expr: m > 1\n")] do
    results := results ++ [← check s!"parse error: {label}"
      (match parseRules text with | .error _ => true | .ok _ => false)]
  results := results ++ [← check "duration parse"
    (parseDuration? "30s" == some 30 && parseDuration? "5m" == some 300 &&
     parseDuration? "1h" == some 3600 && parseDuration? "1d" == some 86400 &&
     parseDuration? "45" == some 45 && parseDuration? "5x" == none)]
  results := results ++ [← check "float parse"
    (parseFloat? "-1.5" == some (-1.5) && parseFloat? "1e3" == some 1000.0 &&
     parseFloat? "abc" == none)]

  -- 狀態機：for 持續時間 pending → firing
  let r : Rule := { name := "R", metric := "m", op := .gt, threshold := 90.0,
                    forSec := 300, hysteresis := 5.0, repeatSec := 600 }
  let (s1, e1) := step r {} 1000 (some 95.0)
  results := results ++ [← check "breach -> pending no event"
    (s1.phase == .pending && e1.isEmpty)]
  let (s2, e2) := step r s1 1200 (some 96.0)
  results := results ++ [← check "pending not due"
    (s2.phase == .pending && e2.isEmpty)]
  let (s3, e3) := step r s2 1300 (some 96.0)
  results := results ++ [← check "pending due -> firing + fired"
    (s3.phase == .firing && e3.map (·.kind) == [.fired])]
  -- hysteresis 帶內（88：不 breach、未 clears 85）維持 firing 無事件
  let (s4, e4) := step r s3 1400 (some 88.0)
  results := results ++ [← check "hysteresis band stays firing"
    (s4.phase == .firing && e4.isEmpty)]
  -- repeat reminder（lastNotify=1300，repeat 600 → 1900）
  let (s5, e5) := step r s4 1899 (some 97.0)
  let (s6, e6) := step r s5 1900 (some 97.0)
  results := results ++ [← check "repeat reminder timing"
    (e5.isEmpty && e6.map (·.kind) == [.reminder] && s6.phase == .firing)]
  -- clears（<=85）→ resolved 事件；再評估正常值 → inactive
  let (s7, e7) := step r s6 2000 (some 85.0)
  results := results ++ [← check "clears -> resolved + event"
    (s7.phase == .resolved && e7.map (·.kind) == [.resolved])]
  let (s8, e8) := step r s7 2100 (some 50.0)
  results := results ++ [← check "resolved -> inactive"
    (s8.phase == .inactive && e8.isEmpty)]
  -- pending 期間恢復 → inactive 不 firing
  let (p1, _) := step r {} 0 (some 95.0)
  let (p2, pe) := step r p1 100 (some 50.0)
  results := results ++ [← check "pending recovers -> inactive"
    (p2.phase == .inactive && pe.isEmpty)]
  -- for=0 直接 firing；樣本缺失維持狀態
  let r0 : Rule := { r with forSec := 0 }
  let (f1, fe) := step r0 {} 0 (some 95.0)
  let (f2, fe2) := step r0 f1 10 none
  results := results ++ [← check "for=0 fires immediately; stale keeps state"
    (f1.phase == .firing && fe.map (·.kind) == [.fired] &&
     f2.phase == .firing && fe2.isEmpty)]
  -- < 規則 hysteresis 對稱
  let rl : Rule := { name := "L", metric := "m", op := .lt, threshold := 10.0,
                     hysteresis := 2.0 }
  let (l1, _) := step rl {} 0 (some 5.0)
  let (l2, le2) := step rl l1 10 (some 11.0)
  let (l3, le3) := step rl l2 20 (some 12.0)
  results := results ++ [← check "lt hysteresis band/resolve"
    (l1.phase == .firing && l2.phase == .firing && le2.isEmpty &&
     l3.phase == .resolved && le3.map (·.kind) == [.resolved])]

  -- Engine + silence：窗內 suppressed、窗外正常
  let eng := Engine.create [r0]
  let sil : Silence := { metric := "m", startsAt := 0, endsAt := 100,
                         comment := "維護中" }
  let (eng1, evs1) := (eng.addSilence sil).eval 50 [("m", 95.0)]
  results := results ++ [← check "silence suppresses event, state fires"
    (evs1.length == 1 && evs1[0]!.suppressed &&
     (eng1.states[0]?.getD default).phase == .firing)]
  let eng2 := Engine.create [r0]
  let (_, evs2) := (eng2.addSilence sil).eval 150 [("m", 95.0)]
  results := results ++ [← check "silence window expired -> not suppressed"
    (evs2.length == 1 && !evs2[0]!.suppressed)]
  -- silence label matcher 不符不壓制
  let sil2 : Silence := { labels := [("host", "db1")], startsAt := 0, endsAt := 100 }
  let rLab : Rule := { r0 with labels := [("host", "web1")] }
  let (_, evs3) := (Engine.create [rLab] [sil2]).eval 50 [("m", 95.0)]
  results := results ++ [← check "silence label mismatch -> not suppressed"
    (evs3.length == 1 && !evs3[0]!.suppressed)]

  -- inhibit：critical firing 壓制同 host warning
  let crit : Rule := { name := "Crit", metric := "cpu", op := .gt,
                       threshold := 90.0, severity := .critical,
                       labels := [("host", "web1")] }
  let warn : Rule := { name := "Warn", metric := "mem", op := .gt,
                       threshold := 80.0, severity := .warning,
                       labels := [("host", "web1")] }
  let warnOther : Rule := { name := "WarnDb", metric := "mem", op := .gt,
                            threshold := 80.0, severity := .warning,
                            labels := [("host", "db1")] }
  let engI := Engine.create [crit, warn, warnOther] []
    [{ source := .critical, target := .warning, equalLabels := ["host"] }]
  let (_, evsI) := engI.eval 1000 [("cpu", 99.0), ("mem", 90.0)]
  let warnEv := evsI.find? (·.rule == "Warn")
  let critEv := evsI.find? (·.rule == "Crit")
  let otherEv := evsI.find? (·.rule == "WarnDb")
  results := results ++ [← check "inhibit same-host warning only"
    ((critEv.map (·.suppressed)) == some false &&
     (warnEv.map (·.suppressed)) == some true &&
     (otherEv.map (·.suppressed)) == some false)]

  -- sinks：log / exec / webhook（本機 listener）
  let ev : Event := { rule := "HighCpu", metric := "cpu_usage", kind := .fired,
                      severity := .critical, labels := [("host", "web1")],
                      value := 95.5, threshold := 90.0, ts := 1700000000 }
  let logPath := "/tmp/leanux-alert-test.log"
  try IO.FS.removeFile logPath catch _ => pure ()
  let logErrs ← deliver [.log logPath] ev
  let logContent ← IO.FS.readFile logPath
  results := results ++ [← check "log sink JSON line"
    (logErrs.isEmpty && logContent.contains "\"alert\":\"HighCpu\"" &&
     logContent.contains "\"status\":\"firing\"")]
  -- suppressed 不寫 log
  let _ ← deliver [.log logPath] { ev with suppressed := true }
  let logContent2 ← IO.FS.readFile logPath
  results := results ++ [← check "suppressed skipped by sink"
    (logContent2 == logContent)]
  -- exec sink：env 傳遞
  let execOut := "/tmp/leanux-alert-exec.txt"
  try IO.FS.removeFile execOut catch _ => pure ()
  let execErrs ← deliver
    [.exec ["/bin/sh", "-c",
            s!"printf '%s %s %s' \"$ALERT_NAME\" \"$ALERT_STATUS\" \"$ALERT_SEVERITY\" > {execOut}"]]
    ev
  let execContent ← IO.FS.readFile execOut
  results := results ++ [← check "exec sink env vars"
    (execErrs.isEmpty && execContent == "HighCpu firing critical")]
  -- exec 失敗收集錯誤不擲出
  let failErrs ← deliver [.exec ["/bin/false"], .log logPath] ev
  results := results ++ [← check "sink error collected, others still run"
    (failErrs.length == 1)]
  -- webhook：本機 TCP listener 收 POST 並回 200
  let listener ← Net.TcpListener.bind "127.0.0.1" 0
  let port ← listener.localPort
  let recvRef ← IO.mkRef ""
  let serverTask ← IO.asTask (prio := .dedicated) do
    let conn ← listener.accept
    let data ← conn.recv 8192
    recvRef.set (String.fromUTF8? data |>.getD "")
    let _ ← conn.sendStr "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok"
    conn.close
  let hookErrs ← deliver [.webhook s!"http://127.0.0.1:{port}/hook"] ev
  let _ ← IO.wait serverTask
  listener.close
  let received ← recvRef.get
  results := results ++ [← check "webhook POST JSON"
    (hookErrs.isEmpty && received.startsWith "POST /hook HTTP/1.1" &&
     received.contains "\"alert\":\"HighCpu\"")]
  -- webhook 非 2xx 報錯
  let listener2 ← Net.TcpListener.bind "127.0.0.1" 0
  let port2 ← listener2.localPort
  let serverTask2 ← IO.asTask (prio := .dedicated) do
    let conn ← listener2.accept
    let _ ← conn.recv 8192
    let _ ← conn.sendStr "HTTP/1.1 500 Internal Server Error\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
    conn.close
  let hookErrs2 ← deliver [.webhook s!"http://127.0.0.1:{port2}/hook"] ev
  let _ ← IO.wait serverTask2
  listener2.close
  results := results ++ [← check "webhook 500 -> error collected"
    (hookErrs2.length == 1)]

  let passed := results.filter id |>.length
  IO.println s!"AlertCheck: {passed}/{results.length} PASS"
  return if passed == results.length then 0 else 1
