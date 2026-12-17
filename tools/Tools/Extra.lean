/-!
# Tools.Extra — 第三批工具純函數核心
cut / tr / paste / seq / date 格式化 / diff(LCS unified) / patch /
xargs 分組 / find 篩選條件解析。
-/

namespace Tools

/-! ## cut -/

/-- 解析欄位清單 "1,3-5,8-"（1-based；開放端以大數表示）。 -/
def parseFieldList (s : String) : Option (List Nat) := Id.run do
  let mut out : List Nat := []
  for part in s.splitOn "," do
    if part.isEmpty then return none
    match part.splitOn "-" with
    | [a] =>
      match a.toNat? with
      | some n => if n == 0 then return none else out := out ++ [n]
      | none => return none
    | [a, b] =>
      let lo := if a.isEmpty then 1 else a.toNat?.getD 0
      let hi := if b.isEmpty then 1000000 else b.toNat?.getD 0
      if lo == 0 || hi < lo then return none
      out := out ++ (List.range (hi - lo + 1)).map (· + lo)
    | _ => return none
  return some out

/-- cut -d delim -f fields：一行。無 delim 的行原樣輸出（GNU 行為，除非 -s）。 -/
def cutFields (delim : Char) (fields : List Nat) (suppress : Bool) (line : String) : Option String :=
  let parts := line.splitOn (String.ofList [delim])
  if parts.length == 1 then
    if suppress then none else some line
  else
    let picked := fields.filterMap fun f => parts[f - 1]?
    some (String.intercalate (String.ofList [delim]) picked)

/-- cut -c fields：一行（以字元計）。 -/
def cutChars (fields : List Nat) (line : String) : String :=
  let cs := line.toList
  String.ofList (fields.filterMap fun f => cs[f - 1]?)

/-! ## tr -/

/-- 展開 tr 集合：a-z 範圍、\n \t \\ \r 跳脫、[:upper:] 等字元類。 -/
def expandTrSet (s : String) : List Char := Id.run do
  let classes : List (String × List Char) :=
    [ ("[:upper:]", (List.range 26).map (fun i => Char.ofNat (65 + i)))
    , ("[:lower:]", (List.range 26).map (fun i => Char.ofNat (97 + i)))
    , ("[:digit:]", (List.range 10).map (fun i => Char.ofNat (48 + i)))
    , ("[:alpha:]", (List.range 26).map (fun i => Char.ofNat (65 + i)) ++
                    (List.range 26).map (fun i => Char.ofNat (97 + i)))
    , ("[:space:]", [' ', '\t', '\n', '\r', '\x0b', '\x0c']) ]
  let mut rest := s
  let mut out : List Char := []
  while !rest.isEmpty do
    let mut matched := false
    for (name, cs) in classes do
      if rest.startsWith name then
        out := out ++ cs
        rest := (rest.drop name.length).toString
        matched := true
    if matched then continue
    let cs := rest.toList
    match cs with
    | '\\' :: c :: tl =>
      let ch := match c with
        | 'n' => '\n' | 't' => '\t' | 'r' => '\r' | _ => c
      out := out ++ [ch]
      rest := String.ofList tl
    | a :: '-' :: b :: tl =>
      if a.toNat ≤ b.toNat then
        out := out ++ (List.range (b.toNat - a.toNat + 1)).map
          (fun i => Char.ofNat (a.toNat + i))
        rest := String.ofList tl
      else
        out := out ++ [a]
        rest := String.ofList ('-' :: b :: tl)
    | c :: tl =>
      out := out ++ [c]
      rest := String.ofList tl
    | [] => rest := ""
  return out

/-- tr set1 set2：逐字元對應（set2 較短時以最後字元補齊，GNU 行為）。 -/
def trTranslate (set1 set2 : List Char) (s : String) : String :=
  if set2.isEmpty then s
  else String.ofList (s.toList.map fun c =>
    match set1.idxOf? c with
    | some i => set2[i]?.getD (set2.getLast?.getD c)
    | none => c)

/-- tr -d set：刪除集合內字元。 -/
def trDelete (set : List Char) (s : String) : String :=
  String.ofList (s.toList.filter fun c => !set.contains c)

/-- tr -s set：連續重複字元壓縮為一（僅集合內字元）。 -/
def trSqueeze (set : List Char) (s : String) : String := Id.run do
  let mut out : List Char := []
  let mut prev : Option Char := none
  for c in s.toList do
    if set.contains c && prev == some c then continue
    out := out ++ [c]
    prev := some c
  return String.ofList out

/-! ## paste -/

/-- paste：多檔逐行以 delim 併排（短檔補空）。 -/
def pasteLines (delim : String) (files : List (List String)) : List String :=
  let n := files.foldl (fun acc f => max acc f.length) 0
  (List.range n).map fun i =>
    String.intercalate delim (files.map fun f => f[i]?.getD "")

/-- paste -s：每檔併成一行。 -/
def pasteSerial (delim : String) (files : List (List String)) : List String :=
  files.map (String.intercalate delim)

/-! ## seq -/

/-- seq first step last（整數版；step 0 回空）。 -/
def seqList (first step last : Int) : List Int := Id.run do
  if step == 0 then return []
  let mut out : List Int := []
  let mut v := first
  let mut guard := 10000000
  while guard > 0 && (if step > 0 then v ≤ last else v ≥ last) do
    out := out ++ [v]
    v := v + step
    guard := guard - 1
  return out

/-! ## date 格式化（UTC） -/

private def pad2 (n : Nat) : String :=
  if n < 10 then "0" ++ toString n else toString n

private def pad4 (n : Nat) : String :=
  let s := toString n
  String.ofList (List.replicate (4 - s.length) '0') ++ s

/-- epoch 秒 → (年,月,日,時,分,秒,星期0=日) UTC。civil-from-days 演算法。 -/
def epochToCivil (epoch : Int) : Nat × Nat × Nat × Nat × Nat × Nat × Nat :=
  let days := epoch / 86400
  let secs := (epoch % 86400).toNat
  let z := days + 719468
  let era := (if z ≥ 0 then z else z - 146096) / 146097
  let doe := (z - era * 146097).toNat
  let yoe := (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365
  let y := yoe + era.toNat * 400
  let doy := doe - (365 * yoe + yoe / 4 - yoe / 100)
  let mp := (5 * doy + 2) / 153
  let d := doy - (153 * mp + 2) / 5 + 1
  let m := if mp < 10 then mp + 3 else mp - 9
  let year := if m ≤ 2 then y + 1 else y
  let wday := ((days % 7) + 4) % 7  -- 1970-01-01 週四
  (year, m, d, secs / 3600, secs % 3600 / 60, secs % 60, wday.toNat)

/-- date +FORMAT 子集：%Y %m %d %H %M %S %s %a %A %b %B %j %p %% %n %t %F %T %R。
    以 UTC 計算（呼叫端可加 offset 秒）。 -/
def formatDate (epoch : Int) (fmt : String) : String := Id.run do
  let (y, mo, d, hh, mi, ss, wd) := epochToCivil epoch
  let weekdays := ["Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"]
  let months := ["January", "February", "March", "April", "May", "June",
                 "July", "August", "September", "October", "November", "December"]
  let leap := (y % 4 == 0 && y % 100 != 0) || y % 400 == 0
  let mdays := [31, if leap then 29 else 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
  let yday := (mdays.take (mo - 1)).foldl (· + ·) 0 + d
  let mut out := ""
  let mut cs := fmt.toList
  while !cs.isEmpty do
    match cs with
    | '%' :: c :: tl =>
      out := out ++ (match c with
        | 'Y' => pad4 y
        | 'y' => pad2 (y % 100)
        | 'm' => pad2 mo
        | 'd' => pad2 d
        | 'e' => if d < 10 then " " ++ toString d else toString d
        | 'H' => pad2 hh
        | 'I' => pad2 (let h := hh % 12; if h == 0 then 12 else h)
        | 'M' => pad2 mi
        | 'S' => pad2 ss
        | 's' => toString epoch
        | 'a' => ((weekdays[wd]?.getD "").take 3).toString
        | 'A' => weekdays[wd]?.getD ""
        | 'b' => ((months[mo - 1]?.getD "").take 3).toString
        | 'B' => months[mo - 1]?.getD ""
        | 'j' => if yday < 100 then "0" ++ pad2 yday else toString yday
        | 'p' => if hh < 12 then "AM" else "PM"
        | 'F' => s!"{pad4 y}-{pad2 mo}-{pad2 d}"
        | 'T' => s!"{pad2 hh}:{pad2 mi}:{pad2 ss}"
        | 'R' => s!"{pad2 hh}:{pad2 mi}"
        | 'Z' => "UTC"
        | 'n' => "\n"
        | 't' => "\t"
        | '%' => "%"
        | _ => "%" ++ String.ofList [c])
      cs := tl
    | c :: tl =>
      out := out ++ String.ofList [c]
      cs := tl
    | [] => cs := []
  return out

/-! ## diff（LCS unified） -/

inductive DiffOp where
  | common (line : String)
  | del (line : String)
  | add (line : String)
deriving Repr, BEq

/-- LCS 動態規劃產生編輯操作序列。 -/
def diffOps (a b : List String) : List DiffOp := Id.run do
  let n := a.length; let m := b.length
  let av := a.toArray; let bv := b.toArray
  let mut dp : Array (Array Nat) := Array.replicate (n + 1) (Array.replicate (m + 1) 0)
  for i in List.range n do
    let i := n - 1 - i
    for j in List.range m do
      let j := m - 1 - j
      let v := if av[i]! == bv[j]! then dp[i+1]![j+1]! + 1
               else max dp[i+1]![j]! dp[i]![j+1]!
      dp := dp.set! i (dp[i]!.set! j v)
  let mut ops : List DiffOp := []
  let mut i := 0; let mut j := 0
  while i < n || j < m do
    if i < n && j < m && av[i]! == bv[j]! then
      ops := ops ++ [.common av[i]!]; i := i + 1; j := j + 1
    else if j < m && (i == n || dp[i]![j+1]! > dp[i+1]![j]!) then
      ops := ops ++ [.add bv[j]!]; j := j + 1
    else
      ops := ops ++ [.del av[i]!]; i := i + 1
  return ops

/-- unified diff（context 3 行，hunk 合併）。無差異回 ""。
    labelA/labelB 為舊/新檔標頭。 -/
def unifiedDiff (labelA labelB : String) (a b : List String) : String := Id.run do
  let ops := diffOps a b
  if ops.all (fun op => match op with | .common _ => true | _ => false) then
    return ""
  let ctx := 3
  -- 每個 op 的 (aIndex, bIndex) 起點
  let mut indexed : List (Nat × Nat × DiffOp) := []
  let mut ai := 0; let mut bi := 0
  for op in ops do
    indexed := indexed ++ [(ai, bi, op)]
    match op with
    | .common _ => ai := ai + 1; bi := bi + 1
    | .del _ => ai := ai + 1
    | .add _ => bi := bi + 1
  let total := indexed.length
  let isChange (k : Nat) : Bool :=
    match indexed[k]? with
    | some (_, _, .common _) => false
    | some _ => true
    | none => false
  -- hunk 範圍：變更點前後 ctx，間隔 ≤ 2*ctx 合併
  let mut hunks : List (Nat × Nat) := []  -- [start, end) op 索引
  let mut k := 0
  while k < total do
    if isChange k then
      let start := k - min ctx k
      let mut last := k
      let mut scan := k + 1
      while scan < total do
        if isChange scan then
          if scan - last ≤ 2 * ctx + 1 then last := scan; scan := scan + 1
          else break
        else scan := scan + 1
      let stop := min total (last + ctx + 1)
      hunks := hunks ++ [(start, stop)]
      k := stop
    else k := k + 1
  let mut out := s!"--- {labelA}\n+++ {labelB}\n"
  for (start, stop) in hunks do
    let slice := (indexed.drop start).take (stop - start)
    let aStart := (slice.head?.map (·.1)).getD 0
    let bStart := (slice.head?.map (·.2.1)).getD 0
    let aCount := slice.countP (fun (_, _, op) => match op with | .add _ => false | _ => true)
    let bCount := slice.countP (fun (_, _, op) => match op with | .del _ => false | _ => true)
    let aDisp := if aCount == 0 then aStart else aStart + 1
    let bDisp := if bCount == 0 then bStart else bStart + 1
    out := out ++ s!"@@ -{aDisp},{aCount} +{bDisp},{bCount} @@\n"
    for (_, _, op) in slice do
      out := out ++ (match op with
        | .common l => " " ++ l ++ "\n"
        | .del l => "-" ++ l ++ "\n"
        | .add l => "+" ++ l ++ "\n")
  return out

/-! ## patch（套用 unified diff） -/

private def parseHunkHeader (line : String) : Option (Nat × Nat) :=
  -- @@ -a[,b] +c[,d] @@
  match line.splitOn " " with
  | "@@" :: aPart :: _ =>
    let aNums := ((aPart.drop 1).toString).splitOn ","
    match aNums with
    | [a] => a.toNat?.map (·, 1)
    | [a, b] => do return (← a.toNat?, ← b.toNat?)
    | _ => none
  | _ => none

/-- 套用 unified diff 到原文行清單；context/刪除行不符回 error。 -/
def applyPatch (orig : List String) (patchText : String) :
    Except String (List String) := Id.run do
  let lines := (patchText.splitOn "\n")
  let mut result : List String := []
  let mut srcIdx := 0
  let mut i := 0
  let lv := lines.toArray
  while i < lv.size do
    let line := lv[i]!
    if line.startsWith "@@ " then
      match parseHunkHeader line with
      | none => return .error s!"patch: 無法解析 hunk 標頭: {line}"
      | some (aStart, _aCount) =>
        let target := if aStart == 0 then 0 else aStart - 1
        if target < srcIdx then
          return .error "patch: hunk 順序錯誤"
        -- 複製 hunk 之前的原文
        while srcIdx < target do
          match orig[srcIdx]? with
          | some l => result := result ++ [l]; srcIdx := srcIdx + 1
          | none => return .error "patch: hunk 超出原文範圍"
        i := i + 1
        -- 處理 hunk 內容直到下一個 @@ 或 ---/+++ 或結尾
        let mut inHunk := true
        while i < lv.size && inHunk do
          let hl := lv[i]!
          if hl.startsWith "@@ " || hl.startsWith "--- " || hl.startsWith "+++ " then
            inHunk := false
          else if hl == "" && i == lv.size - 1 then
            inHunk := false
          else if hl.startsWith " " || hl == "" then
            let content := (hl.drop 1).toString
            match orig[srcIdx]? with
            | some l =>
              if l != content && !(hl == "" && l == "") then
                return .error s!"patch: context 不符（原文第 {srcIdx + 1} 行）"
              result := result ++ [l]; srcIdx := srcIdx + 1
            | none => return .error "patch: context 超出原文"
            i := i + 1
          else if hl.startsWith "-" then
            match orig[srcIdx]? with
            | some l =>
              if l != (hl.drop 1).toString then
                return .error s!"patch: 刪除行不符（原文第 {srcIdx + 1} 行）"
              srcIdx := srcIdx + 1
            | none => return .error "patch: 刪除行超出原文"
            i := i + 1
          else if hl.startsWith "+" then
            result := result ++ [(hl.drop 1).toString]
            i := i + 1
          else if hl.startsWith "\\" then
            i := i + 1  -- "\ No newline at end of file" 忽略
          else
            inHunk := false
    else
      i := i + 1
  while srcIdx < orig.length do
    result := result ++ [(orig[srcIdx]?).getD ""]
    srcIdx := srcIdx + 1
  return .ok result

/-! ## xargs / find 輔助 -/

/-- xargs 輸入切詞（空白分隔，支援單/雙引號與反斜線跳脫子集）。 -/
def xargsSplit (s : String) : List String := Id.run do
  let mut out : List String := []
  let mut cur : List Char := []
  let mut inTok := false
  let mut quote : Option Char := none
  let mut cs := s.toList
  while !cs.isEmpty do
    match cs with
    | [] => cs := []
    | c :: tl =>
      cs := tl
      match quote with
      | some q =>
        if c == q then quote := none
        else cur := cur ++ [c]
      | none =>
        if c == '\'' || c == '"' then quote := some c; inTok := true
        else if c == '\\' then
          match tl with
          | c2 :: tl2 => cur := cur ++ [c2]; inTok := true; cs := tl2
          | [] => pure ()
        else if c.isWhitespace then
          if inTok then out := out ++ [String.ofList cur]; cur := []; inTok := false
        else cur := cur ++ [c]; inTok := true
  if inTok then out := out ++ [String.ofList cur]
  return out

/-- find -size 規格：[+-]N[c|k|M|G]（預設單位 512 byte 區塊，GNU 語意；
    c=byte、k=KiB、M=MiB、G=GiB）。回 (比較, byte 門檻)。 -/
def parseSizeSpec (s : String) : Option (Char × Nat) :=
  let (cmp, rest) :=
    if s.startsWith "+" then ('+', (s.drop 1).toString)
    else if s.startsWith "-" then ('-', (s.drop 1).toString)
    else ('=', s)
  let (numStr, mult) :=
    if rest.endsWith "c" then ((rest.dropEnd 1).toString, 1)
    else if rest.endsWith "k" then ((rest.dropEnd 1).toString, 1024)
    else if rest.endsWith "M" then ((rest.dropEnd 1).toString, 1024 * 1024)
    else if rest.endsWith "G" then ((rest.dropEnd 1).toString, 1024 * 1024 * 1024)
    else (rest, 512)
  numStr.toNat?.map fun n => (cmp, n * mult)

def sizeMatches (spec : Char × Nat) (size : Nat) : Bool :=
  match spec.1 with
  | '+' => size > spec.2
  | '-' => size < spec.2
  | _ => size == spec.2

/-- find -mtime 規格：[+-]N（天，GNU 以 24h 截斷）。 -/
def parseMtimeSpec (s : String) : Option (Char × Nat) :=
  let (cmp, rest) :=
    if s.startsWith "+" then ('+', (s.drop 1).toString)
    else if s.startsWith "-" then ('-', (s.drop 1).toString)
    else ('=', s)
  rest.toNat?.map fun n => (cmp, n)

def mtimeMatches (spec : Char × Nat) (now mtime : Int) : Bool :=
  let ageDays := (now - mtime) / 86400
  match spec.1 with
  | '+' => ageDays > spec.2
  | '-' => ageDays < spec.2
  | _ => ageDays == spec.2

/-! ## 定理 -/

theorem seqList_sample : seqList 1 2 7 = [1, 3, 5, 7] := by native_decide

theorem formatDate_epoch :
    formatDate 0 "%Y-%m-%d %H:%M:%S %a" = "1970-01-01 00:00:00 Thu" := by
  native_decide

theorem cutFields_sample :
    cutFields ':' [1, 3] false "a:b:c" = some "a:c" := by native_decide

theorem trTranslate_sample :
    trTranslate (expandTrSet "a-z") (expandTrSet "A-Z") "hello" = "HELLO" := by
  native_decide

end Tools
