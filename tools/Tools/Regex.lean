/-!
# Tools.Regex — 純 Lean regex 引擎子集（ERE 風格）

支援：`.` `*` `+` `?` `{m,n}` `|` `()` `(?:)` `[]`（含 `^` 否定、範圍、
`[:alpha:]` 等 POSIX 類）`^` `$` 跳脫 `\d \w \s \D \W \S` 與字面跳脫。

匹配算法：以「位置集合」傳播（Thompson NFA 精神）：`matchEnds` 回傳
從某起點出發所有可能的終點集合，不做指數回溯；`findMatch` 取
最左起點、同起點最長終點（近似 GNU ERE leftmost-longest）。
不支援：反向參照 `\1`、lookahead、word boundary `\b`。
-/

namespace Tools

inductive Regex where
  | empty
  | char (c : Char)
  | anyChar
  | class (neg : Bool) (ranges : List (Char × Char))
  | anchorStart
  | anchorEnd
  | seq (a b : Regex)
  | alt (a b : Regex)
  | star (a : Regex)
  | plus (a : Regex)
  | opt (a : Regex)
  | rep (a : Regex) (lo hi : Nat)   -- hi = 0 表示無上限（且 lo>0 時）；rep a 0 0 = star 語意由解析器避免
deriving Repr, Inhabited

namespace Regex

/-- POSIX 字元類 → 範圍清單。 -/
def posixClass : String → Option (List (Char × Char))
  | "alpha" => some [('a', 'z'), ('A', 'Z')]
  | "digit" => some [('0', '9')]
  | "alnum" => some [('a', 'z'), ('A', 'Z'), ('0', '9')]
  | "upper" => some [('A', 'Z')]
  | "lower" => some [('a', 'z')]
  | "space" => some [(' ', ' '), ('\t', '\t'), ('\n', '\n'), ('\r', '\r')]
  | "xdigit" => some [('0', '9'), ('a', 'f'), ('A', 'F')]
  | "punct" => some [('!', '/'), (':', '@'), ('[', '`'), ('{', '~')]
  | _ => none

/-- 跳脫類 \d \w \s（回傳 (neg, ranges)）。 -/
def escapeClass : Char → Option (Bool × List (Char × Char))
  | 'd' => some (false, [('0', '9')])
  | 'D' => some (true, [('0', '9')])
  | 'w' => some (false, [('a', 'z'), ('A', 'Z'), ('0', '9'), ('_', '_')])
  | 'W' => some (true, [('a', 'z'), ('A', 'Z'), ('0', '9'), ('_', '_')])
  | 's' => some (false, [(' ', ' '), ('\t', '\t'), ('\n', '\n'), ('\r', '\r')])
  | 'S' => some (true, [(' ', ' '), ('\t', '\t'), ('\n', '\n'), ('\r', '\r')])
  | _ => none

/-- 解析器狀態：剩餘字元清單。 -/
structure Parser where
  rest : List Char := []
deriving Repr, Inhabited

private def peek : Parser → Option Char
  | ⟨c :: _⟩ => some c
  | ⟨[]⟩ => none

private def next : Parser → Option (Char × Parser)
  | ⟨c :: tl⟩ => some (c, ⟨tl⟩)
  | ⟨[]⟩ => none

mutual
/-- alt := concat ('|' concat)* -/
partial def parseAlt (p : Parser) : Except String (Regex × Parser) := do
  let (first, p) ← parseConcat p
  let mut acc := first
  let mut p := p
  while peek p == some '|' do
    let (_, p') := (next p).get!
    let (rhs, p'') ← parseConcat p'
    acc := .alt acc rhs
    p := p''
  return (acc, p)

/-- concat := repeat*（遇 | 或 ) 或結尾停） -/
partial def parseConcat (p : Parser) : Except String (Regex × Parser) := do
  let mut acc : Regex := .empty
  let mut p := p
  let mut done := false
  while !done do
    match peek p with
    | none => done := true
    | some '|' => done := true
    | some ')' => done := true
    | some _ =>
      let (atom, p') ← parseRepeat p
      acc := match acc with | .empty => atom | a => .seq a atom
      p := p'
  return (acc, p)

/-- repeat := atom ('*'|'+'|'?'|'{m,n}')? -/
partial def parseRepeat (p : Parser) : Except String (Regex × Parser) := do
  let (atom, p) ← parseAtom p
  match peek p with
  | some '*' => return (.star atom, (next p).get!.2)
  | some '+' => return (.plus atom, (next p).get!.2)
  | some '?' => return (.opt atom, (next p).get!.2)
  | some '{' =>
    -- 嘗試 {m} {m,} {m,n}；解析失敗視為字面 {（GNU 行為近似）
    let inner := p.rest.drop 1
    let closeIdx := inner.findIdx? (· == '}')
    match closeIdx with
    | none => return (atom, p)
    | some i =>
      let spec := String.ofList (inner.take i)
      let after : Parser := ⟨inner.drop (i + 1)⟩
      match spec.splitOn "," with
      | [m] => match m.toNat? with
        | some lo => return (.rep atom lo lo, after)
        | none => return (atom, p)
      | [m, ""] => match m.toNat? with
        | some lo => return (.rep atom lo 0, after)
        | none => return (atom, p)
      | [m, n] => match m.toNat?, n.toNat? with
        | some lo, some hi =>
          if hi < lo then throw "regex: {m,n} 上限小於下限"
          else return (.rep atom lo hi, after)
        | _, _ => return (atom, p)
      | _ => return (atom, p)
  | _ => return (atom, p)

/-- atom := '.' | '^' | '$' | '(' alt ')' | '[' class ']' | '\\' esc | 字面 -/
partial def parseAtom (p : Parser) : Except String (Regex × Parser) := do
  match next p with
  | none => throw "regex: 意外結尾"
  | some ('.', p) => return (.anyChar, p)
  | some ('^', p) => return (.anchorStart, p)
  | some ('$', p) => return (.anchorEnd, p)
  | some ('(', p) =>
    let p := if p.rest.take 2 == ['?', ':'] then ⟨p.rest.drop 2⟩ else p
    let (inner, p) ← parseAlt p
    match next p with
    | some (')', p) => return (inner, p)
    | _ => throw "regex: 缺少 )"
  | some ('[', p) => parseClass p
  | some ('\\', p) =>
    match next p with
    | none => throw "regex: 跳脫在結尾"
    | some (c, p) =>
      match escapeClass c with
      | some (neg, ranges) => return (.class neg ranges, p)
      | none =>
        let ch := match c with
          | 'n' => '\n' | 't' => '\t' | 'r' => '\r' | _ => c
        return (.char ch, p)
  | some (c, p) => return (.char c, p)

/-- 字元類內容（'[' 之後）：^ 否定、] 首字元為字面、a-z 範圍、[:alpha:]。 -/
partial def parseClass (p : Parser) : Except String (Regex × Parser) := do
  let (neg, p) := if peek p == some '^' then (true, (next p).get!.2) else (false, p)
  let mut ranges : List (Char × Char) := []
  let mut p := p
  let mut first := true
  let mut closed := false
  while !closed do
    match p.rest with
    | [] => throw "regex: 缺少 ]"
    | ']' :: tl =>
      if first then
        ranges := ranges ++ [(']', ']')]; p := ⟨tl⟩; first := false
      else
        p := ⟨tl⟩; closed := true
    | '[' :: ':' :: tl =>
      let closeIdx := tl.findIdx? (· == ':')
      match closeIdx with
      | some i =>
        let name := String.ofList (tl.take i)
        if (tl.drop i).take 2 == [':', ']'] then
          match posixClass name with
          | some rs => ranges := ranges ++ rs; p := ⟨tl.drop (i + 2)⟩; first := false
          | none => throw s!"regex: 未知字元類 [:{name}:]"
        else
          ranges := ranges ++ [('[', '[')]; p := ⟨':' :: tl⟩; first := false
      | none => ranges := ranges ++ [('[', '[')]; p := ⟨':' :: tl⟩; first := false
    | '\\' :: c :: tl =>
      match escapeClass c with
      | some (false, rs) => ranges := ranges ++ rs; p := ⟨tl⟩; first := false
      | _ =>
        let ch := match c with | 'n' => '\n' | 't' => '\t' | 'r' => '\r' | _ => c
        ranges := ranges ++ [(ch, ch)]; p := ⟨tl⟩; first := false
    | a :: '-' :: b :: tl =>
      if b == ']' then
        ranges := ranges ++ [(a, a), ('-', '-')]; p := ⟨']' :: tl⟩; first := false
      else
        ranges := ranges ++ [(a, b)]; p := ⟨tl⟩; first := false
    | c :: tl =>
      ranges := ranges ++ [(c, c)]; p := ⟨tl⟩; first := false
  return (.class neg ranges, p)
end

/-- 解析完整 regex；尾隨垃圾（如未配對 )）報錯。 -/
def parse (pattern : String) : Except String Regex := do
  let (re, p) ← parseAlt ⟨pattern.toList⟩
  if p.rest.isEmpty then return re
  else throw s!"regex: 多餘字元 {String.ofList p.rest}"

/-- 字元是否在類中。 -/
def classMatch (neg : Bool) (ranges : List (Char × Char)) (c : Char) : Bool :=
  let inside := ranges.any fun (lo, hi) => lo.toNat ≤ c.toNat && c.toNat ≤ hi.toNat
  if neg then !inside else inside

/-- 從位置集合出發，re 能到達的終點集合（去重）。
    input 以 Array Char 計，位置 0..size。fuel 防 rep/star 空轉。 -/
partial def matchEnds (input : Array Char) : Regex → List Nat → List Nat
  | .empty, ps => ps
  | .char c, ps => ps.filterMap fun i =>
      if h : i < input.size then (if input[i] == c then some (i + 1) else none) else none
  | .anyChar, ps => ps.filterMap fun i =>
      if i < input.size then some (i + 1) else none
  | .class neg ranges, ps => ps.filterMap fun i =>
      if h : i < input.size then
        (if classMatch neg ranges input[i] then some (i + 1) else none)
      else none
  | .anchorStart, ps => ps.filter (· == 0)
  | .anchorEnd, ps => ps.filter (· == input.size)
  | .seq a b, ps => matchEnds input b (matchEnds input a ps)
  | .alt a b, ps => dedup (matchEnds input a ps ++ matchEnds input b ps)
  | .opt a, ps => dedup (ps ++ matchEnds input a ps)
  | .star a, ps => starClosure input a ps
  | .plus a, ps => starClosure input a (matchEnds input a ps)
  | .rep a lo hi, ps => repEnds input a lo hi ps
where
  dedup (xs : List Nat) : List Nat := xs.foldl (fun acc x => if acc.contains x then acc else acc ++ [x]) []
  starClosure (input : Array Char) (a : Regex) (ps : List Nat) : List Nat :=
    let rec go (seen : List Nat) (frontier : List Nat) : List Nat :=
      let new := (matchEnds input a frontier).filter (fun x => !seen.contains x)
      if new.isEmpty then seen else go (seen ++ new) new
    go (dedup ps) (dedup ps)
  repEnds (input : Array Char) (a : Regex) (lo hi : Nat) (ps : List Nat) : List Nat :=
    -- 先跑 lo 次
    let rec runN : Nat → List Nat → List Nat
      | 0, ps => ps
      | n + 1, ps => runN n (matchEnds input a ps)
    let base := runN lo ps
    if hi == 0 then starClosure input a base
    else
      let rec collect : Nat → List Nat → List Nat → List Nat
        | 0, _, acc => acc
        | n + 1, cur, acc =>
          let nxt := matchEnds input a cur
          collect n nxt (dedup (acc ++ nxt))
      collect (hi - lo) base (dedup base)

/-- 整串是否匹配（anchored both ends 語意：存在終點 = size）。 -/
def fullMatch (re : Regex) (s : String) : Bool :=
  let input := s.toList.toArray
  (matchEnds input re [0]).contains input.size

/-- 搜尋：最左起點、同起點最長終點。回 (start, end) 字元位置。 -/
partial def findMatch (re : Regex) (s : String) : Option (Nat × Nat) :=
  let input := s.toList.toArray
  let rec go (start : Nat) : Option (Nat × Nat) :=
    if start > input.size then none
    else
      let ends := matchEnds input re [start]
      match ends with
      | [] => go (start + 1)
      | _ => some (start, ends.foldl max start)
  go 0

/-- 是否在字串中出現（grep 語意）。 -/
def isMatch (re : Regex) (s : String) : Bool := (findMatch re s).isSome

/-- 取代全部匹配（sed s///g 語意）：replacement 中 & = 全匹配、\& 字面 &。
    空匹配時前進一字元避免無限迴圈（近似 GNU）。 -/
partial def replaceAll (re : Regex) (replacement : String) (s : String) : String :=
  let input := s.toList.toArray
  let expand (m : String) : String := Id.run do
    let mut out : List Char := []
    let mut rest := replacement.toList
    while !rest.isEmpty do
      match rest with
      | '\\' :: '&' :: tl => out := out ++ ['&']; rest := tl
      | '&' :: tl => out := out ++ m.toList; rest := tl
      | '\\' :: c :: tl => out := out ++ [c]; rest := tl
      | c :: tl => out := out ++ [c]; rest := tl
      | [] => rest := []
    return String.ofList out
  let rec go (pos : Nat) (acc : List Char) : List Char :=
    if pos > input.size then acc
    else
      let suffix := String.ofList (input.toList.drop pos)
      match findMatch re suffix with
      | none => acc ++ input.toList.drop pos
      | some (st, en) =>
        let before := (input.toList.drop pos).take st
        let matched := String.ofList ((input.toList.drop (pos + st)).take (en - st))
        let acc := acc ++ before ++ (expand matched).toList
        if en == st then
          -- 空匹配：輸出下一個字元後前進
          if pos + st < input.size then
            go (pos + st + 1) (acc ++ [input[pos + st]!])
          else acc
        else go (pos + en) acc
  String.ofList (go 0 [])

/-- 取代第一個匹配（sed s/// 無 g）。 -/
def replaceFirst (re : Regex) (replacement : String) (s : String) : String :=
  match findMatch re s with
  | none => s
  | some (st, en) =>
    let cs := s.toList
    let matched := String.ofList ((cs.drop st).take (en - st))
    let expanded := Id.run do
      let mut out : List Char := []
      let mut rest := replacement.toList
      while !rest.isEmpty do
        match rest with
        | '\\' :: '&' :: tl => out := out ++ ['&']; rest := tl
        | '&' :: tl => out := out ++ matched.toList; rest := tl
        | '\\' :: c :: tl => out := out ++ [c]; rest := tl
        | c :: tl => out := out ++ [c]; rest := tl
        | [] => rest := []
      return String.ofList out
    String.ofList (cs.take st) ++ expanded ++ String.ofList (cs.drop en)

end Regex

/-- 便利：解析並搜尋。 -/
def regexSearch (pattern s : String) : Except String Bool := do
  let re ← Regex.parse pattern
  return re.isMatch s

theorem regex_star_empty : Regex.fullMatch (.star (.char 'a')) "" = true := by
  native_decide

theorem regex_plus_sample :
    (match Regex.parse "ab+c" with | .ok re => re.fullMatch "abbbc" | .error _ => false)
      = true := by
  native_decide

theorem regex_alt_longest :
    (match Regex.parse "a|ab" with | .ok re => re.findMatch "xab" | .error _ => none)
      = some (1, 3) := by
  native_decide

end Tools
