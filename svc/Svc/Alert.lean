import Net.Socket
import Sys.Process

/-!
# Svc.Alert — 告警規則/評估/通知（leanux v1.9 監控棧）

規則格式（區塊式，`#` 註解、空行忽略）：

```
alert HighCpu
  expr: cpu_usage > 90 for 5m
  severity: critical
  labels: team=infra, host=web1
  hysteresis: 5
  repeat: 1h
  sink: log:/var/log/leanux-alerts.log
  sink: webhook:http://127.0.0.1:9093/hook
  sink: exec:/usr/local/bin/notify --channel ops
```

單行簡寫（無 sink，預設 severity=warning）：

```
alert HighMem mem_usage >= 85.5 for 2m severity=critical labels team=infra,host=web1 hysteresis=2 repeat=30m
```

- 運算子：`> >= < <= == !=`；duration：`30s 5m 1h 1d`（裸數字 = 秒）。
- 狀態機（純函數 `step`）：inactive →（breach 持續 `for`）→ pending →
  firing →（跌出 hysteresis 帶）→ resolved → inactive。
  `for 0s` 直接 firing；firing 期間每 `repeat` 秒發 reminder 事件；
  樣本缺失（metric 不在 samples）維持原狀態（stale，不誤報也不誤解除）。
- hysteresis：`>` 規則 firing 後須 `value <= threshold - hysteresis`
  才 resolved（`<` 對稱）；帶內（不 breach 也不 resolved）維持 firing，
  避免閾值附近抖動反覆通知。`==`/`!=` 不套 hysteresis。
- silence：時間窗 + matcher（metric 名或 `*`、label 子集、最低 severity）
  內事件標 `suppressed`，狀態仍照常轉移，只是不通知。
- inhibit：高 severity 告警 firing 時，壓制同 `equalLabels` 值相同的
  低 severity 事件（Alertmanager 式基本版）。
- sinks（IO `deliver`）：log 檔 append JSON 行、webhook HTTP POST JSON
  （僅 `http://`，無 TLS——需要 TLS 時請經本機反向代理）、exec 命令
  （argv 以空白切分、不經 shell，事件欄位經 `ALERT_*` 環境變數傳入）。
  suppressed 事件一律跳過。
- 時間一律 epoch 秒（Int），由呼叫端傳入，純核心不讀時鐘。
-/

namespace Svc.Alert

/-! ## 基本型別 -/

inductive Severity where
  | info | warning | critical
deriving Repr, DecidableEq, Inhabited

namespace Severity
def rank : Severity → Nat
  | .info => 0 | .warning => 1 | .critical => 2
def toString : Severity → String
  | .info => "info" | .warning => "warning" | .critical => "critical"
def parse? : String → Option Severity
  | "info" => some .info
  | "warning" | "warn" => some .warning
  | "critical" | "crit" => some .critical
  | _ => none
instance : ToString Severity := ⟨toString⟩
end Severity

inductive Op where
  | gt | ge | lt | le | eq | ne
deriving Repr, DecidableEq, Inhabited

namespace Op
def toString : Op → String
  | .gt => ">" | .ge => ">=" | .lt => "<" | .le => "<=" | .eq => "==" | .ne => "!="
def parse? : String → Option Op
  | ">" => some .gt | ">=" => some .ge | "<" => some .lt | "<=" => some .le
  | "==" | "=" => some .eq | "!=" => some .ne
  | _ => none
instance : ToString Op := ⟨toString⟩
end Op

/-- 通知 sink。 -/
inductive Sink where
  | log (path : String)
  | webhook (url : String)
  | exec (argv : List String)
deriving Repr, DecidableEq, Inhabited

structure Rule where
  name : String
  metric : String
  op : Op
  threshold : Float
  forSec : Nat := 0
  severity : Severity := .warning
  labels : List (String × String) := []
  hysteresis : Float := 0.0
  repeatSec : Nat := 0          -- 0 = firing 期間不重複通知
  sinks : List Sink := []
deriving Repr, Inhabited

namespace Rule
def label? (r : Rule) (k : String) : Option String :=
  (r.labels.find? (·.1 == k)).map (·.2)
end Rule

/-! ## 解析（純函數） -/

/-- 十進位 Float 解析（支援負號、小數、指數），失敗回 none。 -/
def parseFloat? (s : String) : Option Float := do
  let s := s.trimAscii.toString
  if s.isEmpty then none else
  let (neg, body) := if s.startsWith "-" then (true, (s.drop 1).toString)
                     else if s.startsWith "+" then (false, (s.drop 1).toString)
                     else (false, s)
  let (mant, expo) := match body.splitOn "e" with
    | [m] => (m, 0)
    | [m, e] => (m, e.toInt?.getD 0)
    | _ => match body.splitOn "E" with
           | [m] => (m, 0)
           | [m, e] => (m, e.toInt?.getD 0)
           | _ => ("", 0)
  if mant.isEmpty then none else
  let val ← match mant.splitOn "." with
    | [i] => i.toNat?.map (·.toFloat)
    | [i, f] =>
        (if i.isEmpty then some 0 else i.toNat?).bind fun iv =>
        (if f.isEmpty then some 0 else f.toNat?).map fun fv =>
          iv.toFloat + fv.toFloat / (10.0 ^ f.length.toFloat)
    | _ => none
  let scaled := val * (10.0 ^ expo.toFloat)
  return if neg then -scaled else scaled

/-- duration 解析：`30s`/`5m`/`1h`/`1d`/裸數字（秒）。 -/
def parseDuration? (s : String) : Option Nat :=
  let s := s.trimAscii.toString
  let suffix (u : String) (mult : Nat) : Option Nat :=
    if s.endsWith u then ((s.dropEnd u.length).toString).toNat?.map (· * mult)
    else none
  suffix "d" 86400 <|> suffix "h" 3600 <|> suffix "m" 60 <|> suffix "s" 1
    <|> s.toNat?

/-- `k=v,k2=v2` label 解析（空白容忍）。 -/
def parseLabels? (s : String) : Option (List (String × String)) :=
  let parts := (s.splitOn ",").map (·.trimAscii.toString) |>.filter (!·.isEmpty)
  parts.foldlM (fun acc p => match p.splitOn "=" with
    | [k, v] =>
        let k := k.trimAscii.toString
        if k.isEmpty then none else some (acc ++ [(k, v.trimAscii.toString)])
    | _ => none) []

/-- sink 解析：`log:<path>` / `webhook:<url>` / `exec:<argv...>`。 -/
def parseSink? (s : String) : Option Sink :=
  let s := s.trimAscii.toString
  if s.startsWith "log:" then
    let p := ((s.drop 4).toString).trimAscii.toString
    if p.isEmpty then none else some (.log p)
  else if s.startsWith "webhook:" then
    let u := ((s.drop 8).toString).trimAscii.toString
    if u.startsWith "http://" then some (.webhook u) else none
  else if s.startsWith "exec:" then
    let argv := (((s.drop 5).toString).splitOn " ").filter (!·.isEmpty)
    if argv.isEmpty then none else some (.exec argv)
  else none

private def isMetricChar (c : Char) : Bool :=
  c.isAlphanum || c == '_' || c == '.' || c == ':' || c == '-'

/-- 解析 expr：`<metric> <op> <threshold> [for <duration>]`。 -/
def parseExpr? (s : String) :
    Option (String × Op × Float × Nat) := do
  let toks := (s.splitOn " ").map (·.trimAscii.toString) |>.filter (!·.isEmpty)
  match toks with
  | [metric, opS, thrS] =>
      if metric.all isMetricChar && !metric.isEmpty then
        return (metric, ← Op.parse? opS, ← parseFloat? thrS, 0)
      else none
  | [metric, opS, thrS, "for", durS] =>
      if metric.all isMetricChar && !metric.isEmpty then
        return (metric, ← Op.parse? opS, ← parseFloat? thrS, ← parseDuration? durS)
      else none
  | _ => none

/-- 單行簡寫：
    `alert <Name> <metric> <op> <thr> [for <dur>] [severity=..] [labels k=v,..]
     [hysteresis=<f>] [repeat=<dur>]` -/
private def parseRuleOpts : Rule → List String → Option Rule
  | rule, [] => some rule
  | rule, t :: rest =>
      if t.startsWith "severity=" then
        (Severity.parse? (t.drop 9).toString).bind fun sev =>
          parseRuleOpts { rule with severity := sev } rest
      else if t.startsWith "hysteresis=" then
        (parseFloat? (t.drop 11).toString).bind fun h =>
          parseRuleOpts { rule with hysteresis := h } rest
      else if t.startsWith "repeat=" then
        (parseDuration? (t.drop 7).toString).bind fun d =>
          parseRuleOpts { rule with repeatSec := d } rest
      else if t == "labels" then
        match rest with
        | v :: rest' =>
            (parseLabels? v).bind fun ls =>
              parseRuleOpts { rule with labels := ls } rest'
        | [] => none
      else none

def parseRuleLine? (line : String) : Option Rule := do
  let toks := (line.splitOn " ").map (·.trimAscii.toString) |>.filter (!·.isEmpty)
  match toks with
  | "alert" :: name :: rest =>
      -- expr 部分取到第一個 key= / labels token 為止
      let isOpt (t : String) : Bool :=
        t.startsWith "severity=" || t.startsWith "hysteresis=" ||
        t.startsWith "repeat=" || t == "labels"
      let exprToks := rest.takeWhile (fun t => !isOpt t)
      let optToks := rest.drop exprToks.length
      let (metric, op, thr, forSec) ← parseExpr? (" ".intercalate exprToks)
      parseRuleOpts { name, metric, op, threshold := thr, forSec } optToks
  | _ => none

/-- 區塊式規則檔解析。多條規則以 `alert <Name>` 開頭；
    欄位行 `key: value`（expr/severity/labels/hysteresis/repeat/sink，
    sink 可多行）。錯誤回 `Except.error` 含行號。 -/
def parseRules (text : String) : Except String (List Rule) := do
  let lines := text.splitOn "\n"
  let mut rules : List Rule := []
  let mut cur : Option Rule := none
  let mut hasExpr := false
  let mut lineNo := 0
  for raw in lines do
    lineNo := lineNo + 1
    let line := raw.trimAscii.toString
    if line.isEmpty || line.startsWith "#" then
      continue
    if line.startsWith "alert " then
      -- 先收尾前一條
      if let some r := cur then
        if !hasExpr then
          throw s!"第 {lineNo} 行：規則 {r.name} 缺 expr"
        rules := rules ++ [r]
      let rest := ((line.drop 6).toString).trimAscii.toString
      -- 單行簡寫：alert 後還有 expr token
      if rest.contains " " then
        match parseRuleLine? line with
        | some r => rules := rules ++ [r]; cur := none; hasExpr := false
        | none => throw s!"第 {lineNo} 行：規則行解析失敗：{line}"
      else if rest.isEmpty then
        throw s!"第 {lineNo} 行：alert 缺名稱"
      else
        cur := some { name := rest, metric := "", op := .gt, threshold := 0.0 }
        hasExpr := false
    else
      match cur with
      | none => throw s!"第 {lineNo} 行：欄位不在 alert 區塊內：{line}"
      | some r =>
          match line.splitOn ":" with
          | key :: restParts =>
              let key := key.trimAscii.toString
              let value := (":".intercalate restParts).trimAscii.toString
              match key with
              | "expr" =>
                  match parseExpr? value with
                  | some (metric, op, thr, forSec) =>
                      cur := some { r with metric, op, threshold := thr, forSec }
                      hasExpr := true
                  | none => throw s!"第 {lineNo} 行：expr 解析失敗：{value}"
              | "severity" =>
                  match Severity.parse? value with
                  | some sev => cur := some { r with severity := sev }
                  | none => throw s!"第 {lineNo} 行：severity 不明：{value}"
              | "labels" =>
                  match parseLabels? value with
                  | some ls => cur := some { r with labels := ls }
                  | none => throw s!"第 {lineNo} 行：labels 解析失敗：{value}"
              | "hysteresis" =>
                  match parseFloat? value with
                  | some h => cur := some { r with hysteresis := h }
                  | none => throw s!"第 {lineNo} 行：hysteresis 非數字：{value}"
              | "repeat" =>
                  match parseDuration? value with
                  | some d => cur := some { r with repeatSec := d }
                  | none => throw s!"第 {lineNo} 行：repeat 解析失敗：{value}"
              | "sink" =>
                  match parseSink? value with
                  | some sk => cur := some { r with sinks := r.sinks ++ [sk] }
                  | none => throw s!"第 {lineNo} 行：sink 解析失敗：{value}"
              | _ => throw s!"第 {lineNo} 行：未知欄位 {key}"
          | [] => throw s!"第 {lineNo} 行：無法解析：{line}"
  if let some r := cur then
    if !hasExpr then
      throw s!"規則 {r.name} 缺 expr"
    rules := rules ++ [r]
  -- 名稱不可重複
  let names := rules.map (·.name)
  if names.length != (names.foldl (fun acc n => if acc.contains n then acc else acc ++ [n]) []).length then
    throw "規則名稱重複"
  return rules

/-! ## 狀態機（純核心） -/

inductive Phase where
  | inactive | pending | firing | resolved
deriving Repr, DecidableEq, Inhabited

structure AlertState where
  phase : Phase := .inactive
  since : Int := 0               -- 進入目前 phase 的 epoch 秒
  lastNotify : Option Int := none
deriving Repr, DecidableEq, Inhabited

inductive EventKind where
  | fired | reminder | resolved
deriving Repr, DecidableEq, Inhabited

namespace EventKind
def toString : EventKind → String
  | .fired => "firing" | .reminder => "reminder" | .resolved => "resolved"
instance : ToString EventKind := ⟨toString⟩
end EventKind

structure Event where
  rule : String
  metric : String
  kind : EventKind
  severity : Severity
  labels : List (String × String)
  value : Float
  threshold : Float
  ts : Int
  suppressed : Bool := false
  suppressReason : String := ""
deriving Repr, Inhabited

/-- 值是否違反規則（breach）。 -/
def breaches (r : Rule) (v : Float) : Bool :=
  match r.op with
  | .gt => v > r.threshold
  | .ge => v >= r.threshold
  | .lt => v < r.threshold
  | .le => v <= r.threshold
  | .eq => v == r.threshold
  | .ne => v != r.threshold

/-- 值是否已離開 hysteresis 帶（可 resolved）。
    `>`：`v <= thr - hyst`；`<`：`v >= thr + hyst`；`==`/`!=`：不 breach 即 resolved。 -/
def clears (r : Rule) (v : Float) : Bool :=
  match r.op with
  | .gt | .ge => v <= r.threshold - r.hysteresis
  | .lt | .le => v >= r.threshold + r.hysteresis
  | .eq | .ne => !breaches r v

private def mkEvent (r : Rule) (kind : EventKind) (now : Int) (v : Float) : Event :=
  { rule := r.name, metric := r.metric, kind, severity := r.severity,
    labels := r.labels, value := v, threshold := r.threshold, ts := now }

/-- 單條規則一步評估。`v = none`（樣本缺失）維持原狀態、無事件。 -/
def step (r : Rule) (s : AlertState) (now : Int) (v : Option Float) :
    AlertState × List Event :=
  match v with
  | none => (s, [])
  | some val =>
    let breach := breaches r val
    match s.phase with
    | .inactive | .resolved =>
        if breach then
          if r.forSec == 0 then
            ({ phase := .firing, since := now, lastNotify := some now },
             [mkEvent r .fired now val])
          else
            ({ phase := .pending, since := now, lastNotify := s.lastNotify }, [])
        else
          ({ phase := .inactive, since := s.since, lastNotify := s.lastNotify }, [])
    | .pending =>
        if !breach then
          ({ phase := .inactive, since := now, lastNotify := s.lastNotify }, [])
        else if now - s.since >= (r.forSec : Int) then
          ({ phase := .firing, since := now, lastNotify := some now },
           [mkEvent r .fired now val])
        else (s, [])
    | .firing =>
        if clears r val then
          ({ phase := .resolved, since := now, lastNotify := some now },
           [mkEvent r .resolved now val])
        else if breach && r.repeatSec > 0 &&
            (match s.lastNotify with
             | some t => now - t >= (r.repeatSec : Int)
             | none => true) then
          ({ s with lastNotify := some now }, [mkEvent r .reminder now val])
        else (s, [])

/-! ## silence / inhibit -/

structure Silence where
  metric : String := "*"              -- "*" = 全部 metric
  labels : List (String × String) := []  -- 須為事件 labels 的子集
  minSeverity : Severity := .info
  startsAt : Int
  endsAt : Int                        -- [startsAt, endsAt)
  comment : String := ""
deriving Repr, Inhabited

def Silence.matches (sil : Silence) (e : Event) : Bool :=
  sil.startsAt <= e.ts && e.ts < sil.endsAt &&
  (sil.metric == "*" || sil.metric == e.metric) &&
  e.severity.rank >= sil.minSeverity.rank &&
  sil.labels.all fun (k, v) => e.labels.any fun (k2, v2) => k == k2 && v == v2

/-- inhibit：source severity 的 firing 告警壓制 target severity 事件，
    條件為 `equalLabels` 各鍵在兩條規則 labels 中值相同（皆須存在）。 -/
structure Inhibit where
  source : Severity := .critical
  target : Severity := .warning
  equalLabels : List String := ["host"]
deriving Repr, Inhabited

/-! ## Engine -/

structure Engine where
  rules : List Rule
  states : List AlertState
  silences : List Silence := []
  inhibits : List Inhibit := []
deriving Inhabited

namespace Engine

def create (rules : List Rule) (silences : List Silence := [])
    (inhibits : List Inhibit := []) : Engine :=
  { rules, states := rules.map (fun _ => {}), silences, inhibits }

def addSilence (e : Engine) (sil : Silence) : Engine :=
  { e with silences := e.silences ++ [sil] }

/-- 目前 firing 中的 (rule, state)。 -/
def firing (e : Engine) : List (Rule × AlertState) :=
  (e.rules.zip e.states).filter (fun (_, s) => s.phase == .firing)

private def inhibitedBy (e : Engine) (ev : Event) : Option String :=
  -- 以評估後 firing 集合判斷；來源規則本身的事件不被自己壓制
  e.inhibits.findSome? fun inh =>
    if ev.severity != inh.target then none
    else
      (e.firing.find? fun (src, _) =>
        src.severity == inh.source && src.name != ev.rule &&
        inh.equalLabels.all fun k =>
          match src.label? k, ev.labels.find? (·.1 == k) with
          | some a, some (_, b) => a == b
          | _, _ => false).map fun (src, _) => src.name

/-- 一輪評估：samples 為 (metric, value)；回新 engine 與事件
    （含 suppressed 標記，呼叫端/`deliver` 跳過 suppressed）。 -/
def eval (e : Engine) (now : Int) (samples : List (String × Float)) :
    Engine × List Event :=
  let stepped := (e.rules.zip e.states).map fun (r, s) =>
    step r s now ((samples.find? (fun p : String × Float => p.1 == r.metric)).map Prod.snd)
  let e' := { e with states := stepped.map (·.1) }
  let rawEvents := stepped.flatMap (·.2)
  let events := rawEvents.map fun ev =>
    match e.silences.find? (·.matches ev) with
    | some sil =>
        { ev with suppressed := true,
                  suppressReason := s!"silence: {sil.comment}" }
    | none =>
        match e'.inhibitedBy ev with
        | some src =>
            { ev with suppressed := true,
                      suppressReason := s!"inhibited by {src}" }
        | none => ev
  (e', events)

end Engine

/-! ## 定理（純核心性質） -/

/-- 樣本缺失：狀態不變、無事件。 -/
theorem step_none (r : Rule) (s : AlertState) (now : Int) :
    step r s now none = (s, []) := rfl

/-- inactive 且不 breach：維持 inactive、無事件。 -/
theorem step_inactive_no_breach (r : Rule) (s : AlertState) (now : Int)
    (v : Float) (hphase : s.phase = .inactive) (h : breaches r v = false) :
    (step r s now (some v)).1.phase = .inactive ∧
    (step r s now (some v)).2 = [] := by
  unfold step
  rw [hphase]
  simp [h]

/-- pending 未滿 `for` 持續時間：不 firing、無事件。 -/
theorem step_pending_not_due (r : Rule) (s : AlertState) (now : Int)
    (v : Float) (hphase : s.phase = .pending) (h : breaches r v = true)
    (hdue : ¬ (now - s.since >= (r.forSec : Int))) :
    step r s now (some v) = (s, []) := by
  unfold step
  rw [hphase]
  simp [h, hdue]

/-- pending 滿 `for` 且仍 breach：轉 firing 並發 fired 事件。 -/
theorem step_pending_due_fires (r : Rule) (s : AlertState) (now : Int)
    (v : Float) (hphase : s.phase = .pending) (h : breaches r v = true)
    (hdue : now - s.since >= (r.forSec : Int)) :
    (step r s now (some v)).1.phase = .firing ∧
    ((step r s now (some v)).2.map (·.kind)) = [.fired] := by
  unfold step
  rw [hphase]
  simp [h, hdue, mkEvent]

/-- firing 且 clears：轉 resolved 並發 resolved 事件。 -/
theorem step_firing_clears (r : Rule) (s : AlertState) (now : Int)
    (v : Float) (hphase : s.phase = .firing) (h : clears r v = true) :
    (step r s now (some v)).1.phase = .resolved ∧
    ((step r s now (some v)).2.map (·.kind)) = [.resolved] := by
  unfold step
  rw [hphase]
  simp [h, mkEvent]

/-- firing 且在 hysteresis 帶內（不 clears、不 breach）：維持 firing、無事件。 -/
theorem step_firing_in_band (r : Rule) (s : AlertState) (now : Int)
    (v : Float) (hphase : s.phase = .firing)
    (hc : clears r v = false) (hb : breaches r v = false) :
    step r s now (some v) = (s, []) := by
  unfold step
  rw [hphase]
  simp [hc, hb]

/-- silence 命中時事件必 suppressed（Engine.eval 後處理）：
    未 suppressed 的事件不可能被任何 silence 命中。 -/
theorem eval_silenced_suppressed (e : Engine) (now : Int)
    (samples : List (String × Float)) (ev : Event)
    (h : ev ∈ (e.eval now samples).2) (hsup : ev.suppressed = false) :
    ∀ sil ∈ e.silences, sil.matches ev = false := by
  intro sil hsil
  rcases Bool.eq_false_or_eq_true (sil.matches ev) with hmatch | hmatch
  · exfalso
    unfold Engine.eval at h
    simp only [List.mem_map] at h
    obtain ⟨raw, _, hraw⟩ := h
    have hfields : raw.ts = ev.ts ∧ raw.metric = ev.metric ∧
        raw.severity = ev.severity ∧ raw.labels = ev.labels := by
      rw [← hraw]
      split
      · simp
      · split <;> simp
    have hmatchRaw : sil.matches raw = true := by
      unfold Silence.matches at hmatch ⊢
      rw [hfields.1, hfields.2.1, hfields.2.2.1, hfields.2.2.2]
      exact hmatch
    rw [← hraw] at hsup
    split at hsup
    · simp at hsup
    · rename_i hfind
      rw [List.find?_eq_none] at hfind
      exact absurd hmatchRaw (hfind sil hsil)
  · exact hmatch

/-- duration 解析範例（可執行驗證）。 -/
example : parseDuration? "5m" = some 300 := by native_decide
example : parseDuration? "1h" = some 3600 := by native_decide
example : parseDuration? "45" = some 45 := by native_decide
example : parseDuration? "5x" = none := by native_decide

/-! ## 通知 sinks（IO） -/

private def jsonEscape (s : String) : String :=
  s.foldl (fun acc c => acc ++ match c with
    | '"' => "\\\""
    | '\\' => "\\\\"
    | '\n' => "\\n"
    | '\r' => "\\r"
    | '\t' => "\\t"
    | c => if c.toNat < 0x20 then s!"\\u{c.toNat}" else String.singleton c) ""

/-- 事件 JSON（log 行 / webhook body 共用）。 -/
def eventJson (e : Event) : String :=
  let labels := ",".intercalate (e.labels.map fun (k, v) =>
    s!"\"{jsonEscape k}\":\"{jsonEscape v}\"")
  "{" ++
  s!"\"alert\":\"{jsonEscape e.rule}\",\"metric\":\"{jsonEscape e.metric}\"," ++
  s!"\"status\":\"{e.kind}\",\"severity\":\"{e.severity}\"," ++
  s!"\"value\":{e.value},\"threshold\":{e.threshold},\"at\":{e.ts}," ++
  s!"\"labels\":\{{labels}}}" ++ "}"

/-- 解析 `http://host[:port][/path]`。 -/
def parseHttpUrl? (url : String) : Option (String × Nat × String) := do
  if !url.startsWith "http://" then none else
  let rest := (url.drop 7).toString
  let (hostPort, path) := match rest.splitOn "/" with
    | hp :: ps => (hp, "/" ++ "/".intercalate ps)
    | [] => (rest, "/")
  if hostPort.isEmpty then none else
  match hostPort.splitOn ":" with
  | [host] => if host.isEmpty then none else some (host, 80, path)
  | [host, portS] =>
      if host.isEmpty then none else
      portS.toNat?.map fun p => (host, p, path)
  | _ => none

private def deliverWebhook (url : String) (e : Event) : IO Unit := do
  match parseHttpUrl? url with
  | none => throw (IO.userError s!"webhook URL 解析失敗（僅支援 http://）：{url}")
  | some (host, port, path) =>
      let body := eventJson e
      let req := s!"POST {path} HTTP/1.1\r\nHost: {host}:{port}\r\n" ++
        "Content-Type: application/json\r\n" ++
        s!"Content-Length: {body.toUTF8.size}\r\nConnection: close\r\n\r\n" ++ body
      let conn ← Net.tcpConnect host port
      try
        let _ ← conn.sendStr req
        let resp ← conn.recvAll
        let text := String.fromUTF8? resp |>.getD ""
        let statusLine := (text.splitOn "\r\n").head?.getD ""
        let code := ((statusLine.splitOn " ")[1]?.getD "0").toNat?.getD 0
        if code < 200 || code >= 300 then
          throw (IO.userError s!"webhook {url} 回應 {statusLine}")
      finally
        try conn.close catch _ => pure ()

private def deliverExec (argv : List String) (e : Event) : IO Unit := do
  match argv with
  | [] => throw (IO.userError "exec sink argv 為空")
  | cmd :: args =>
      let out ← IO.Process.output {
        cmd, args := args.toArray,
        env := #[("ALERT_NAME", some e.rule),
                 ("ALERT_METRIC", some e.metric),
                 ("ALERT_STATUS", some e.kind.toString),
                 ("ALERT_SEVERITY", some e.severity.toString),
                 ("ALERT_VALUE", some (toString e.value)),
                 ("ALERT_THRESHOLD", some (toString e.threshold)),
                 ("ALERT_AT", some (toString e.ts)),
                 ("ALERT_JSON", some (eventJson e))] }
      if out.exitCode != 0 then
        throw (IO.userError
          s!"exec sink {cmd} exit {out.exitCode}：{out.stderr.trimAscii.toString}")

/-- 把事件送到單一 sink。suppressed 事件直接跳過（回 ok）。 -/
def deliverTo (sink : Sink) (e : Event) : IO Unit := do
  if e.suppressed then return
  match sink with
  | .log path =>
      IO.FS.withFile path .append fun h => h.putStrLn (eventJson e)
  | .webhook url => deliverWebhook url e
  | .exec argv => deliverExec argv e

/-- 把事件送到一組 sinks；逐一嘗試、收集錯誤（不因單一 sink 失敗中斷）。
    回錯誤訊息清單（空 = 全部成功或 suppressed）。 -/
def deliver (sinks : List Sink) (e : Event) : IO (List String) := do
  let mut errs : List String := []
  for sink in sinks do
    try deliverTo sink e
    catch ex => errs := errs ++ [toString ex]
  return errs

/-- 依規則 sinks 派送一輪事件；回全部錯誤訊息。 -/
def notifyAll (rules : List Rule) (events : List Event) : IO (List String) := do
  let mut errs : List String := []
  for e in events do
    match rules.find? (·.name == e.rule) with
    | some r => errs := errs ++ (← deliver r.sinks e)
    | none => errs := errs ++ [s!"事件規則不存在：{e.rule}"]
  return errs

end Svc.Alert
