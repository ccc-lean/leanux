import Tools.Regex
import Tools.Extra

/-!
# Tools.Script — sed / awk / crontab 純函數子集

sed：`s/pat/repl/[g]`（regex 用 Tools.Regex，& 展開）、`p`、`d`、
行址（N、N,M、$、/regex/，可加 ! 否定）、`-n` 抑制自動列印、
多命令以 `;` 分隔。
awk：`pattern { action }` 與 `{ action }`；pattern 為 /regex/ 或
`$N == "str"` / `$N ~ /re/` / `NR == n` 子集；action 為
`print`、`print $1, $NF, NR, "字面"`、`print $0`；-F 分隔符。
crontab：5 欄位驗證（*、清單、範圍、步進、JAN/MON 名稱）、
下次執行時間（UTC，dom/dow OR 語意）。
-/


namespace Tools

private def trimS (s : String) : String := s.trimAscii.toString
private def dedupNat (xs : List Nat) : List Nat :=
  xs.foldl (fun acc x => if acc.contains x then acc else acc ++ [x]) []
private def trimLeftS (s : String) : String :=
  String.ofList (s.toList.dropWhile (fun c => c == ' ' || c == '\t'))

/-! ## sed -/

inductive SedAddr where
  | none
  | line (n : Nat)
  | last
  | regex (re : Regex)
  | range (a b : SedAddr)
deriving Repr, Inhabited

inductive SedCmd where
  | subst (addr : SedAddr) (neg : Bool) (re : Regex) (repl : String) (global : Bool)
  | print (addr : SedAddr) (neg : Bool)
  | delete (addr : SedAddr) (neg : Bool)
deriving Repr, Inhabited

/-- 切 sed 命令清單（; 分隔，但 s/// 內與 /regex/ 內的 ; 不切）。 -/
private def splitSedCmds (s : String) : List String := Id.run do
  let mut out : List String := []
  let mut cur : List Char := []
  let mut rest := s.toList
  while !rest.isEmpty do
    match rest with
    | 's' :: d :: tl =>
      if cur.all (fun c => c == ' ' || c == '\t') && !d.isAlphanum && d != ' ' then
        -- s<delim>...<delim>...<delim>flags 整段吞入
        cur := cur ++ ['s', d]
        rest := tl
        let mut delims := 0
        while delims < 2 && !rest.isEmpty do
          match rest with
          | '\\' :: c :: tl2 => cur := cur ++ ['\\', c]; rest := tl2
          | c :: tl2 =>
            cur := cur ++ [c]; rest := tl2
            if c == d then delims := delims + 1
          | [] => rest := []
        -- flags
        while !rest.isEmpty && (rest.head!.isAlpha || rest.head!.isDigit) do
          cur := cur ++ [rest.head!]; rest := rest.tail
      else
        cur := cur ++ ['s']; rest := d :: tl
    | '/' :: tl =>
      if cur.all (fun c => c == ' ' || c == '\t' || c == ',' || c.isDigit || c == '$' || c == '!') then
        cur := cur ++ ['/']; rest := tl
        let mut closed := false
        while !closed && !rest.isEmpty do
          match rest with
          | '\\' :: c :: tl2 => cur := cur ++ ['\\', c]; rest := tl2
          | '/' :: tl2 => cur := cur ++ ['/']; rest := tl2; closed := true
          | c :: tl2 => cur := cur ++ [c]; rest := tl2
          | [] => rest := []
      else
        cur := cur ++ ['/']; rest := tl
    | ';' :: tl => out := out ++ [String.ofList cur]; cur := []; rest := tl
    | c :: tl => cur := cur ++ [c]; rest := tl
    | [] => rest := []
  if !cur.isEmpty then out := out ++ [String.ofList cur]
  return out.map (fun s => trimS s) |>.filter (fun s => !s.isEmpty)

/-- 解析單一行址前綴，回 (addr, 剩餘)。 -/
private partial def parseSedAddr (s : String) : Except String (SedAddr × String) := do
  let s := trimLeftS s
  if s.startsWith "/" then
    -- /regex/（\/ 跳脫）
    let mut pat : List Char := []
    let mut rest := s.toList.drop 1
    let mut closed := false
    while !closed do
      match rest with
      | [] => throw "sed: /regex/ 未結束"
      | '\\' :: '/' :: tl => pat := pat ++ ['/']; rest := tl
      | '\\' :: c :: tl => pat := pat ++ ['\\', c]; rest := tl
      | '/' :: tl => rest := tl; closed := true
      | c :: tl => pat := pat ++ [c]; rest := tl
    let re ← Regex.parse (String.ofList pat)
    return (.regex re, String.ofList rest)
  else if s.startsWith "$" then
    return (.last, (s.drop 1).toString)
  else
    let digits := s.toList.takeWhile Char.isDigit
    if digits.isEmpty then return (.none, s)
    else return (.line (String.ofList digits).toNat!, String.ofList (s.toList.drop digits.length))

/-- 解析一個 sed 命令。 -/
private def parseSedCmd (s : String) : Except String SedCmd := do
  let (a1, rest) ← parseSedAddr s
  let (addr, rest) ←
    if (trimLeftS rest).startsWith "," then
      let (a2, rest2) ← parseSedAddr (((trimLeftS rest).drop 1).toString)
      pure (SedAddr.range a1 a2, rest2)
    else pure (a1, rest)
  let rest := trimLeftS rest
  let (neg, rest) := if rest.startsWith "!" then (true, trimLeftS (rest.drop 1).toString)
                     else (false, rest)
  match rest.toList with
  | ['p'] => return .print addr neg
  | ['d'] => return .delete addr neg
  | 's' :: d :: tl =>
    -- s<delim>pat<delim>repl<delim>flags
    let mut parts : List (List Char) := []
    let mut cur : List Char := []
    let mut rest := tl
    let mut delims := 0
    while delims < 2 do
      match rest with
      | [] => throw "sed: s 命令未結束"
      | '\\' :: c :: tl2 =>
        if c == d then cur := cur ++ [d]
        else cur := cur ++ ['\\', c]
        rest := tl2
      | c :: tl2 =>
        if c == d then parts := parts ++ [cur]; cur := []; delims := delims + 1
        else cur := cur ++ [c]
        rest := tl2
    let flags := String.ofList rest
    match parts with
    | [pat, repl] =>
      let re ← Regex.parse (String.ofList pat)
      return .subst addr neg re (String.ofList repl) (flags.contains 'g')
    | _ => throw "sed: s 命令格式錯誤"
  | _ => throw s!"sed: 不支援的命令 {s}"

/-- 解析 sed script（; 分隔多命令）。 -/
def parseSed (script : String) : Except String (List SedCmd) :=
  (splitSedCmds script).mapM parseSedCmd

/-- 行址是否命中（range 需狀態，於 sedRun 內處理；此處 range 回 false）。 -/
private def addrMatch (addr : SedAddr) (lineNo total : Nat) (line : String) : Bool :=
  match addr with
  | .none => true
  | .line n => lineNo == n
  | .last => lineNo == total
  | .regex re => re.isMatch line
  | .range _ _ => false

/-- 執行 sed：輸入行清單 → 輸出行清單。range 以 inRange 狀態追蹤。 -/
def sedRun (cmds : List SedCmd) (suppress : Bool) (lines : List String) : List String := Id.run do
  let total := lines.length
  let mut out : List String := []
  let mut inRange : Array Bool := Array.replicate cmds.length false
  for (line, idx) in lines.zipIdx do
    let lineNo := idx + 1
    let mut cur := line
    let mut deleted := false
    let mut printed : List String := []
    for (cmd, ci) in cmds.zipIdx do
      if !deleted then
        let (addr, neg) := match cmd with
          | .subst a n _ _ _ => (a, n) | .print a n => (a, n) | .delete a n => (a, n)
        let (hit, inRange') : Bool × Array Bool := match addr with
          | .range a b =>
            if inRange[ci]! then
              (true, if addrMatch b lineNo total cur
                then inRange.set! ci false else inRange)
            else if addrMatch a lineNo total cur then
              (true, inRange.set! ci true)
            else (false, inRange)
          | _ => (addrMatch addr lineNo total cur, inRange)
        inRange := inRange'
        if hit != neg then
          match cmd with
          | .subst _ _ re repl global =>
            cur := if global then re.replaceAll repl cur else re.replaceFirst repl cur
          | .print _ _ => printed := printed ++ [cur]
          | .delete _ _ => deleted := true
    if !deleted then
      out := out ++ printed
      if !suppress then out := out ++ [cur]
    else
      out := out ++ printed
  return out

/-! ## awk -/

inductive AwkPattern where
  | always
  | regex (re : Regex)
  | fieldEq (field : Nat) (value : String)     -- $N == "str"（field 0 = $0）
  | fieldMatch (field : Nat) (re : Regex)      -- $N ~ /re/
  | nrEq (n : Nat)
deriving Repr, Inhabited

inductive AwkExpr where
  | field (n : Nat)        -- $n（0 = $0，Nat.maxValue 表示 $NF 以 nf 旗標處理）
  | nf
  | nr
  | literal (s : String)
deriving Repr, Inhabited

structure AwkRule where
  pattern : AwkPattern
  prints : List AwkExpr     -- 空 = print $0
deriving Repr, Inhabited

/-- 切 awk 欄位：預設空白連續切分；指定 sep 字元則單字元切分。 -/
def awkFields (sep : Option Char) (line : String) : List String :=
  match sep with
  | some c => line.splitOn (String.ofList [c])
  | none =>
    let rec go : List Char → List Char → List String → List String
      | [], cur, acc => if cur.isEmpty then acc else acc ++ [String.ofList cur.reverse]
      | c :: tl, cur, acc =>
        if c == ' ' || c == '\t' then
          if cur.isEmpty then go tl [] acc
          else go tl [] (acc ++ [String.ofList cur.reverse])
        else go tl (c :: cur) acc
    go line.toList [] []

private def parseAwkExpr (s : String) : Except String AwkExpr :=
  let s := trimS s
  if s == "NR" then .ok .nr
  else if s == "$NF" then .ok .nf
  else if s.startsWith "$" then
    match (s.drop 1).toNat? with
    | some n => .ok (.field n)
    | none => .error s!"awk: 不支援的欄位 {s}"
  else if s.startsWith "\"" && s.endsWith "\"" && s.length >= 2 then
    .ok (.literal ((s.drop 1).dropRight 1).toString)
  else .error s!"awk: 不支援的運算式 {s}"

/-- 解析 awk program：[pattern] { print ... } 可多條（} 後接下一條）。 -/
partial def parseAwk (prog : String) : Except String (List AwkRule) := do
  let mut rest := trimS prog
  let mut rules : List AwkRule := []
  while !rest.isEmpty do
    -- pattern 部分：{ 之前
    let braceIdx := rest.toList.findIdx? (· == '{')
    match braceIdx with
    | none =>
      -- 無 action：pattern 本身即 print $0
      let pat ← parseAwkPattern rest
      rules := rules ++ [{ pattern := pat, prints := [] }]
      rest := ""
    | some bi =>
      let patStr := (String.ofList (rest.toList.take bi)).trimAscii.toString
      let after := String.ofList (rest.toList.drop (bi + 1))
      let closeIdx := after.toList.findIdx? (· == '}')
      match closeIdx with
      | none => throw "awk: 缺少 }"
      | some ci =>
        let action := (String.ofList (after.toList.take ci)).trimAscii.toString
        rest := (String.ofList (after.toList.drop (ci + 1))).trimAscii.toString
        let pat ← if patStr.isEmpty then pure .always else parseAwkPattern patStr
        let prints ←
          if action == "print" || action.isEmpty then pure []
          else if action.startsWith "print" then
            ((action.drop 5).toString.splitOn ",").mapM parseAwkExpr
          else throw s!"awk: 不支援的 action {action}"
        rules := rules ++ [{ pattern := pat, prints }]
  return rules
where
  parseAwkPattern (s : String) : Except String AwkPattern := do
    let s := trimS s
    if s.startsWith "/" && s.endsWith "/" && s.length >= 2 then
      let re ← Regex.parse ((s.drop 1).dropRight 1).toString
      return .regex re
    else if s.contains '~' then
      match s.splitOn "~" with
      | [lhs, rhs] =>
        let lhs := trimS lhs; let rhs := trimS rhs
        if lhs.startsWith "$" && rhs.startsWith "/" && rhs.endsWith "/" then
          match (lhs.drop 1).toNat? with
          | some n =>
            let re ← Regex.parse ((rhs.drop 1).dropRight 1).toString
            return .fieldMatch n re
          | none => throw s!"awk: 不支援的 pattern {s}"
        else throw s!"awk: 不支援的 pattern {s}"
      | _ => throw s!"awk: 不支援的 pattern {s}"
    else if s.contains "==" then
      match s.splitOn "==" with
      | [lhs, rhs] =>
        let lhs := trimS lhs; let rhs := trimS rhs
        if lhs == "NR" then
          match rhs.toNat? with
          | some n => return .nrEq n
          | none => throw s!"awk: NR 需數字 {s}"
        else if lhs.startsWith "$" && rhs.startsWith "\"" && rhs.endsWith "\"" then
          match (lhs.drop 1).toNat? with
          | some n => return .fieldEq n ((rhs.drop 1).dropRight 1).toString
          | none => throw s!"awk: 不支援的 pattern {s}"
        else throw s!"awk: 不支援的 pattern {s}"
      | _ => throw s!"awk: 不支援的 pattern {s}"
    else throw s!"awk: 不支援的 pattern {s}"

/-- 執行 awk：輸入行 → 輸出行。 -/
def awkRun (rules : List AwkRule) (sep : Option Char) (lines : List String) :
    List String := Id.run do
  let mut out : List String := []
  for (line, idx) in lines.zipIdx do
    let nr := idx + 1
    let fields := awkFields sep line
    let fieldVal : Nat → String := fun n =>
      if n == 0 then line else fields[n - 1]?.getD ""
    for rule in rules do
      let hit := match rule.pattern with
        | .always => true
        | .regex re => re.isMatch line
        | .fieldEq f v => fieldVal f == v
        | .fieldMatch f re => re.isMatch (fieldVal f)
        | .nrEq n => nr == n
      if hit then
        if rule.prints.isEmpty then out := out ++ [line]
        else
          let parts := rule.prints.map fun e => match e with
            | .field n => fieldVal n
            | .nf => fields.getLast?.getD ""
            | .nr => toString nr
            | .literal s => s
          out := out ++ [String.intercalate " " parts]
  return out

/-! ## crontab -/

structure CronExpr where
  minutes : List Nat
  hours : List Nat
  doms : List Nat        -- 1-31
  months : List Nat      -- 1-12
  dows : List Nat        -- 0-6（0=日，7 視為 0）
  domRestricted : Bool
  dowRestricted : Bool
deriving Repr, Inhabited

private def cronNames : List (String × Nat) :=
  [("JAN",1),("FEB",2),("MAR",3),("APR",4),("MAY",5),("JUN",6),
   ("JUL",7),("AUG",8),("SEP",9),("OCT",10),("NOV",11),("DEC",12),
   ("SUN",0),("MON",1),("TUE",2),("WED",3),("THU",4),("FRI",5),("SAT",6)]

private def cronValue (s : String) : Option Nat :=
  match s.toNat? with
  | some n => some n
  | none => (cronNames.find? (fun (k, _) => k == s.toUpper)).map (·.2)

/-- 解析 cron 單欄位：*、清單、a-b、*/n、a-b/n。回排序去重值清單。 -/
def parseCronField (s : String) (lo hi : Nat) : Except String (List Nat) := do
  let mut out : List Nat := []
  for part in s.splitOn "," do
    let (rangePart, step) ← match part.splitOn "/" with
      | [r] => pure (r, 1)
      | [r, st] => match st.toNat? with
        | some n => if n == 0 then throw s!"crontab: 步進不可為 0（{s}）" else pure (r, n)
        | none => throw s!"crontab: 步進非數字（{s}）"
      | _ => throw s!"crontab: 欄位格式錯誤（{s}）"
    let (a, b) ←
      if rangePart == "*" then pure (lo, hi)
      else match rangePart.splitOn "-" with
        | [x] => match cronValue x with
          | some v => pure (v, if step > 1 then hi else v)
          | none => throw s!"crontab: 未知值 {x}"
        | [x, y] => match cronValue x, cronValue y with
          | some a, some b => pure (a, b)
          | _, _ => throw s!"crontab: 範圍錯誤 {rangePart}"
        | _ => throw s!"crontab: 欄位格式錯誤（{s}）"
    if a < lo || b > hi || a > b then
      throw s!"crontab: 值超出範圍 {lo}-{hi}（{part}）"
    let mut v := a
    while v ≤ b do
      out := out ++ [v]
      v := v + step
  return dedupNat (out.mergeSort (· ≤ ·))

/-- 解析 5 欄位 crontab 表達式。 -/
def parseCron (expr : String) : Except String CronExpr := do
  let fields := (expr.splitOn " ").filter (fun s => !s.isEmpty)
  match fields with
  | [mi, hh, dom, mo, dow] =>
    let minutes ← parseCronField mi 0 59
    let hours ← parseCronField hh 0 23
    let doms ← parseCronField dom 1 31
    let months ← parseCronField mo 1 12
    let dowsRaw ← parseCronField dow 0 7
    let dows := dedupNat (dowsRaw.map (fun d => if d == 7 then 0 else d))
    return { minutes, hours, doms, months, dows,
             domRestricted := dom != "*", dowRestricted := dow != "*" }
  | _ => throw s!"crontab: 需要 5 個欄位，得到 {fields.length}"

/-- 某 epoch（UTC，整分）是否符合 cron 表達式（dom/dow 皆受限時 OR）。 -/
def cronMatches (c : CronExpr) (epoch : Int) : Bool :=
  let (_, mo, d, hh, mi, _, wd) := epochToCivil epoch
  let dayOk :=
    if c.domRestricted && c.dowRestricted then
      c.doms.contains d || c.dows.contains wd
    else if c.domRestricted then c.doms.contains d
    else if c.dowRestricted then c.dows.contains wd
    else true
  c.minutes.contains mi && c.hours.contains hh && c.months.contains mo && dayOk

/-- 下次執行時間：嚴格大於 afterEpoch 的整分 epoch（UTC），搜尋上限約 5 年。 -/
def cronNext (c : CronExpr) (afterEpoch : Int) : Option Int :=
  let start := (afterEpoch / 60 + 1) * 60
  let rec go (t : Int) (fuel : Nat) : Option Int :=
    match fuel with
    | 0 => none
    | fuel + 1 => if cronMatches c t then some t else go (t + 60) fuel
  go start (5 * 366 * 24 * 60)

theorem cron_daily_next :
    (match parseCron "30 9 * * *" with | .ok c => cronNext c 0 | .error _ => none)
      = some (9 * 3600 + 30 * 60) := by
  native_decide

theorem cron_weekday :
    (match parseCron "0 0 * * MON" with | .ok c => cronNext c 0 | .error _ => none)
      = some (4 * 86400) := by
  -- 1970-01-01 週四，下個週一 00:00 = 1/5 = +4 天
  native_decide

theorem cron_invalid :
    (match parseCron "61 * * * *" with | .ok _ => true | .error _ => false) = false := by
  native_decide

end Tools
