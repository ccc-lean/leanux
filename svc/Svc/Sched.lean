import Tools.Script
import Ipc.Event
import Sys.Process

/-!
# Svc.Sched — cron 排程器 + 任務佇列（leanux v1.1）

- cron 排程：註冊 job（cron 表達式 + 函數或命令），`tick` 依
  Tools.cronNext 判斷到期；`runFor` 用 Ipc timerfd 週期喚醒 tick。
  錯過執行政策：skip（跳過）/ runOnce（補跑一次）/ runAll n（最多補 n 次）。
  執行記錄 append 到 log 檔，可選同步送 journal（logger 指令，best effort）。
- 任務佇列：延遲任務、優先級（大者先）、失敗重試（指數退避）、
  持久化子集：append log（ENQ/DONE/DEAD/RETRY），重啟 recover
  回復未完成任務（handler 為佇列層函數，以 payload 辨識工作）。
- 時間：cron 用 UTC epoch 秒（/proc/stat btime + /proc/uptime，
  比照 tools nowEpoch）；佇列延遲用 monotonic ms。
-/

namespace Svc.Sched

/-- 現在 epoch 秒（UTC）：/proc/stat btime + /proc/uptime。 -/
def nowEpoch : IO Int := do
  let stat ← IO.FS.readFile "/proc/stat"
  let mut btime : Int := 0
  for line in stat.splitOn "\n" do
    if line.startsWith "btime " then
      btime := ((line.drop 6).trimAscii.toString).toInt?.getD 0
  let up ← IO.FS.readFile "/proc/uptime"
  let upSec := ((up.splitOn " ").head?.getD "0").splitOn "." |>.head?.getD "0"
  return btime + (upSec.toInt?.getD 0)

/-! ## cron 排程 -/

/-- 錯過執行政策（tick 遲到超過寬限時適用）。 -/
inductive MissedPolicy where
  | skip              -- 全部跳過，等下一個排程點
  | runOnce           -- 不論錯過幾次，補跑一次
  | runAll (max : Nat) -- 最多補跑 max 次
deriving Repr, Inhabited

structure CronJob where
  name : String
  expr : String
  cron : Tools.CronExpr
  action : IO Unit
  missed : MissedPolicy := .runOnce
  nextRun : Option Int := none   -- 下一個排程 epoch（整分）
  lastRun : Option Int := none
  runCount : Nat := 0

structure Scheduler where
  jobs : IO.Ref (List CronJob)
  logPath : Option String := none
  toJournal : Bool := false
  graceSec : Int := 120          -- 遲到寬限：內視為正常執行

namespace Scheduler

def create (logPath : Option String := none) (toJournal : Bool := false)
    (graceSec : Int := 120) : IO Scheduler := do
  return { jobs := ← IO.mkRef [], logPath, toJournal, graceSec }

private def logLine (s : Scheduler) (msg : String) : IO Unit := do
  let ep ← nowEpoch
  let line := s!"{ep} {msg}"
  if let some p := s.logPath then
    IO.FS.withFile p .append fun h => h.putStrLn line
  if s.toJournal then
    -- best effort：logger 送 journal/syslog，失敗忽略
    try
      let _ ← Sys.Process.spawnCapture #["logger", "-t", "leanux-sched", line]
    catch _ => pure ()

/-- 註冊 cron job（函數版）。fromEpoch 為計算下次執行的起點。 -/
def addCronFrom (s : Scheduler) (name expr : String) (action : IO Unit)
    (missed : MissedPolicy := .runOnce) (fromEpoch : Int) :
    IO (Except String Unit) := do
  match Tools.parseCron expr with
  | .error e => return .error e
  | .ok cron =>
    s.jobs.modify (· ++ [{ name, expr, cron, action, missed,
                           nextRun := Tools.cronNext cron fromEpoch }])
    return .ok ()

def addCron (s : Scheduler) (name expr : String) (action : IO Unit)
    (missed : MissedPolicy := .runOnce) : IO (Except String Unit) := do
  addCronFrom s name expr action missed (← nowEpoch)

/-- 註冊 cron job（命令版，經 Sys.Process.spawn，記錄 exit code）。 -/
def addCronCmd (s : Scheduler) (name expr : String) (argv : Array String)
    (missed : MissedPolicy := .runOnce) : IO (Except String Unit) := do
  addCron s name expr (do
    let code ← Sys.Process.spawn argv
    s.logLine s!"cron {name} cmd exit={code}") missed

/-- 到期排程點個數：nextRun 起、≤ now 的排程時刻數（上限 cap）。 -/
private def dueCount (cron : Tools.CronExpr) (nextRun now : Int) (cap : Nat) : Nat :=
  let rec go (t : Int) (fuel : Nat) : Nat :=
    match fuel with
    | 0 => 0
    | fuel + 1 =>
      if t > now then 0
      else match Tools.cronNext cron t with
        | some nt => 1 + go nt fuel
        | none => 1
  if nextRun > now then 0 else go nextRun cap

/-- 依政策決定本次 tick 實際執行次數（純函數）。 -/
def runsFor (missed : MissedPolicy) (due : Nat) (lateSec graceSec : Int) : Nat :=
  if due == 0 then 0
  else if lateSec ≤ graceSec then 1
  else match missed with
    | .skip => 0
    | .runOnce => 1
    | .runAll m => min due m

theorem runsFor_skip : runsFor .skip 3 3600 120 = 0 := by native_decide
theorem runsFor_once : runsFor .runOnce 3 3600 120 = 1 := by native_decide
theorem runsFor_all_cap : runsFor (.runAll 2) 5 3600 120 = 2 := by native_decide
theorem runsFor_grace : runsFor .skip 1 60 120 = 1 := by native_decide

/-- 推進一格：執行所有到期 job，回實際執行過的 job 名稱（重複補跑會重複出現）。 -/
def tick (s : Scheduler) (now : Int) : IO (List String) := do
  let jobs ← s.jobs.get
  let mut ran : List String := []
  let mut newJobs : List CronJob := []
  for job in jobs do
    match job.nextRun with
    | none => newJobs := newJobs ++ [job]
    | some nr =>
      if nr > now then
        newJobs := newJobs ++ [job]
      else
        let due := dueCount job.cron nr now 1000
        let runs := runsFor job.missed due (now - nr) s.graceSec
        for _ in List.range runs do
          try job.action
          catch e => s.logLine s!"cron {job.name} error {e}"
          ran := ran ++ [job.name]
        if runs > 0 then
          s.logLine s!"cron {job.name} ran x{runs} due={due}"
        else
          s.logLine s!"cron {job.name} skipped due={due}"
        newJobs := newJobs ++ [{ job with
          nextRun := Tools.cronNext job.cron now,
          lastRun := if runs > 0 then some now else job.lastRun,
          runCount := job.runCount + runs }]
  s.jobs.set newJobs
  return ran

/-- 跑 durationMs 毫秒：timerfd 週期喚醒（失敗退回 IO.sleep），每醒 tick 一次。 -/
def runFor (s : Scheduler) (durationMs : Nat) (tickMs : Nat := 250) : IO Unit := do
  let deadline := (← IO.monoMsNow) + durationMs
  let timer? ← try some <$> Ipc.TimerFd.create catch _ => pure none
  if let some t := timer? then
    try t.arm tickMs tickMs catch _ => pure ()
  while (← IO.monoMsNow) < deadline do
    let _ ← s.tick (← nowEpoch)
    match timer? with
    | some t =>
      -- 阻塞等下一次到期；read? 回到期次數
      let _ ← t.read?
    | none => IO.sleep tickMs.toUInt32
  if let some t := timer? then t.close

end Scheduler

/-! ## 任務佇列 -/

structure Task where
  id : Nat
  name : String
  payload : String
  priority : Int := 0        -- 大者先
  runAtMs : Nat := 0         -- monotonic ms 到期時刻
  attempts : Nat := 0
  maxRetries : Nat := 0
  backoffMs : Nat := 1000    -- 首次重試延遲，之後指數加倍
deriving Repr, Inhabited

/-- 第 attempt 次失敗（0 起）後的重試延遲：backoff * 2^attempt。 -/
def retryDelayMs (backoffMs attempt : Nat) : Nat := backoffMs * 2 ^ attempt

theorem retryDelay_doubles :
    retryDelayMs 100 0 = 100 ∧ retryDelayMs 100 1 = 200 ∧ retryDelayMs 100 3 = 800 := by
  native_decide

/-- 佇列排序：優先級大者先，同優先級到期早者先，再以 id 序。 -/
def taskBefore (a b : Task) : Bool :=
  if a.priority != b.priority then a.priority > b.priority
  else if a.runAtMs != b.runAtMs then a.runAtMs < b.runAtMs
  else a.id < b.id

structure Queue where
  tasks : IO.Ref (List Task)
  nextId : IO.Ref Nat
  handler : Task → IO Bool   -- true=成功；false/例外=失敗走重試
  logPath : Option String := none

namespace Queue

/-- log 欄位跳脫：% \t \n → %25 %09 %0A。 -/
def esc (s : String) : String :=
  s.replace "%" "%25" |>.replace "\t" "%09" |>.replace "\n" "%0A"

def unesc (s : String) : String :=
  s.replace "%0A" "\n" |>.replace "%09" "\t" |>.replace "%25" "%"

theorem esc_roundtrip : unesc (esc "a\tb%c\nd") = "a\tb%c\nd" := by native_decide

def create (handler : Task → IO Bool) (logPath : Option String := none) : IO Queue := do
  return { tasks := ← IO.mkRef [], nextId := ← IO.mkRef 1, handler, logPath }

private def appendLog (q : Queue) (line : String) : IO Unit := do
  if let some p := q.logPath then
    IO.FS.withFile p .append fun h => h.putStrLn line

/-- 入列：delaySec 秒後可執行。回 task id。 -/
def enqueue (q : Queue) (name payload : String) (delaySec : Nat := 0)
    (priority : Int := 0) (maxRetries : Nat := 0) (backoffMs : Nat := 1000) :
    IO Nat := do
  let id ← q.nextId.modifyGet fun n => (n, n + 1)
  let runAtMs := (← IO.monoMsNow) + delaySec * 1000
  let task : Task := { id, name, payload, priority, runAtMs, maxRetries, backoffMs }
  q.tasks.modify (· ++ [task])
  -- 持久化：記錄入列 epoch 與延遲，recover 時換算剩餘延遲
  q.appendLog s!"ENQ\t{id}\t{esc name}\t{esc payload}\t{priority}\t{← nowEpoch}\t{delaySec}\t{maxRetries}\t{backoffMs}"
  return id

def pending (q : Queue) : IO Nat := do return (← q.tasks.get).length

/-- 處理所有已到期任務（依優先級序）。回成功完成數。
    失敗且 attempts ≤ maxRetries 者以退避延遲重新入列；耗盡者記 DEAD。 -/
def processDue (q : Queue) : IO Nat := do
  let now ← IO.monoMsNow
  let all ← q.tasks.get
  let due := (all.filter (·.runAtMs ≤ now)).mergeSort taskBefore
  let rest := all.filter (·.runAtMs > now)
  q.tasks.set rest
  let mut done := 0
  for task in due do
    let ok ← try q.handler task catch _ => pure false
    if ok then
      done := done + 1
      q.appendLog s!"DONE\t{task.id}"
    else if task.attempts < task.maxRetries then
      let delay := retryDelayMs task.backoffMs task.attempts
      let retry := { task with attempts := task.attempts + 1,
                                runAtMs := (← IO.monoMsNow) + delay }
      q.tasks.modify (· ++ [retry])
      q.appendLog s!"RETRY\t{task.id}\t{retry.attempts}"
    else
      q.appendLog s!"DEAD\t{task.id}\t{task.attempts + 1}"
  return done

/-- 跑 durationMs 毫秒，週期 processDue。 -/
def runFor (q : Queue) (durationMs : Nat) (tickMs : Nat := 20) : IO Unit := do
  let deadline := (← IO.monoMsNow) + durationMs
  while (← IO.monoMsNow) < deadline do
    let _ ← q.processDue
    IO.sleep tickMs.toUInt32
  let _ ← q.processDue

/-- 從 append log 回復未完成任務（ENQ 且無 DONE/DEAD）。
    剩餘延遲 = 入列 epoch + delaySec - 現在 epoch（負值視為立即）。
    回回復數。注意：RETRY 的 attempts 會還原。 -/
def recover (q : Queue) : IO Nat := do
  match q.logPath with
  | none => return 0
  | some p =>
    let content ← try IO.FS.readFile p catch _ => return 0
    let now ← nowEpoch
    let mono ← IO.monoMsNow
    let mut enq : List (Nat × Task × Int × Nat) := []  -- id, task, enqEpoch, delaySec
    let mut finished : List Nat := []
    let mut attemptsOf : List (Nat × Nat) := []
    let mut maxId := 0
    for line in content.splitOn "\n" do
      let f := line.splitOn "\t"
      match f with
      | ["ENQ", idS, name, payload, prioS, epochS, delayS, retriesS, backoffS] =>
        match idS.toNat?, prioS.toInt?, epochS.toInt?, delayS.toNat?,
              retriesS.toNat?, backoffS.toNat? with
        | some id, some prio, some epoch, some delay, some retries, some backoff =>
          maxId := max maxId id
          enq := enq ++ [(id, { id, name := unesc name, payload := unesc payload,
                                 priority := prio, maxRetries := retries,
                                 backoffMs := backoff }, epoch, delay)]
        | _, _, _, _, _, _ => pure ()
      | ["DONE", idS] => if let some id := idS.toNat? then finished := finished ++ [id]
      | ["DEAD", idS, _] => if let some id := idS.toNat? then finished := finished ++ [id]
      | ["RETRY", idS, attS] =>
        match idS.toNat?, attS.toNat? with
        | some id, some att => attemptsOf := attemptsOf ++ [(id, att)]
        | _, _ => pure ()
      | _ => pure ()
    let mut recovered := 0
    for (id, task, epoch, delay) in enq do
      unless finished.contains id do
        let remainSec := epoch + delay - now
        let runAtMs := if remainSec > 0 then mono + remainSec.toNat * 1000 else mono
        let attempts := (attemptsOf.filter (·.1 == id)).getLast?.map (·.2) |>.getD 0
        q.tasks.modify (· ++ [{ task with runAtMs, attempts }])
        recovered := recovered + 1
    q.nextId.modify (max · (maxId + 1))
    return recovered

end Queue

end Svc.Sched
