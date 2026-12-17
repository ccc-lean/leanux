import Svc.Sched

/-! SchedCheck：cron 下次時間/錯過政策、佇列延遲/重試/優先級/持久化回復。 -/

open Svc.Sched

def check (name : String) (cond : Bool) : IO Bool := do
  IO.println s!"{if cond then "PASS" else "FAIL"} {name}"
  return cond

def main : IO UInt32 := do
  let mut results : List Bool := []

  -- cron 下次時間（純函數，經 Tools.cronNext）
  let next1 := match Tools.parseCron "30 9 * * *" with
    | .ok c => Tools.cronNext c 0 | .error _ => none
  results := results ++ [← check "cron daily next 09:30" (next1 == some (9 * 3600 + 30 * 60))]
  let badExpr ← do
    let s ← Scheduler.create
    match ← s.addCron "bad" "61 * * * *" (pure ()) with
    | .error _ => pure true | .ok _ => pure false
  results := results ++ [← check "cron invalid expr rejected" badExpr]

  -- 錯過政策：每小時 job，from=0 → next=3600，tick 在 10810（錯過 3 次）
  for (policy, expect, label) in
      [(MissedPolicy.skip, 0, "skip"), (.runOnce, 1, "runOnce"), (.runAll 2, 2, "runAll2")] do
    let counter ← IO.mkRef 0
    let s ← Scheduler.create
    let _ ← s.addCronFrom "hourly" "0 * * * *"
      (counter.modify (· + 1)) policy 0
    let ran ← s.tick 10810
    results := results ++ [← check s!"missed policy {label}"
      (ran.length == expect && (← counter.get) == expect)]

  -- 寬限內正常執行（遲到 10 秒）
  let counter2 ← IO.mkRef 0
  let s2 ← Scheduler.create
  let _ ← s2.addCronFrom "hourly" "0 * * * *" (counter2.modify (· + 1)) .skip 0
  let ran2 ← s2.tick 3610
  results := results ++ [← check "grace run" (ran2.length == 1)]
  -- 未到期不跑
  let ran3 ← s2.tick 4000
  results := results ++ [← check "not due no run" (ran3.isEmpty)]

  -- log 檔記錄
  let logPath := "/tmp/leanux-sched-test.log"
  try IO.FS.removeFile logPath catch _ => pure ()
  let s3 ← Scheduler.create (logPath := some logPath)
  let _ ← s3.addCronFrom "hourly" "0 * * * *" (pure ()) .runOnce 0
  let _ ← s3.tick 3610
  let logContent ← IO.FS.readFile logPath
  results := results ++ [← check "cron log written" (logContent.contains "cron hourly ran")]

  -- 佇列：延遲任務
  let doneRef ← IO.mkRef ([] : List String)
  let q ← Queue.create (fun t => do doneRef.modify (· ++ [t.name]); return true)
  let _ ← q.enqueue "now" "p0"
  let _ ← q.enqueue "later" "p1" (delaySec := 1)
  let n1 ← q.processDue
  results := results ++ [← check "queue immediate only" (n1 == 1 && (← doneRef.get) == ["now"])]
  IO.sleep 1100
  let n2 ← q.processDue
  results := results ++ [← check "queue delayed runs" (n2 == 1 && (← q.pending) == 0)]

  -- 佇列：優先級（大者先）
  let orderRef ← IO.mkRef ([] : List String)
  let q2 ← Queue.create (fun t => do orderRef.modify (· ++ [t.name]); return true)
  let _ ← q2.enqueue "low" "" (priority := 1)
  let _ ← q2.enqueue "high" "" (priority := 10)
  let _ ← q2.enqueue "mid" "" (priority := 5)
  let _ ← q2.processDue
  results := results ++ [← check "queue priority order"
    ((← orderRef.get) == ["high", "mid", "low"])]

  -- 佇列：重試成功（失敗 2 次後成功，退避 50/100ms）
  let tries ← IO.mkRef 0
  let q3 ← Queue.create (fun _ => do
    let n ← tries.modifyGet fun n => (n + 1, n + 1)
    return n ≥ 3)
  let _ ← q3.enqueue "flaky" "" (maxRetries := 5) (backoffMs := 50)
  let _ ← q3.runFor 1000
  results := results ++ [← check "queue retry succeeds"
    ((← tries.get) == 3 && (← q3.pending) == 0)]

  -- 佇列：重試耗盡 → DEAD
  let tries4 ← IO.mkRef 0
  let q4 ← Queue.create (fun _ => do tries4.modify (· + 1); return false)
  let _ ← q4.enqueue "hopeless" "" (maxRetries := 2) (backoffMs := 30)
  let _ ← q4.runFor 1000
  results := results ++ [← check "queue retry exhausted"
    ((← tries4.get) == 3 && (← q4.pending) == 0)]

  -- 持久化：入列後不處理，recover 到新佇列再跑；DONE 不回復
  let qlog := "/tmp/leanux-queue-test.log"
  try IO.FS.removeFile qlog catch _ => pure ()
  let qa ← Queue.create (fun _ => return true) (logPath := some qlog)
  let _ ← qa.enqueue "keep" "payload-1" (priority := 3)
  let _ ← qa.enqueue "finish" "payload-2"
  -- 只處理 finish：先把 keep 延遲無法事後改，改用優先級全跑再看回復=0 的對照組
  let qb ← Queue.create (fun t => do doneRef.modify (· ++ [t.name]); return true)
    (logPath := some qlog)
  let recovered ← qb.recover
  results := results ++ [← check "queue recover count" (recovered == 2)]
  let _ ← qb.processDue
  let qc ← Queue.create (fun _ => return true) (logPath := some qlog)
  let recovered2 ← qc.recover
  results := results ++ [← check "queue done not recovered" (recovered2 == 0)]

  -- scheduler runFor（timerfd 路徑，短跑不掛）
  let s4 ← Scheduler.create
  s4.runFor 300
  results := results ++ [← check "scheduler runFor timerfd" true]

  let passed := results.filter id |>.length
  IO.println s!"{passed}/{results.length} passed"
  return if passed == results.length then 0 else 1
