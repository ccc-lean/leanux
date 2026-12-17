/-! # lean-sh：小型 shell（leanux v0.4，v0.7 進階，v1.2 完整化）
    純 Lean 語法解析（pipeline / redirect / 背景 / 引號 / 展開 / builtin /
    控制結構 if/for/while/case / 函數 / 算術 / 命令替換）
    + C shim pipeline 執行（app/c/leanux_sh_shim.c，fork/exec/pipe/dup2）。
    與 bash 的差異見 app/README-sh.md。 -/
namespace Sh

/-! ## 語法樹 -/

/-- 詞段：expand=true 表示要做 $VAR 展開（未加引號或雙引號內），
    單引號內 expand=false。 -/
structure Segment where
  text : String
  expand : Bool
  /-- 是否來自引號內（glob 只展開未加引號的 * ?）。 -/
  quoted : Bool := false
  deriving Repr, BEq, Inhabited

abbrev Word := Array Segment

structure Redirect where
  kind : String  -- out | append | in | err | errappend
  file : Word
  deriving Repr, BEq, Inhabited

structure SimpleCmd where
  argv : Array Word
  redirects : Array Redirect
  deriving Repr, BEq, Inhabited

structure Pipeline where
  cmds : Array SimpleCmd
  background : Bool
  /-- 與前一個 pipeline 的關係：";" 無條件、"&&" 前成功才跑、"||" 前失敗才跑。 -/
  connector : String := ";"
  deriving Repr, BEq, Inhabited

inductive Token where
  | word (w : Word)
  | op (s : String)  -- "|" ">" ">>" "<" "2>" "2>>" "&" ";" "&&" "||"
  deriving Repr, BEq, Inhabited


/-! ## 腳本 AST（v1.2 控制結構 / 函數）

simple 節點保留原始文字（含引號），執行時交既有 pipeline parser；
compound 節點由 evalStmt 遞迴執行。 -/
inductive Stmt where
  | simple (raw : String)
  | seq (items : Array Stmt)
  | andOr (l : Stmt) (op : String) (r : Stmt)
  | notStmt (s : Stmt)
  | background (s : Stmt)
  | pipeStmt (l r : Stmt)
  | ifStmt (cond thn els : Stmt)
  | forStmt (var : String) (words : Option (Array String)) (body : Stmt)
  | forArith (init cond step : String) (body : Stmt)
  | whileStmt (isUntil : Bool) (cond body : Stmt)
  | caseStmt (subject : String) (arms : Array (Array String × Stmt))
  | funcDef (name : String) (body : Stmt)
  | group (body : Stmt) (subshell : Bool)
  | redir (s : Stmt) (redirs : Array (String × String))
  deriving Inhabited


/-! ## Tokenizer（純函數，狀態機 fold） -/

private structure TokState where
  mode : Nat := 0          -- 0 normal, 1 single, 2 double
  escape : Bool := false
  segs : Array Segment := #[]
  segText : String := ""
  segExpand : Bool := true
  segQuoted : Bool := false
  wordStarted : Bool := false
  pendingGt : Bool := false  -- 剛看到 '>'，等下一個字元判 '>>' / '>&'
  pendingGtAmp : Bool := false -- 剛看到 '>&'，等 fd 數字
  pendingAmpGt : Bool := false -- 剛看到 '&>'，等判 '&>>'
  pendingLt : Nat := 0       -- 已看到的 '<' 數（< << <<<）
  pendingFd : String := ""   -- redirect 前的 fd 數字（"0"/"1"/"2"）
  substDepth : Nat := 0      -- $(...) / ${...} / 反引號巢狀深度（>0 時全字面累積）
  substClose : Char := ')'  -- subst 結尾字元
  substQuote : Nat := 0      -- subst 內引號狀態 0/1/2
  pendingDollar : Bool := false -- 剛看到 $，等判 ( 或 {
  pendingPipe : Bool := false -- 剛看到 '|'，等判 '||'
  pendingAmp : Bool := false  -- 剛看到 '&'，等判 '&&' 
  comment : Bool := false
  tokens : Array Token := #[]
  error : Option String := none

private def TokState.flushSeg (st : TokState) : TokState :=
  if st.segText.isEmpty then st
  else { st with segs := st.segs.push ⟨st.segText, st.segExpand, st.segQuoted⟩,
                 segText := "" }

private def TokState.flushWord (st : TokState) : TokState :=
  if !st.wordStarted then st
  else
    let st := st.flushSeg
    { st with tokens := st.tokens.push (.word st.segs), segs := #[], wordStarted := false }

/-- 目前未 flush 的詞是否恰為未加引號的 "2"（判 2> 用）。 -/
private def TokState.bareFd (st : TokState) : Option String :=
  if st.wordStarted && st.segs.isEmpty && st.segExpand
      && ["0", "1", "2"].contains st.segText then some st.segText else none

private def TokState.pushOp (st : TokState) (op : String) : TokState :=
  { st.flushWord with tokens := (st.flushWord).tokens.push (.op op) }

private def tokStepNormal (st : TokState) (c : Char) : TokState :=
  if st.error.isSome || st.comment then st
  else if st.escape then
    if c == '\n' then { st with escape := false }  -- 續行
    else if st.mode == 2 && c != '$' && c != '`' && c != '"' && c != '\\' then
      -- 雙引號內 \ 只跳脫 $ ` " \，其餘保留反斜線
      { st with escape := false, wordStarted := true,
                segText := (st.segText.push '\\').push c }
    else
      { st with escape := false, wordStarted := true, segText := st.segText.push c }
  else match st.mode with
    | 1 => -- 單引號：全字面
      if c == '\'' then { st.flushSeg with mode := 0, segExpand := true, segQuoted := false }
      else { st with segText := st.segText.push c }
    | 2 => -- 雙引號：可展開，\ 只跳脫 $ " \
      if c == '"' then { st.flushSeg with mode := 0, segQuoted := false }
      else if c == '\\' then { st with escape := true }
      else if c == '$' then
        { st with pendingDollar := true, segText := st.segText.push c }
      else if c == '`' then
        { st with substDepth := 1, substClose := '`', substQuote := 0,
                  segText := st.segText.push c }
      else { st with segText := st.segText.push c }
    | _ =>
      if c == ' ' || c == '\t' || c == '\n' || c == '\r' then st.flushWord
      else if c == '#' && !st.wordStarted then { st with comment := true }
      else if c == '\'' then
        { st.flushSeg with mode := 1, segExpand := false, segQuoted := true, wordStarted := true }
      else if c == '"' then
        { st.flushSeg with mode := 2, segExpand := true, segQuoted := true, wordStarted := true }
      else if c == '\\' then { st with escape := true, wordStarted := true }
      else if c == '$' then
        { st with pendingDollar := true, wordStarted := true,
                  segText := st.segText.push c }
      else if c == '`' then
        { st with substDepth := 1, substClose := '`', substQuote := 0,
                  wordStarted := true, segText := st.segText.push c }
      else if c == '|' then { st.flushWord with pendingPipe := true }
      else if c == '&' then { st.flushWord with pendingAmp := true }
      else if c == ';' then st.pushOp ";"
      else if c == '<' then
        match st.bareFd with
        | some fd =>
          { st with pendingLt := 1, pendingFd := fd, segs := #[], segText := "", wordStarted := false }
        | none => { st.flushWord with pendingLt := 1, pendingFd := "" }
      else if c == '>' then
        match st.bareFd with
        | some fd =>
          { st with pendingGt := true, pendingFd := fd, segs := #[], segText := "", wordStarted := false }
        | none => { st.flushWord with pendingGt := true, pendingFd := "" }
      else { st with wordStarted := true, segText := st.segText.push c }

/-- pending 運算子（> < | &）先結算，再以一般步驟處理目前字元。 -/
private def tokStep (st : TokState) (c : Char) : TokState :=
  if st.substDepth > 0 then
    -- subst 內全字面累積，只追蹤引號與平衡
    let st := { st with segText := st.segText.push c, wordStarted := true }
    if st.escape then { st with escape := false }
    else if st.substQuote == 1 then
      if c == '\'' then { st with substQuote := 0 } else st
    else if st.substQuote == 2 then
      if c == '\\' then { st with escape := true }
      else if c == '"' then { st with substQuote := 0 }
      else st
    else if c == '\\' then { st with escape := true }
    else if c == '\'' && st.substClose != '`' then { st with substQuote := 1 }
    else if c == '"' && st.substClose != '`' then { st with substQuote := 2 }
    else if st.substClose == '`' && c == '`' then { st with substDepth := 0 }
    else if (st.substClose == ')' && c == '(')
        || (st.substClose == '}' && c == '{') then
      { st with substDepth := st.substDepth + 1 }
    else if c == st.substClose then
      { st with substDepth := st.substDepth - 1 }
    else st
  else if st.pendingDollar then
    if c == '(' then
      { st with pendingDollar := false, substDepth := 1, substClose := ')',
                substQuote := 0, segText := st.segText.push c }
    else if c == '{' then
      { st with pendingDollar := false, substDepth := 1, substClose := '}',
                substQuote := 0, segText := st.segText.push c }
    else tokStepNormal { st with pendingDollar := false } c
  else if st.pendingGtAmp then
    if c.isDigit || c == '-' then
      { st with pendingGtAmp := false, tokens := st.tokens.push (.op (st.pendingFd ++ ">&" ++ String.ofList [c])) }
    else
      tokStepNormal { st with pendingGtAmp := false, tokens := st.tokens.push (.op (st.pendingFd ++ ">&")) } c
  else if st.pendingAmpGt then
    if c == '>' then
      { st with pendingAmpGt := false, tokens := st.tokens.push (.op "&>>") }
    else
      tokStepNormal { st with pendingAmpGt := false, tokens := st.tokens.push (.op "&>") } c
  else if st.pendingGt then
    if c == '>' then
      { st with pendingGt := false, tokens := st.tokens.push (.op (st.pendingFd ++ ">>")) }
    else if c == '&' then
      { st with pendingGt := false, pendingGtAmp := true }
    else
      tokStepNormal { st with pendingGt := false, tokens := st.tokens.push (.op (st.pendingFd ++ ">")) } c
  else if st.pendingLt > 0 then
    if c == '<' && st.pendingLt < 3 then
      { st with pendingLt := st.pendingLt + 1 }
    else
      let op := if st.pendingLt == 1 then st.pendingFd ++ "<"
        else String.ofList (List.replicate st.pendingLt '<')
      tokStepNormal { st with pendingLt := 0, pendingFd := "", tokens := st.tokens.push (.op op) } c
  else if st.pendingPipe then
    if c == '|' then
      { st with pendingPipe := false, tokens := st.tokens.push (.op "||") }
    else
      tokStepNormal { st with pendingPipe := false, tokens := st.tokens.push (.op "|") } c
  else if st.pendingAmp then
    if c == '&' then
      { st with pendingAmp := false, tokens := st.tokens.push (.op "&&") }
    else if c == '>' then
      { st with pendingAmp := false, pendingAmpGt := true }
    else
      tokStepNormal { st with pendingAmp := false, tokens := st.tokens.push (.op "&") } c
  else tokStepNormal st c

/-- 把一行切成 tokens；引號未閉合回 error。 -/
def tokenize (line : String) : Except String (Array Token) := do
  let st := line.toList.foldl tokStep {}
  if st.mode != 0 then throw "引號未閉合"
  let st := if st.pendingGt then
      { st with tokens := st.tokens.push (.op (st.pendingFd ++ ">")) }
    else if st.pendingGtAmp then
      { st with tokens := st.tokens.push (.op (st.pendingFd ++ ">&")) }
    else if st.pendingAmpGt then { st with tokens := st.tokens.push (.op "&>") }
    else if st.pendingLt > 0 then
      { st with tokens := st.tokens.push (.op
          (if st.pendingLt == 1 then st.pendingFd ++ "<"
           else String.ofList (List.replicate st.pendingLt '<'))) }
    else if st.pendingPipe then { st with tokens := st.tokens.push (.op "|") }
    else if st.pendingAmp then { st with tokens := st.tokens.push (.op "&") }
    else st
  return st.flushWord.tokens

/-! ## Parser（tokens -> pipelines，純函數） -/

private structure ParseState where
  pipelines : Array Pipeline := #[]
  cmds : Array SimpleCmd := #[]
  argv : Array Word := #[]
  redirects : Array Redirect := #[]
  pendingRedir : Option String := none
  connector : String := ";"  -- 下一個 pipeline 與前者的關係
  error : Option String := none

private def redirKind : String → Option String
  | ">" => some "out" | ">>" => some "append" | "<" => some "in"
  | "2>" => some "err" | "2>>" => some "errappend"
  | "1>" => some "out" | "1>>" => some "append" | "0<" => some "in"
  | "&>" => some "outerr" | "&>>" => some "appenderr"
  | "<<<" => some "herestring"
  | "2>&1" => some "dup21" | "1>&2" => some "dup12" | ">&2" => some "dup12"
  | ">&1" => some "dup11" | "2>&2" => some "dup22"
  | _ => none

private def ParseState.flushCmd (st : ParseState) : ParseState :=
  if st.argv.isEmpty && st.redirects.isEmpty then st
  else { st with cmds := st.cmds.push ⟨st.argv, st.redirects⟩, argv := #[], redirects := #[] }

private def ParseState.flushPipeline (st : ParseState) (bg : Bool) : ParseState :=
  let st := st.flushCmd
  if st.cmds.isEmpty then st
  else { st with pipelines := st.pipelines.push ⟨st.cmds, bg, st.connector⟩,
                 cmds := #[], connector := ";" }

private def parseStep (st : ParseState) (tok : Token) : ParseState :=
  if st.error.isSome then st
  else match st.pendingRedir, tok with
    | some kind, .word w =>
      { st with pendingRedir := none, redirects := st.redirects.push ⟨kind, w⟩ }
    | some _, .op _ => { st with error := some "redirect 後缺少檔案名" }
    | none, .word w => { st with argv := st.argv.push w }
    | none, .op "|" =>
      if st.argv.isEmpty && st.redirects.isEmpty then
        { st with error := some "'|' 前缺少命令" }
      else st.flushCmd
    | none, .op "&" => st.flushPipeline true
    | none, .op ";" => st.flushPipeline false
    | none, .op op =>
      if op == "&&" || op == "||" then
        if st.argv.isEmpty && st.redirects.isEmpty && st.cmds.isEmpty then
          { st with error := some s!"'{op}' 前缺少命令" }
        else { st.flushPipeline false with connector := op }
      else match redirKind op with
        | some kind =>
          if kind.startsWith "dup" then
            { st with redirects := st.redirects.push ⟨kind, #[]⟩ }
          else { st with pendingRedir := some kind }
        | none => { st with error := some s!"未知運算子 {op}" }

/-- 解析一行（可含 ; 與 & 分隔的多個 pipeline）。 -/
def parse (line : String) : Except String (Array Pipeline) := do
  let toks ← tokenize line
  let st := toks.foldl parseStep {}
  if let some e := st.error then throw e
  if st.pendingRedir.isSome then throw "redirect 後缺少檔案名"
  let done := st.flushPipeline false
  if done.connector == "&&" || done.connector == "||" then
    throw s!"'{done.connector}' 後缺少命令"
  return done.pipelines

/-! ## 變數展開（純函數） -/

/-- 環境：名稱/值對陣列（後者覆蓋前者）。 -/
abbrev Env := Array (String × String)

def envGet (env : Env) (name : String) : String :=
  match env.reverse.find? (fun p => p.1 == name) with
  | some p => p.2
  | none => ""

def envSet (env : Env) (name val : String) : Env :=
  (env.filter (fun p => p.1 != name)).push (name, val)

private def isNameChar (c : Char) : Bool :=
  c.isAlphanum || c == '_'

/-- 展開一段可展開文字中的 $VAR / ${VAR} / $? / $$。 -/
def expandText (env : Env) (lastCode pid : Nat) (s : String) : String :=
  go (s.length + 1) s.toList
where
  go : Nat → List Char → String
    | 0, _ => ""
    | _ + 1, [] => ""
    | fuel + 1, '$' :: '?' :: rest => toString lastCode ++ go fuel rest
    | fuel + 1, '$' :: '$' :: rest => toString pid ++ go fuel rest
    | fuel + 1, '$' :: '{' :: rest =>
      let (name, rest') := rest.span (fun c => c != '}')
      envGet env (String.ofList name) ++ go fuel (rest'.drop 1)
    | fuel + 1, '$' :: c :: rest =>
      if isNameChar c && !c.isDigit then
        let (name, rest') := (c :: rest).span isNameChar
        envGet env (String.ofList name) ++ go fuel rest'
      else "$" ++ go fuel (c :: rest)
    | fuel + 1, c :: rest => String.ofList [c] ++ go fuel rest

/-- 展開一個 Word 成字串（含開頭 ~ 展開）。 -/
def expandWord (env : Env) (lastCode pid : Nat) (w : Word) : String :=
  let parts := w.map fun seg =>
    if seg.expand then expandText env lastCode pid seg.text else seg.text
  let s := String.join parts.toList
  if s == "~" || s.startsWith "~/" then
    envGet env "HOME" ++ s.drop 1
  else s


/-- 去頭尾空白（回 String）。 -/
def trimWs (s : String) : String :=
  let isWs (c : Char) := c == ' ' || c == '\t' || c == '\n' || c == '\r'
  String.ofList ((s.toList.dropWhile isWs).reverse.dropWhile isWs |>.reverse)

/-! ## 算術求值 $(( ))（純函數，Int 截斷除法同 bash） -/

private def truncDiv (a b : Int) : Int :=
  let q := a.natAbs / b.natAbs
  if (a < 0) == (b < 0) then q else -q

private def truncMod (a b : Int) : Int := a - truncDiv a b * b

/-- Int 位元運算（64 位元二補數語意，同 bash intmax_t）。 -/
private def intBitwise (f : Nat → Nat → Nat) (a b : Int) : Int :=
  let mask : Nat := 2 ^ 64
  let ua := (a % (mask : Int)).toNat
  let ub := (b % (mask : Int)).toNat
  let r := f ua ub
  if r ≥ 2 ^ 63 then (r : Int) - (mask : Int) else (r : Int)

/-- 算術 token：數字 / 名稱 / 運算子。 -/
private inductive ATok where
  | num (n : Int)
  | name (s : String)
  | op (s : String)
  deriving Repr, BEq, Inhabited

private def arithLex (s : String) : Except String (Array ATok) := do
  let mut toks : Array ATok := #[]
  let mut chars := s.toList
  while !chars.isEmpty do
    match chars with
    | c :: rest =>
      if c == ' ' || c == '\t' || c == '\n' then chars := rest
      else if c.isDigit then
        if c == '0' && (rest.head? == some 'x' || rest.head? == some 'X') then
          let (ds, rest') := (rest.drop 1).span (fun d => d.isDigit
            || ('a' ≤ d && d ≤ 'f') || ('A' ≤ d && d ≤ 'F'))
          let v := ds.foldl (fun (acc : Int) d => acc * 16 +
            (if d.isDigit then (d.toNat - '0'.toNat : Nat)
             else if 'a' ≤ d && d ≤ 'f' then d.toNat - 'a'.toNat + 10
             else d.toNat - 'A'.toNat + 10)) 0
          toks := toks.push (.num v); chars := rest'
        else
          let (ds, rest') := (c :: rest).span Char.isDigit
          toks := toks.push (.num ((String.ofList ds).toInt?.getD 0)); chars := rest'
      else if isNameChar c then
        let (ns, rest') := (c :: rest).span isNameChar
        toks := toks.push (.name (String.ofList ns)); chars := rest'
      else
        -- 多字元運算子優先
        let two := String.ofList (c :: rest.take 1)
        if ["**", "<=", ">=", "==", "!=", "&&", "||", "<<", ">>",
            "+=", "-=", "*=", "/=", "%=", "++", "--"].contains two then
          toks := toks.push (.op two); chars := rest.drop 1
        else if "+-*/%<>=!~&|^?:(),".contains c then
          toks := toks.push (.op (String.ofList [c])); chars := rest
        else throw s!"算術: 未知字元 {c}"
    | [] => chars := []
  return toks

/-- 算術解析器 monad：狀態 = (env, token 位置)。 -/
private abbrev AM := ExceptT String (StateM (Env × Nat))

private def amPeek (toks : Array ATok) : AM (Option ATok) := do
  let (_, pos) ← get
  return toks[pos]?

private def amNext (toks : Array ATok) : AM (Option ATok) := do
  let (env, pos) ← get
  set (env, pos + 1)
  return toks[pos]?

private def amEatOp (toks : Array ATok) (op : String) : AM Bool := do
  match ← amPeek toks with
  | some (.op o) => if o == op then let _ ← amNext toks; return true else return false
  | _ => return false

private def amExpectOp (toks : Array ATok) (op : String) : AM Unit := do
  if !(← amEatOp toks op) then throw s!"算術: 預期 {op}"

private def varInt (env : Env) (name : String) : Int :=
  -- bash：變數值本身再當算術式（遞迴一層由呼叫端處理名稱鏈）
  (trimWs (envGet env name)).toInt?.getD 0

mutual
private partial def amAssign (toks : Array ATok) : AM Int := do
  -- 名稱 (=|+=|...) 賦值，或三元式
  let (env, pos) ← get
  match toks[pos]?, toks[pos + 1]? with
  | some (.name name), some (.op op) =>
    if ["=", "+=", "-=", "*=", "/=", "%="].contains op then
      set (env, pos + 2)
      let v ← amAssign toks
      let (env, pos) ← get
      let old := varInt env name
      let nv := match op with
        | "=" => v | "+=" => old + v | "-=" => old - v | "*=" => old * v
        | "/=" => if v == 0 then 0 else truncDiv old v
        | _ => if v == 0 then 0 else truncMod old v
      if (op == "/=" || op == "%=") && v == 0 then throw "算術: 除以零"
      set (envSet env name (toString nv), pos)
      return nv
    else amTernary toks
  | _, _ => amTernary toks

private partial def amTernary (toks : Array ATok) : AM Int := do
  let c ← amBinary toks 0
  if ← amEatOp toks "?" then
    let a ← amAssign toks
    amExpectOp toks ":"
    let b ← amTernary toks
    return if c != 0 then a else b
  return c

/-- 二元運算子優先級（越大越緊）。 -/
private partial def binPrec : String → Option Nat
  | "||" => some 1 | "&&" => some 2 | "|" => some 3 | "^" => some 4
  | "&" => some 5 | "==" => some 6 | "!=" => some 6
  | "<" => some 7 | "<=" => some 7 | ">" => some 7 | ">=" => some 7
  | "<<" => some 8 | ">>" => some 8 | "+" => some 9 | "-" => some 9
  | "*" => some 10 | "/" => some 10 | "%" => some 10 | "**" => some 11
  | _ => none

private partial def amBinary (toks : Array ATok) (minPrec : Nat) : AM Int := do
  let mut lhs ← amUnary toks
  while true do
    match ← amPeek toks with
    | some (.op op) =>
      match binPrec op with
      | some prec =>
        if prec < minPrec then break
        let _ ← amNext toks
        -- ** 右結合
        let rhs ← amBinary toks (if op == "**" then prec else prec + 1)
        lhs := match op with
          | "||" => if lhs != 0 || rhs != 0 then 1 else 0
          | "&&" => if lhs != 0 && rhs != 0 then 1 else 0
          | "|" => intBitwise Nat.lor lhs rhs
          | "^" => intBitwise Nat.xor lhs rhs
          | "&" => intBitwise Nat.land lhs rhs
          | "==" => if lhs == rhs then 1 else 0
          | "!=" => if lhs != rhs then 1 else 0
          | "<" => if lhs < rhs then 1 else 0
          | "<=" => if lhs ≤ rhs then 1 else 0
          | ">" => if lhs > rhs then 1 else 0
          | ">=" => if lhs ≥ rhs then 1 else 0
          | "<<" => lhs <<< rhs.toNat
          | ">>" => lhs >>> rhs.toNat
          | "+" => lhs + rhs
          | "-" => lhs - rhs
          | "*" => lhs * rhs
          | "/" => if rhs == 0 then 0 else truncDiv lhs rhs
          | "%" => if rhs == 0 then 0 else truncMod lhs rhs
          | "**" => lhs ^ rhs.toNat
          | _ => lhs
        if (op == "/" || op == "%") && rhs == 0 then throw "算術: 除以零"
      | none => break
    | _ => break
  return lhs

private partial def amUnary (toks : Array ATok) : AM Int := do
  match ← amPeek toks with
  | some (.op "-") => let _ ← amNext toks; return -(← amUnary toks)
  | some (.op "+") => let _ ← amNext toks; amUnary toks
  | some (.op "!") => let _ ← amNext toks; return if (← amUnary toks) == 0 then 1 else 0
  | some (.op "~") =>
    let _ ← amNext toks
    let v ← amUnary toks
    return -v - 1
  | some (.op "++") =>
    let _ ← amNext toks
    match ← amNext toks with
    | some (.name name) =>
      let (env, pos) ← get
      let nv := varInt env name + 1
      set (envSet env name (toString nv), pos)
      return nv
    | _ => throw "算術: ++ 後需變數"
  | some (.op "--") =>
    let _ ← amNext toks
    match ← amNext toks with
    | some (.name name) =>
      let (env, pos) ← get
      let nv := varInt env name - 1
      set (envSet env name (toString nv), pos)
      return nv
    | _ => throw "算術: -- 後需變數"
  | _ => amPostfix toks

private partial def amPostfix (toks : Array ATok) : AM Int := do
  let (_env0, pos0) ← get
  let v ← amPrimary toks
  match ← amPeek toks with
  | some (.op "++") =>
    match toks[pos0]? with
    | some (.name name) =>
      let _ ← amNext toks
      let (env, pos) ← get
      set (envSet env name (toString (v + 1)), pos)
      return v
    | _ => return v
  | some (.op "--") =>
    match toks[pos0]? with
    | some (.name name) =>
      let _ ← amNext toks
      let (env, pos) ← get
      set (envSet env name (toString (v - 1)), pos)
      return v
    | _ => return v
  | _ => return v

private partial def amPrimary (toks : Array ATok) : AM Int := do
  match ← amNext toks with
  | some (.num n) => return n
  | some (.name name) =>
    let (env, _) ← get
    -- 值若為另一名稱，追一層（bash 遞迴求值子集）
    let raw := (trimWs (envGet env name))
    if !raw.isEmpty && raw.toList.all isNameChar && !(raw.toList.head?.any Char.isDigit)
        && raw != name then
      return varInt env raw
    return varInt env name
  | some (.op "(") =>
    let v ← amAssign toks
    amExpectOp toks ")"
    return v
  | some t => throw s!"算術: 非預期 token {repr t}"
  | none => throw "算術: 式子不完整"
end

/-- 求值算術式；回 (值, 新 env)。空式為 0（bash $(( )) 行為近似）。 -/
def evalArith (env : Env) (expr : String) : Except String (Int × Env) := do
  let toks ← arithLex expr
  if toks.isEmpty then return (0, env)
  let (res, (env', pos)) := (amAssign toks).run (env, 0)
  match res with
  | .error e => throw e
  | .ok v =>
    if pos < toks.size then throw "算術: 式子有多餘內容"
    return (v, env')


/-! ## Glob 展開（* ?，純比對 + IO 列目錄） -/

/-- glob 比對：* 比對任意長（不含 /，由呼叫端以 basename 比對保證）、
    ? 比對單一字元。 -/
def globMatch (pat name : String) : Bool :=
  go (pat.length + name.length + 1) pat.toList name.toList
where
  go : Nat → List Char → List Char → Bool
    | 0, _, _ => false
    | _ + 1, [], [] => true
    | fuel + 1, '*' :: prest, s =>
      go fuel prest s || (match s with
        | [] => false
        | _ :: srest => go fuel ('*' :: prest) srest)
    | fuel + 1, '?' :: prest, _ :: srest => go fuel prest srest
    | fuel + 1, p :: prest, c :: srest => p == c && go fuel prest srest
    | _, _, _ => false

/-- Word 是否含未加引號的 * 或 ?（需 glob 展開）。 -/
def wordHasGlob (w : Word) : Bool :=
  w.any fun seg => !seg.quoted && (seg.text.contains '*' || seg.text.contains '?')

/-- 展開 glob pattern（可含目錄前綴 dir/pat）：列目錄、比對 basename、
    排序；隱藏檔只在 pattern 以 . 開頭時匹配；無匹配回 [pattern]（bash 行為）。 -/
def expandGlob (pattern : String) : IO (Array String) := do
  let (dir, base) := match pattern.splitOn "/" with
    | [_] => (".", pattern)
    | parts => (String.intercalate "/" parts.dropLast, parts.getLast!)
  let entries ← try (System.FilePath.readDir dir) catch _ => pure #[]
  let names := entries.map (·.fileName) |>.filter fun n =>
    globMatch base n && (base.startsWith "." || !n.startsWith ".")
  let sorted := names.qsort (· < ·)
  if sorted.isEmpty then return #[pattern]
  return sorted.map fun n => if dir == "." then n else dir ++ "/" ++ n

/-! ## 歷史展開（!! / !n，純函數） -/

/-- 展開 !!（上一條）與 !n（第 n 條，1-based）；單引號內不展開。
    找不到回 error。 -/
def expandHistory (history : Array String) (line : String) : Except String String := do
  let mut out := ""
  let mut chars := line.toList
  let mut inSingle := false
  while !chars.isEmpty do
    match chars with
    | '\'' :: rest => inSingle := !inSingle; out := out.push '\''; chars := rest
    | '!' :: '!' :: rest =>
      if inSingle then out := out ++ "!!"; chars := rest
      else
        match history.back? with
        | some prev => out := out ++ prev; chars := rest
        | none => throw "!!: 無歷史紀錄"
    | '!' :: c :: rest =>
      if !inSingle && c.isDigit then
        let (digits, rest') := (c :: rest).span Char.isDigit
        let n := (String.ofList digits).toNat?.getD 0
        match history[n - 1]? with
        | some prev => out := out ++ prev; chars := rest'
        | none => throw s!"!{n}: 無此歷史紀錄"
      else out := out.push '!'; chars := c :: rest
    | c :: rest => out := out.push c; chars := rest
    | [] => chars := []
  return out

/-- 是否為 VAR=val 前綴賦值（名稱合法）；回 (name, val)。 -/
def asAssignment (s : String) : Option (String × String) :=
  match s.splitOn "=" with
  | name :: rest =>
    if !rest.isEmpty && !name.isEmpty
        && name.toList.all isNameChar && !(name.toList.head?.any Char.isDigit)
    then some (name, String.intercalate "=" rest) else none
  | _ => none


/-! ## 腳本 lexer / parser（v1.2）

token 保留原始文字（引號、$() 等不拆），simple 命令重組後交既有
pipeline parser；關鍵字只在命令位置判讀。 -/

inductive STok where
  | word (raw : String)
  | op (s : String)
  | nl
  deriving Repr, BEq, Inhabited

private def STok.raw : STok → String
  | .word w => w
  | .op s => s
  | .nl => "\n"

mutual
/-- 消費單引號段（含引號）；回 (段, 剩餘)。 -/
private partial def scanSQuote (chars : List Char) : String × List Char :=
  go "'" chars
where
  go (acc : String) : List Char → String × List Char
    | [] => (acc, [])
    | '\'' :: rest => (acc ++ "'", rest)
    | c :: rest => go (acc.push c) rest

/-- 消費反引號段。 -/
private partial def scanBacktick (chars : List Char) : String × List Char :=
  go "`" chars
where
  go (acc : String) : List Char → String × List Char
    | [] => (acc, [])
    | '\\' :: c :: rest => go (acc ++ "\\" ++ String.ofList [c]) rest
    | '`' :: rest => (acc ++ "`", rest)
    | c :: rest => go (acc.push c) rest

/-- 消費平衡括號段：chars 為開括號之後，depth 為初始深度；
    處理引號/跳脫/巢狀 $() 與 ${}。回 (段含結尾括號, 剩餘)。 -/
private partial def scanBalanced (oc cc : Char) (depth : Nat)
    (chars : List Char) : String × List Char :=
  go "" depth chars
where
  go (acc : String) (d : Nat) : List Char → String × List Char
    | [] => (acc, [])
    | '\\' :: c :: rest => go (acc ++ "\\" ++ String.ofList [c]) d rest
    | '\'' :: rest =>
      let (seg, rest') := scanSQuote rest
      go (acc ++ seg) d rest'
    | '`' :: rest =>
      let (seg, rest') := scanBacktick rest
      go (acc ++ seg) d rest'
    | '"' :: rest =>
      let (seg, rest') := scanDQuote rest
      go (acc ++ seg) d rest'
    | c :: rest =>
      if c == oc then go (acc.push c) (d + 1) rest
      else if c == cc then
        if d ≤ 1 then (acc.push c, rest) else go (acc.push c) (d - 1) rest
      else go (acc.push c) d rest

/-- 消費雙引號段（含引號），內含 $() / 反引號平衡處理。 -/
private partial def scanDQuote (chars : List Char) : String × List Char :=
  go "\"" chars
where
  go (acc : String) : List Char → String × List Char
    | [] => (acc, [])
    | '"' :: rest => (acc ++ "\"", rest)
    | '\\' :: c :: rest => go (acc ++ "\\" ++ String.ofList [c]) rest
    | '$' :: '(' :: '(' :: rest =>
      let (seg, rest') := scanBalanced '(' ')' 2 rest
      go (acc ++ "$((" ++ seg) rest'
    | '$' :: '(' :: rest =>
      let (seg, rest') := scanBalanced '(' ')' 1 rest
      go (acc ++ "$(" ++ seg) rest'
    | '$' :: '{' :: rest =>
      let (seg, rest') := scanBalanced '{' '}' 1 rest
      go (acc ++ "${" ++ seg) rest'
    | '`' :: rest =>
      let (seg, rest') := scanBacktick rest
      go (acc ++ seg) rest'
    | c :: rest => go (acc.push c) rest

/-- 消費一個 word（原始文字），停在分隔字元前。 -/
private partial def scanWord (chars : List Char) : String × List Char :=
  go "" chars
where
  go (acc : String) : List Char → String × List Char
    | [] => (acc, [])
    | '\\' :: '\n' :: rest => go acc rest  -- 續行
    | '\\' :: c :: rest => go (acc ++ "\\" ++ String.ofList [c]) rest
    | '\'' :: rest =>
      let (seg, rest') := scanSQuote rest
      go (acc ++ seg) rest'
    | '"' :: rest =>
      let (seg, rest') := scanDQuote rest
      go (acc ++ seg) rest'
    | '`' :: rest =>
      let (seg, rest') := scanBacktick rest
      go (acc ++ seg) rest'
    | '$' :: '(' :: '(' :: rest =>
      let (seg, rest') := scanBalanced '(' ')' 2 rest
      go (acc ++ "$((" ++ seg) rest'
    | '$' :: '(' :: rest =>
      let (seg, rest') := scanBalanced '(' ')' 1 rest
      go (acc ++ "$(" ++ seg) rest'
    | '$' :: '{' :: rest =>
      let (seg, rest') := scanBalanced '{' '}' 1 rest
      go (acc ++ "${" ++ seg) rest'
    | c :: rest =>
      if c == ' ' || c == '\t' || c == '\n' || c == ';' || c == '&'
          || c == '|' || c == '<' || c == '>' || c == '(' || c == ')' then
        (acc, c :: rest)
      else go (acc.push c) rest

end

/-- 腳本切 token；# 註解（token 起點）跳到行尾，shebang 亦同。 -/
partial def lexScript (s : String) : Except String (Array STok) := do
  let mut toks : Array STok := #[]
  let mut chars := s.toList
  while !chars.isEmpty do
    match chars with
    | [] => chars := []
    | ' ' :: rest => chars := rest
    | '\t' :: rest => chars := rest
    | '\r' :: rest => chars := rest
    | '\n' :: rest => toks := toks.push .nl; chars := rest
    | '#' :: rest =>
      chars := rest.dropWhile (· != '\n')
    | '\\' :: '\n' :: rest => chars := rest
    | ';' :: ';' :: rest => toks := toks.push (.op ";;"); chars := rest
    | ';' :: rest => toks := toks.push (.op ";"); chars := rest
    | '&' :: '&' :: rest => toks := toks.push (.op "&&"); chars := rest
    | '&' :: '>' :: '>' :: rest => toks := toks.push (.op "&>>"); chars := rest
    | '&' :: '>' :: rest => toks := toks.push (.op "&>"); chars := rest
    | '&' :: rest => toks := toks.push (.op "&"); chars := rest
    | '|' :: '|' :: rest => toks := toks.push (.op "||"); chars := rest
    | '|' :: rest => toks := toks.push (.op "|"); chars := rest
    | '(' :: rest => toks := toks.push (.op "("); chars := rest
    | ')' :: rest => toks := toks.push (.op ")"); chars := rest
    | '<' :: '<' :: '<' :: rest => toks := toks.push (.op "<<<"); chars := rest
    | '<' :: '<' :: rest => toks := toks.push (.op "<<"); chars := rest
    | '<' :: rest => toks := toks.push (.op "<"); chars := rest
    | '>' :: '>' :: rest => toks := toks.push (.op ">>"); chars := rest
    | '>' :: '&' :: d :: rest =>
      if d.isDigit || d == '-' then
        toks := toks.push (.op (">&" ++ String.ofList [d])); chars := rest
      else toks := toks.push (.op ">"); chars := '&' :: d :: rest
    | '>' :: rest => toks := toks.push (.op ">"); chars := rest
    | '{' :: rest =>
      -- { 只在獨立成詞時是 group 起點
      match rest.head? with
      | some c =>
        if c == ' ' || c == '\t' || c == '\n' || c == ';' then
          toks := toks.push (.word "{"); chars := rest
        else
          let (w, rest') := scanWord ('{' :: rest)
          toks := toks.push (.word w); chars := rest'
      | none => toks := toks.push (.word "{"); chars := rest
    | '}' :: rest =>
      match rest.head? with
      | some c =>
        if c == ' ' || c == '\t' || c == '\n' || c == ';' || c == '&' || c == '|' then
          toks := toks.push (.word "}"); chars := rest
        else
          let (w, rest') := scanWord ('}' :: rest)
          toks := toks.push (.word w); chars := rest'
      | none => toks := toks.push (.word "}"); chars := rest
    | '!' :: ' ' :: rest => toks := toks.push (.op "!"); chars := rest
    | '!' :: '\t' :: rest => toks := toks.push (.op "!"); chars := rest
    | c :: rest =>
      -- fd redirect：2> 2>> 2>&1 1> 0< 等（單一數字緊接 > 或 <）
      if c.isDigit && (rest.head? == some '>' || rest.head? == some '<') then
        match rest with
        | '>' :: '>' :: r =>
          toks := toks.push (.op (String.ofList [c] ++ ">>")); chars := r
        | '>' :: '&' :: d :: r =>
          if d.isDigit || d == '-' then
            toks := toks.push (.op (String.ofList [c] ++ ">&" ++ String.ofList [d]))
            chars := r
          else
            toks := toks.push (.op (String.ofList [c] ++ ">")); chars := '&' :: d :: r
        | '>' :: r =>
          toks := toks.push (.op (String.ofList [c] ++ ">")); chars := r
        | '<' :: r =>
          toks := toks.push (.op (String.ofList [c] ++ "<")); chars := r
        | _ => chars := rest
      else
        let (w, rest') := scanWord (c :: rest)
        if w.isEmpty then chars := rest  -- 保底避免無限迴圈
        else toks := toks.push (.word w); chars := rest'
  return toks

/-! ### 腳本 parser（fuel 遞減保證終止） -/

private def isSepTok : STok → Bool
  | .nl => true
  | .op ";" => true
  | _ => false

private def isTermTok (terms : List String) : STok → Bool
  | .word w => terms.contains w
  | .op o => terms.contains o
  | .nl => false

private def redirOpKind : String → Option String
  | ">" => some "out" | ">>" => some "append" | "<" => some "in"
  | "2>" => some "err" | "2>>" => some "errappend"
  | "1>" => some "out" | "1>>" => some "append" | "0<" => some "in"
  | "&>" => some "outerr" | "&>>" => some "appenderr"
  | "<<<" => some "herestring"
  | "2>&1" => some "dup21" | "1>&2" => some "dup12" | ">&2" => some "dup12"
  | ">&1" => some "dup11" | "2>&2" => some "dup22"
  | _ => none

private def isDupKind (k : String) : Bool := k.startsWith "dup"

mutual
/-- 解析 compound 後的 redirect 串。 -/
private partial def parseRedirs (fuel : Nat) (toks : Array STok) (pos : Nat)
    : Except String (Array (String × String) × Nat) := do
  match fuel with
  | 0 => throw "解析深度超限"
  | fuel + 1 =>
    match toks[pos]? with
    | some (.op o) =>
      match redirOpKind o with
      | some kind =>
        if isDupKind kind then
          let (rest, pos') ← parseRedirs fuel toks (pos + 1)
          return (#[(kind, "")] ++ rest, pos')
        else
          match toks[pos + 1]? with
          | some (.word w) =>
            let (rest, pos') ← parseRedirs fuel toks (pos + 2)
            return (#[(kind, w)] ++ rest, pos')
          | _ => throw s!"redirect {o} 後缺少檔案名"
      | none => return (#[], pos)
    | _ => return (#[], pos)

private partial def withRedirs (fuel : Nat) (toks : Array STok)
    (stmt : Stmt) (pos : Nat) : Except String (Stmt × Nat) := do
  let (redirs, pos') ← parseRedirs fuel toks pos
  if redirs.isEmpty then return (stmt, pos')
  return (.redir stmt redirs, pos')

/-- 解析清單，停在 terminator 前（不消費）。 -/
private partial def parseList (fuel : Nat) (toks : Array STok) (pos : Nat)
    (terms : List String) : Except String (Stmt × Nat) := do
  match fuel with
  | 0 => throw "解析深度超限"
  | fuel + 1 =>
    let mut pos := pos
    let mut items : Array Stmt := #[]
    while true do
      while pos < toks.size && isSepTok toks[pos]! do pos := pos + 1
      if pos ≥ toks.size || isTermTok terms toks[pos]! then break
      let (stmt0, pos') ← parseAndOr fuel toks pos terms
      pos := pos'
      -- compound 後的 &（simple 已自行消費）
      let mut stmt := stmt0
      if toks[pos]? == some (.op "&") then
        pos := pos + 1
        stmt := .background stmt
      items := items.push stmt
      -- 項目後須為分隔/terminator/EOF（& 背景本身即分隔符）
      let endsBg := match stmt with
        | .background _ => true
        | .simple raw => raw.endsWith " &"
        | _ => false
      if !endsBg && pos < toks.size && !isSepTok toks[pos]!
          && !isTermTok terms toks[pos]! then
        throw s!"非預期 token: {toks[pos]!.raw}"
    if items.size == 1 then return (items[0]!, pos)
    return (.seq items, pos)

private partial def parseAndOr (fuel : Nat) (toks : Array STok) (pos : Nat)
    (terms : List String) : Except String (Stmt × Nat) := do
  match fuel with
  | 0 => throw "解析深度超限"
  | fuel + 1 =>
    let (lhs0, pos0) ← parseUnit fuel toks pos terms
    let mut lhs := lhs0
    let mut pos := pos0
    -- compound pipeline：{ ...; } | cmd（simple 已自行消費 pipeline）
    while toks[pos]? == some (.op "|") do
      let mut p := pos + 1
      while p < toks.size && toks[p]! == .nl do p := p + 1
      let (rhs, pos') ← parseUnit fuel toks p terms
      lhs := .pipeStmt lhs rhs
      pos := pos'
    while true do
      match toks[pos]? with
      | some (.op op) =>
        if op == "&&" || op == "||" then
          let mut p := pos + 1
          while p < toks.size && toks[p]! == .nl do p := p + 1
          let (rhs, pos') ← parseUnit fuel toks p terms
          lhs := .andOr lhs op rhs
          pos := pos'
        else break
      | _ => break
    return (lhs, pos)

private partial def expectWord (toks : Array STok) (pos : Nat) (w : String)
    : Except String Nat :=
  match toks[pos]? with
  | some (.word w') => if w' == w then .ok (pos + 1) else .error s!"預期 {w}，得到 {w'}"
  | some t => .error s!"預期 {w}，得到 {t.raw}"
  | none => .error s!"預期 {w}，但輸入結束"

private partial def skipSeps (toks : Array STok) (pos : Nat) : Nat :=
  if pos < toks.size && isSepTok toks[pos]! then skipSeps toks (pos + 1) else pos

private partial def parseUnit (fuel : Nat) (toks : Array STok) (pos : Nat)
    (terms : List String) : Except String (Stmt × Nat) := do
  match fuel with
  | 0 => throw "解析深度超限"
  | fuel + 1 =>
    match toks[pos]? with
    | none => throw "輸入結束，預期命令"
    | some (.op "!") =>
      let (s, pos') ← parseUnit fuel toks (pos + 1) terms
      return (.notStmt s, pos')
    | some (.op "(") =>
      if toks[pos + 1]? == some (.op "(") then
        -- (( 算術命令 ))：收集至 ))
        let mut p := pos + 2
        let mut parts : Array String := #[]
        while p < toks.size
            && !(toks[p]! == .op ")" && toks[p + 1]? == some (.op ")")) do
          parts := parts.push toks[p]!.raw
          p := p + 1
        if p ≥ toks.size then throw "(( 缺少 ))"
        return (.simple ("((" ++ String.intercalate " " parts.toList ++ "))"), p + 2)
      let (body, pos') ← parseList fuel toks (pos + 1) [")"]
      match toks[pos']? with
      | some (.op ")") => withRedirs fuel toks (.group body true) (pos' + 1)
      | _ => throw "預期 ) 結束 subshell"
    | some (.word "[[") =>
      -- [[ ... ]]：收集至 ]]（含 && || 原樣保留）
      let mut p := pos
      let mut parts : Array String := #[]
      while p < toks.size && toks[p]! != .word "]]" do
        parts := parts.push toks[p]!.raw
        p := p + 1
      if p ≥ toks.size then throw "[[ 缺少 ]]"
      parts := parts.push "]]"
      return (.simple (String.intercalate " " parts.toList), p + 1)
    | some (.word "if") =>
      let (cond, p1) ← parseList fuel toks (pos + 1) ["then"]
      let p2 ← expectWord toks p1 "then"
      let (thn, p3) ← parseList fuel toks p2 ["elif", "else", "fi"]
      match toks[p3]? with
      | some (.word "elif") =>
        -- elif 轉巢狀 if（把 elif 視為 if 重新解析）
        let toks' := toks.set! p3 (.word "if")
        let (els, p4) ← parseUnit fuel toks' p3 terms
        withRedirs fuel toks (.ifStmt cond thn els) p4
      | some (.word "else") =>
        let (els, p4) ← parseList fuel toks (p3 + 1) ["fi"]
        let p5 ← expectWord toks p4 "fi"
        withRedirs fuel toks (.ifStmt cond thn els) p5
      | some (.word "fi") =>
        withRedirs fuel toks (.ifStmt cond thn (.seq #[])) (p3 + 1)
      | _ => throw "if 缺少 fi"
    | some (.word "while") => parseWhile fuel toks pos terms false
    | some (.word "until") => parseWhile fuel toks pos terms true
    | some (.word "for") => parseFor fuel toks pos terms
    | some (.word "case") => parseCase fuel toks pos terms
    | some (.word "function") =>
      match toks[pos + 1]? with
      | some (.word name) =>
        let mut p := pos + 2
        if toks[p]? == some (.op "(") && toks[p + 1]? == some (.op ")") then
          p := p + 2
        p := skipSeps toks p
        let (body, p') ← parseUnit fuel toks p terms
        return (.funcDef name body, p')
      | _ => throw "function 後缺少名稱"
    | some (.word "{") =>
      let (body, p1) ← parseList fuel toks (pos + 1) ["}"]
      let p2 ← expectWord toks p1 "}"
      withRedirs fuel toks (.group body false) p2
    | some (.word name) =>
      -- 函數定義 name() body
      if toks[pos + 1]? == some (.op "(") && toks[pos + 2]? == some (.op ")")
          && !name.isEmpty && name.toList.all isNameChar
          && !(name.toList.head?.any Char.isDigit) then
        let p := skipSeps toks (pos + 3)
        let (body, p') ← parseUnit fuel toks p terms
        return (.funcDef name body, p')
      else parseSimple fuel toks pos terms
    | some _ => parseSimple fuel toks pos terms

private partial def parseWhile (fuel : Nat) (toks : Array STok) (pos : Nat)
    (_terms : List String) (isUntil : Bool) : Except String (Stmt × Nat) := do
  let (cond, p1) ← parseList fuel toks (pos + 1) ["do"]
  let p2 ← expectWord toks p1 "do"
  let (body, p3) ← parseList fuel toks p2 ["done"]
  let p4 ← expectWord toks p3 "done"
  withRedirs fuel toks (.whileStmt isUntil cond body) p4

private partial def parseFor (fuel : Nat) (toks : Array STok) (pos : Nat)
    (_terms : List String) : Except String (Stmt × Nat) := do
  -- C 式 for ((init; cond; step))
  if toks[pos + 1]? == some (.op "(") && toks[pos + 2]? == some (.op "(") then
    let mut p := pos + 3
    let mut parts : Array String := #["", "", ""]
    let mut idx := 0
    let mut cur := ""
    while p < toks.size
        && !(toks[p]! == .op ")" && toks[p + 1]? == some (.op ")")) do
      match toks[p]! with
      | .op ";" => parts := parts.set! idx cur; idx := idx + 1; cur := ""
      | t => cur := cur ++ " " ++ t.raw
      p := p + 1
    if p ≥ toks.size then throw "for (( 缺少 ))"
    parts := parts.set! idx cur
    p := skipSeps toks (p + 2)
    p ← expectWord toks p "do"
    let (body, p2) ← parseList fuel toks p ["done"]
    let p3 ← expectWord toks p2 "done"
    return (← withRedirs fuel toks (.forArith parts[0]! parts[1]! parts[2]! body) p3)
  match toks[pos + 1]? with
  | some (.word var) =>
    let mut p := pos + 2
    let mut words : Option (Array String) := none
    -- 可選 in 清單（同行或換行後）
    let pSave := p
    let pSkip := if toks[p]? == some .nl then p + 1 else p
    if toks[pSkip]? == some (.word "in") then
      p := pSkip + 1
      let mut ws : Array String := #[]
      while p < toks.size && !isSepTok toks[p]!
          && toks[p]! != .word "do" do
        match toks[p]! with
        | .word w => ws := ws.push w
        | t => throw s!"for 清單中非預期 token: {t.raw}"
        p := p + 1
      words := some ws
    else
      p := pSave
    p := skipSeps toks p
    p ← expectWord toks p "do"
    let (body, p2) ← parseList fuel toks p ["done"]
    let p3 ← expectWord toks p2 "done"
    withRedirs fuel toks (.forStmt var words body) p3
  | _ => throw "for 後缺少變數名"

private partial def parseCase (fuel : Nat) (toks : Array STok) (pos : Nat)
    (_terms : List String) : Except String (Stmt × Nat) := do
  match toks[pos + 1]? with
  | some (.word subject) =>
    let mut p := pos + 2
    if toks[p]? == some (.word "in") then p := p + 1
    let mut arms : Array (Array String × Stmt) := #[]
    while true do
      p := skipSeps toks p
      match toks[p]? with
      | some (.word "esac") => p := p + 1; break
      | some (.op "(") => p := p + 1  -- 可選左括號
      | _ => pure ()
      -- pattern 清單（| 分隔）至 )
      let mut pats : Array String := #[]
      while p < toks.size && toks[p]! != .op ")" do
        match toks[p]! with
        | .word w => pats := pats.push w
        | .op "|" => pure ()
        | t => throw s!"case pattern 非預期 token: {t.raw}"
        p := p + 1
      if p ≥ toks.size then throw "case 缺少 )"
      p := p + 1
      let (body, p') ← parseList fuel toks p [";;", "esac"]
      arms := arms.push (pats, body)
      p := p'
      if toks[p]? == some (.op ";;") then p := p + 1
    withRedirs fuel toks (.caseStmt subject arms) p
  | _ => throw "case 後缺少主詞"

private partial def parseSimple (_fuel : Nat) (toks : Array STok) (pos : Nat)
    (terms : List String) : Except String (Stmt × Nat) := do
  let mut p := pos
  let mut parts : Array String := #[]
  while p < toks.size do
    let t := toks[p]!
    if isSepTok t || isTermTok terms t then break
    match t with
    | .op "&&" => break
    | .op "||" => break
    | .op "&" =>
      parts := parts.push "&"
      p := p + 1
      break
    | .op ";;" => break
    | .op ")" => break
    | .word "}" =>
      if parts.isEmpty then break else parts := parts.push "}"; p := p + 1
    | _ => parts := parts.push t.raw; p := p + 1
  if parts.isEmpty then
    throw s!"非預期 token: {(toks[pos]?).map STok.raw |>.getD "EOF"}"
  return (.simple (String.intercalate " " parts.toList), p)
end

/-- 解析完整腳本文字成 Stmt。 -/
def parseScript (text : String) : Except String Stmt := do
  let toks ← lexScript text
  let fuel := toks.size * 4 + 100
  let (stmt, pos) ← parseList fuel toks 0 []
  let pos := skipSeps toks pos
  if pos < toks.size then
    throw s!"非預期 token: {toks[pos]!.raw}"
  return stmt


/-! ## FFI（app/c/leanux_sh_shim.c） -/

@[extern "leanux_sh_run_pipeline"]
opaque runPipelineFF (payload : @& ByteArray) (background capture : Bool) : IO ByteArray
@[extern "leanux_sh_waitpid"] opaque waitpidFF (pid : Int32) : IO Int32
@[extern "leanux_sh_chdir"] opaque chdirFF (path : @& String) : IO Bool
@[extern "leanux_sh_setenv"] opaque setenvFF (name val : @& String) : IO Bool
@[extern "leanux_sh_getcwd"] opaque getcwdFF : IO String
@[extern "leanux_sh_isatty_stdin"] opaque isattyStdinFF : IO Bool
@[extern "leanux_sh_getpid"] opaque getpidFF : IO Int32
@[extern "leanux_sh_waitpid_nohang"] opaque waitpidNohangFF (pid : Int32) : IO Int32
@[extern "leanux_sh_kill"] opaque killFF (pid sig : Int32) : IO Bool
@[extern "leanux_sh_unsetenv"] opaque unsetenvFF (name : @& String) : IO Bool

/-- pipeline 編碼（控制字元分隔，見 shim 註解）。 -/
def encodePipeline (cmds : Array (Array String × Array (String × String))) : ByteArray :=
  let stageStr (st : Array String × Array (String × String)) : String :=
    let args := String.intercalate "\x1f" st.1.toList
    if st.2.isEmpty then args
    else args ++ "\x03" ++ String.intercalate "\x1e"
      (st.2.map (fun r => r.1 ++ "\x1f" ++ r.2)).toList
  (String.intercalate "\x02" (cmds.map stageStr).toList).toUTF8

private def codeOf (b : ByteArray) : Nat :=
  if b.size ≥ 4 then
    b[0]!.toNat + b[1]!.toNat * 256 + b[2]!.toNat * 65536 + b[3]!.toNat * 16777216
  else 127

/-- 執行已展開的 pipeline；capture 時擷取最後一段 stdout。
    回 (exit code 或背景 pid, 擷取輸出)。 -/
def runExpanded (cmds : Array (Array String × Array (String × String)))
    (background capture : Bool) : IO (Nat × String) := do
  let b ← runPipelineFF (encodePipeline cmds) background capture
  return (codeOf b, String.fromUTF8? (b.extract 4 b.size) |>.getD "")

/-! ## Shell 狀態與 builtin -/

/-- 背景 job。 -/
structure Job where
  id : Nat
  pid : Nat
  cmd : String
  deriving Repr, BEq, Inhabited

structure State where
  env : Env := #[]
  lastCode : Nat := 0
  jobs : Array Job := #[]
  nextJobId : Nat := 1
  history : Array String := #[]
  shouldExit : Bool := false
  exitCode : Nat := 0
  /-- 已定義函數（名稱 -> body）。 -/
  functions : Array (String × Stmt) := #[]
  /-- 位置參數 $1..（$0 為 scriptName）。 -/
  positional : Array String := #[]
  scriptName : String := "lean-sh"
  /-- local 作用域堆疊：每層 (名稱, 舊值) 供函數結束還原。 -/
  locals : Array (Array (String × Option String)) := #[]
  funcDepth : Nat := 0
  loopDepth : Nat := 0
  sourceDepth : Nat := 0
  returnFlag : Bool := false
  returnCode : Nat := 0
  breakCount : Nat := 0
  continueCount : Nat := 0
  errexit : Bool := false
  xtrace : Bool := false
  /-- 上一命令是否豁免 set -e（&&/|| 短路、! 否定）。 -/
  errexitExempt : Bool := false
  /-- 命令替換 exit code（賦值命令傳播用）。 -/
  lastSubstCode : Nat := 0
  substRan : Bool := false
  /-- 輸入 redirect 載入的行佇列（read builtin 用）。 -/
  stdinQueue : Array String := #[]
  /-- 輸入 redirect 檔案（外部命令 stdin 用）。 -/
  stdinFile : Option String := none
  tmpCounter : Nat := 0
  deriving Inhabited

/-- 非阻塞回收已完成的背景 job，回 (新狀態, 完成通知文字)。 -/
def checkJobs (st : State) : IO (State × String) := do
  let mut remaining : Array Job := #[]
  let mut notes := ""
  for job in st.jobs do
    let code ← waitpidNohangFF job.pid.toInt32
    if code < 0 then remaining := remaining.push job
    else notes := notes ++ s!"[{job.id}]+ Done({code}) {job.cmd}\n"
  return ({ st with jobs := remaining }, notes)

/-- 依 %n / n / 無參數（最近一個）找 job。 -/
def findJob (st : State) (arg : Option String) : Option Job :=
  match arg with
  | none => st.jobs.back?
  | some a =>
    let n := (if a.startsWith "%" then a.drop 1 else a).toNat?
    n.bind fun id => st.jobs.find? (·.id == id)

def isBuiltin (name : String) : Bool :=
  ["cd", "pwd", "exit", "export", "echo", "wait", "env", "jobs", "fg", "bg",
   "history", "unset", "printf", "true", "false", ":", "test", "[", "[[",
   "read", "shift", "set", "local", "declare", "typeset", "readonly",
   "return", "break", "continue", "let", "eval", "source", ".", "command",
   "type", "exec", "kill"].contains name

private def splitEq (s : String) : Option (String × String) :=
  match s.splitOn "=" with
  | name :: rest => if rest.isEmpty then none else some (name, String.intercalate "=" rest)
  | _ => none

/-- 去頭尾空白。 -/
def trimLine (s : String) : String :=
  let isWs (c : Char) := c == ' ' || c == '\t' || c == '\n' || c == '\r'
  String.ofList ((s.toList.dropWhile isWs).reverse.dropWhile isWs |>.reverse)


/-! ## 展開與求值（v1.2：命令替換 / 算術 / 參數展開 / 函數 / 控制結構）

capture=true 時輸出彙整回傳（測試/命令替換/redirect 用）；
capture=false 時 builtin 輸出立即印出，避免與外部命令輸出順序錯亂。 -/

private def emitOut (capture : Bool) (out : String) : IO String := do
  if capture then return out
  if !out.isEmpty then
    IO.print out
    (← IO.getStdout).flush
  return ""

private def stripTrailingNewlines (s : String) : String :=
  String.ofList (s.toList.reverse.dropWhile (· == '\n') |>.reverse)

private def isWsChar (c : Char) : Bool := c == ' ' || c == '\t' || c == '\n'

/-- 去掉字串尾端 n 字元。 -/
private def strDropRight (s : String) (n : Nat) : String :=
  String.ofList (s.toList.take (s.length - n))

/-- 去掉字串頭端 n 字元（回 String）。 -/
private def strDrop (s : String) (n : Nat) : String :=
  String.ofList (s.toList.drop n)

/-- 切分欄位並回報頭尾是否有空白（word splitting 用）。 -/
private def splitFieldsInfo (s : String) : Bool × Array String × Bool :=
  let chars := s.toList
  let lead := chars.head?.any isWsChar
  let trail := chars.getLast?.any isWsChar
  let parts := (s.splitOn " ").flatMap (fun p => p.splitOn "\t")
    |>.flatMap (fun p => p.splitOn "\n") |>.filter (!·.isEmpty)
  (lead, parts.toArray, trail)

/-- 特殊變數值（$0 $1 $@ $# $? $$ $- $! 與一般名稱）。 -/
private def specialValue (st : State) (name : String) : Option String :=
  match name with
  | "0" => some st.scriptName
  | "#" => some (toString st.positional.size)
  | "@" => some (String.intercalate " " st.positional.toList)
  | "*" => some (String.intercalate " " st.positional.toList)
  | "?" => some (toString st.lastCode)
  | "-" => some ((if st.errexit then "e" else "") ++ (if st.xtrace then "x" else ""))
  | "!" => some (st.jobs.back?.map (fun j => toString j.pid) |>.getD "")
  | _ =>
    match name.toNat? with
    | some n =>
      if n ≥ 1 && n ≤ st.positional.size then some st.positional[n - 1]!
      else if name.toList.all Char.isDigit && !name.isEmpty then some ""
      else none
    | none => none

private def varValue (st : State) (name : String) : String :=
  (specialValue st name).getD (envGet st.env name)

private def varIsSet (st : State) (name : String) : Bool :=
  (specialValue st name).isSome
    || (st.env.find? (·.1 == name)).isSome

/-- glob pattern 移除前綴/後綴（${var#pat} 等）。 -/
private def removePrefixPat (pat s : String) (longest : Bool) : String :=
  let chars := s.toList
  let candidates := (List.range (chars.length + 1)).filter fun n =>
    globMatch pat (String.ofList (chars.take n))
  match candidates with
  | [] => s
  | _ =>
    let n := if longest then candidates.getLast! else candidates.head!
    String.ofList (chars.drop n)

private def removeSuffixPat (pat s : String) (longest : Bool) : String :=
  let chars := s.toList
  let candidates := (List.range (chars.length + 1)).filter fun n =>
    globMatch pat (String.ofList (chars.drop (chars.length - n)))
  match candidates with
  | [] => s
  | _ =>
    let n := if longest then candidates.getLast! else candidates.head!
    String.ofList (chars.take (chars.length - n))

/-- ${var/pat/repl}（all=true 為 //）：找最早、最長的 glob 匹配段替換。 -/
private partial def substPat (pat repl s : String) (all : Bool) : String :=
  go s.toList
where
  go : List Char → String
    | [] => ""
    | chars@(_ :: rest) =>
      -- 在目前位置找最長匹配
      let lens := (List.range (chars.length + 1)).filter fun n =>
        n > 0 && globMatch pat (String.ofList (chars.take n))
      match lens.getLast? with
      | some n =>
        repl ++ (if all then go (chars.drop n)
                 else String.ofList (chars.drop n))
      | none => String.ofList [chars.head!] ++ go rest

/-- printf 格式子集：%s %d %i %u %x %X %o %c %f %%，寬度/精度/旗標 - 0 + 空格。 -/
partial def printfFormat (fmt : String) (args : Array String) : String :=
  go fmt.toList 0 ""
where
  pad (s : String) (width : Nat) (left zero : Bool) : String :=
    if s.length ≥ width then s
    else
      let fill := String.ofList (List.replicate (width - s.length)
        (if zero && !left then '0' else ' '))
      if left then s ++ fill
      else if zero && (s.startsWith "-" || s.startsWith "+") then
        (s.take 1).toString ++ fill ++ strDrop s 1
      else fill ++ s
  unescape : List Char → String × List Char
    | 'n' :: rest => ("\n", rest)
    | 't' :: rest => ("\t", rest)
    | 'r' :: rest => ("\r", rest)
    | '\\' :: rest => ("\\", rest)
    | c :: rest => (String.ofList [c], rest)
    | [] => ("", [])
  go : List Char → Nat → String → String
    | [], _, acc => acc
    | '\\' :: rest, ai, acc =>
      let (esc, rest') := unescape rest
      go rest' ai (acc ++ esc)
    | '%' :: '%' :: rest, ai, acc => go rest ai (acc ++ "%")
    | '%' :: rest, ai, acc =>
      let (flags, rest1) := rest.span (fun c => "-0+ #".contains c)
      let (widthDs, rest2) := rest1.span Char.isDigit
      let (prec, rest3) := match rest2 with
        | '.' :: r =>
          let (ds, r') := r.span Char.isDigit
          ((String.ofList ds).toNat?, r')
        | _ => (none, rest2)
      match rest3 with
      | conv :: rest4 =>
        let arg := args[ai]?.getD ""
        let width := (String.ofList widthDs).toNat?.getD 0
        let left := flags.contains '-'
        let zero := flags.contains '0'
        let body := match conv with
          | 's' => match prec with
            | some p => (arg.take p).toString
            | none => arg
          | 'c' => (arg.take 1).toString
          | 'd' | 'i' =>
            let n := arg.toInt?.getD 0
            let sign := if n < 0 then "-" else if flags.contains '+' then "+"
              else if flags.contains ' ' then " " else ""
            sign ++ toString n.natAbs
          | 'u' => toString (arg.toInt?.getD 0).natAbs
          | 'x' => Nat.toDigits 16 (arg.toInt?.getD 0).natAbs |> String.ofList
          | 'X' => (Nat.toDigits 16 (arg.toInt?.getD 0).natAbs |> String.ofList).toUpper
          | 'o' => Nat.toDigits 8 (arg.toInt?.getD 0).natAbs |> String.ofList
          | 'f' =>
            let f : Float := match arg.splitOn "." with
              | [i] => (i.toInt?.getD 0).toFloat
              | [i, frac] =>
                let neg := i.startsWith "-"
                let ip := (i.toInt?.getD 0).natAbs.toFloat
                let fp := (frac.toNat?.getD 0).toFloat
                  / (10.0 ^ frac.length.toFloat)
                if neg then -(ip + fp) else ip + fp
              | _ => 0.0
            let p := prec.getD 6
            let scale : Float := 10.0 ^ p.toFloat
            let rounded := Float.round (f * scale) / scale
            let s := toString rounded
            -- 補齊小數位數
            match s.splitOn "." with
            | [intPart] => intPart ++ "." ++ String.ofList (List.replicate p '0')
            | [intPart, frac] =>
              intPart ++ "." ++ ((frac ++ String.ofList (List.replicate p '0')).take p).toString
            | _ => s
          | 'b' =>
            -- %b：展開 arg 中的跳脫
            let rec ub : Nat → List Char → String
              | 0, _ => ""
              | _ + 1, [] => ""
              | fuel + 1, '\\' :: r => let (e, r') := unescape r; e ++ ub fuel r'
              | fuel + 1, c :: r => String.ofList [c] ++ ub fuel r
            ub (arg.length + 1) arg.toList
          | _ => "%" ++ String.ofList [conv]
        go rest4 (ai + 1) (acc ++ pad body width left zero)
      | [] => acc ++ "%"
    | c :: rest, ai, acc => go rest ai (acc ++ String.ofList [c])

/-- printf builtin 本體：格式重複套用至參數用完。 -/
partial def printfBuiltin (args : Array String) : Nat × String :=
  match args[0]? with
  | none => (1, "lean-sh: printf: 缺少格式\n")
  | some fmt =>
    let rest := args.extract 1 args.size
    if rest.isEmpty then (0, printfFormat fmt #[])
    else
      let convCount := (fmt.toList.filter (· == '%')).length
        - 2 * ((fmt.splitOn "%%").length - 1)
      let per := if convCount == 0 then rest.size else convCount
      let rec go (i : Nat) (acc : String) : String :=
        if i ≥ rest.size then acc
        else go (i + per)
          (acc ++ printfFormat fmt (rest.extract i (min (i + per) rest.size)))
      (0, go 0 "")

/-- test / [ ] 求值（IO：檔案檢查）。 -/
partial def testEval (args : Array String) : IO Bool := do
  let (v, _) ← parseOr args.toList
  return v
where
  fileCheck (op path : String) : IO Bool := do
    let fp : System.FilePath := path
    match op with
    | "-e" => fp.pathExists
    | "-f" => do
      if ← fp.pathExists then
        let md ← fp.metadata
        return md.type == .file
      return false
    | "-d" => do
      if ← fp.pathExists then
        let md ← fp.metadata
        return md.type == .dir
      return false
    | "-s" => do
      if ← fp.pathExists then
        let md ← fp.metadata
        return md.byteSize > 0
      return false
    | "-r" | "-w" | "-x" => fp.pathExists  -- 權限位元子集：存在即真（見 README）
    | "-L" | "-h" => do
      if ← fp.pathExists then
        let md ← fp.metadata
        return md.type == .symlink
      return false
    | _ => return false
  parseOr : List String → IO (Bool × List String)
    | [] => return (false, [])
    | toks => do
      let (v0, rest0) ← parseAnd toks
      let mut v := v0
      let mut rest := rest0
      while rest.head? == some "-o" do
        let (v2, rest') ← parseAnd (rest.drop 1)
        v := v || v2; rest := rest'
      return (v, rest)
  parseAnd : List String → IO (Bool × List String)
    | [] => return (false, [])
    | toks => do
      let (v0, rest0) ← parseNot toks
      let mut v := v0
      let mut rest := rest0
      while rest.head? == some "-a" do
        let (v2, rest') ← parseNot (rest.drop 1)
        v := v && v2; rest := rest'
      return (v, rest)
  parseNot : List String → IO (Bool × List String)
    | "!" :: rest => do
      let (v, rest') ← parseNot rest
      return (!v, rest')
    | "(" :: rest => do
      let (v, rest') ← parseOr rest
      return (v, if rest'.head? == some ")" then rest'.drop 1 else rest')
    | toks => parsePrim toks
  parsePrim : List String → IO (Bool × List String)
    | [] => return (false, [])
    | [single] => return (!single.isEmpty, [])
    | op :: arg :: rest =>
      if ["-e", "-f", "-d", "-s", "-r", "-w", "-x", "-L", "-h"].contains op then
        return (← fileCheck op arg, rest)
      else if op == "-z" then return (arg.isEmpty, rest)
      else if op == "-n" then return (!arg.isEmpty, rest)
      else if ["=", "==", "!=", "-eq", "-ne", "-lt", "-le", "-gt", "-ge"].contains arg then
        match rest with
        | rhs :: rest' =>
          let v := match arg with
            | "=" | "==" => op == rhs
            | "!=" => op != rhs
            | "-eq" => (op.toInt?.getD 0) == (rhs.toInt?.getD 0)
            | "-ne" => (op.toInt?.getD 0) != (rhs.toInt?.getD 0)
            | "-lt" => (op.toInt?.getD 0) < (rhs.toInt?.getD 0)
            | "-le" => (op.toInt?.getD 0) ≤ (rhs.toInt?.getD 0)
            | "-gt" => (op.toInt?.getD 0) > (rhs.toInt?.getD 0)
            | _ => (op.toInt?.getD 0) ≥ (rhs.toInt?.getD 0)
          return (v, rest')
        | [] => return (false, [])
      else return (!op.isEmpty, arg :: rest)

/-- [[ ]] 求值子集：等號右側為 glob pattern，邏輯運算與檔案檢查。 -/
partial def bracketEval (args : Array String) : IO Bool := do
  let (v, _) ← parseOr args.toList
  return v
where
  parseOr : List String → IO (Bool × List String)
    | [] => return (false, [])
    | toks => do
      let (v0, rest0) ← parseAnd toks
      let mut v := v0
      let mut rest := rest0
      while rest.head? == some "||" do
        let (v2, rest') ← parseAnd (rest.drop 1)
        v := v || v2; rest := rest'
      return (v, rest)
  parseAnd : List String → IO (Bool × List String)
    | [] => return (false, [])
    | toks => do
      let (v0, rest0) ← parseNot toks
      let mut v := v0
      let mut rest := rest0
      while rest.head? == some "&&" do
        let (v2, rest') ← parseNot (rest.drop 1)
        v := v && v2; rest := rest'
      return (v, rest)
  parseNot : List String → IO (Bool × List String)
    | "!" :: rest => do
      let (v, rest') ← parseNot rest
      return (!v, rest')
    | "(" :: rest => do
      let (v, rest') ← parseOr rest
      return (v, if rest'.head? == some ")" then rest'.drop 1 else rest')
    | toks => parsePrim toks
  parsePrim : List String → IO (Bool × List String)
    | [] => return (false, [])
    | [single] => return (!single.isEmpty, [])
    | op :: arg :: rest =>
      if ["-e", "-f", "-d", "-s", "-z", "-n"].contains op then
        return (← testEval #[op, arg], rest)
      else if ["=", "==", "!=", "<", ">", "-eq", "-ne", "-lt", "-le", "-gt", "-ge"].contains arg then
        match rest with
        | rhs :: rest' =>
          let v := match arg with
            | "=" | "==" => globMatch rhs op
            | "!=" => !globMatch rhs op
            | "<" => op < rhs
            | ">" => op > rhs
            | "-eq" => (op.toInt?.getD 0) == (rhs.toInt?.getD 0)
            | "-ne" => (op.toInt?.getD 0) != (rhs.toInt?.getD 0)
            | "-lt" => (op.toInt?.getD 0) < (rhs.toInt?.getD 0)
            | "-le" => (op.toInt?.getD 0) ≤ (rhs.toInt?.getD 0)
            | "-gt" => (op.toInt?.getD 0) > (rhs.toInt?.getD 0)
            | _ => (op.toInt?.getD 0) ≥ (rhs.toInt?.getD 0)
          return (v, rest')
        | [] => return (false, [])
      else return (!op.isEmpty, arg :: rest)

/-- 原始 word 文字 -> Word（段）；解析失敗回單段字面。 -/
private def rawToWord (raw : String) : Word :=
  match tokenize raw with
  | .ok toks =>
    match (toks[0]? : Option Token) with
    | some (.word w) => w
    | _ => #[⟨raw, true, false⟩]
  | .error _ => #[⟨raw, true, false⟩]

private def argvToPipeline (argv : Array String) : Pipeline :=
  ⟨#[⟨argv.map (fun a => #[⟨a, false, true⟩]), #[]⟩], false, ";"⟩

mutual
/-- 展開文字中的 $ 形式與反引號（IO：命令替換/算術賦值）。
    錯誤（除以零、${var:?}）以 IO.Error 拋出。 -/
partial def expandTextIO (st : State) (s : String) : IO (State × String) :=
  expandGo st s.toList

partial def expandGo (st : State) : List Char → IO (State × String)
  | [] => return (st, "")
  | '$' :: '(' :: '(' :: rest => do
    let (seg, rest') := scanBalanced '(' ')' 2 rest
    let expr := strDropRight seg 2
    let (st, expr') ← expandTextIO st expr
    match evalArith st.env expr' with
    | .error e => throw (IO.userError s!"lean-sh: {e}")
    | .ok (v, env') =>
      let (st, tail) ← expandGo { st with env := env' } rest'
      return (st, toString v ++ tail)
  | '$' :: '(' :: rest => do
    let (seg, rest') := scanBalanced '(' ')' 1 rest
    let inner := strDropRight seg 1
    let sub := { st with shouldExit := false, returnFlag := false,
                         breakCount := 0, continueCount := 0 }
    let (_, code, out) ← evalScriptText sub inner true
    let st := { st with lastSubstCode := code, substRan := true }
    let (st, tail) ← expandGo st rest'
    return (st, stripTrailingNewlines out ++ tail)
  | '$' :: '{' :: rest => do
    let (seg, rest') := scanBalanced '{' '}' 1 rest
    let inner := strDropRight seg 1
    let (st, val) ← expandParam st inner
    let (st, tail) ← expandGo st rest'
    return (st, val ++ tail)
  | '`' :: rest => do
    let (seg, rest') := scanBacktick rest
    let inner := strDropRight (strDrop seg 1) 1
    -- 反引號內 \$ \` \\ 先還原一層
    let inner := inner.replace "\\$" "$" |>.replace "\\`" "`"
      |>.replace "\\\\" "\\"
    let sub := { st with shouldExit := false, returnFlag := false,
                         breakCount := 0, continueCount := 0 }
    let (_, code, out) ← evalScriptText sub inner true
    let st := { st with lastSubstCode := code, substRan := true }
    let (st, tail) ← expandGo st rest'
    return (st, stripTrailingNewlines out ++ tail)
  | '$' :: c :: rest => do
    if isNameChar c && !c.isDigit then
      let (name, rest') := (c :: rest).span isNameChar
      let (st, tail) ← expandGo st rest'
      return (st, varValue st (String.ofList name) ++ tail)
    else if c.isDigit || "@*#?$!-".contains c then
      let (st, tail) ← expandGo st rest
      let pid ← getpidFF
      let v := if c == '$' then toString pid.toNatClampNeg
        else varValue st (String.ofList [c])
      return (st, v ++ tail)
    else
      let (st, tail) ← expandGo st (c :: rest)
      return (st, "$" ++ tail)
  | c :: rest => do
    let (st, tail) ← expandGo st rest
    return (st, String.ofList [c] ++ tail)

/-- ${...} 參數展開。 -/
partial def expandParam (st : State) (inner : String) : IO (State × String) := do
  -- ${#} ${#@} ${#var} 長度/個數
  if inner.startsWith "#" && inner.length > 1 then
    let rest := strDrop inner 1
    if rest == "@" || rest == "*" then
      return (st, toString st.positional.size)
    if rest.toList.all isNameChar then
      return (st, toString (varValue st rest).length)
  if inner == "#" then return (st, toString st.positional.size)
  -- 名稱部分
  let chars := inner.toList
  let (nameChars, restChars) := match chars with
    | c :: _ =>
      if c.isDigit then chars.span Char.isDigit
      else if "@*#?$!-".contains c then ([c], chars.drop 1)
      else chars.span isNameChar
    | [] => ([], [])
  let name := String.ofList nameChars
  let rest := String.ofList restChars
  let pid ← getpidFF
  let value := if name == "$" then toString pid.toNatClampNeg
    else varValue st name
  let isSet := varIsSet st name
  let nonEmpty := isSet && !value.isEmpty
  -- 運算子判讀（長者優先）
  let ops : List String := [":-", ":=", ":+", ":?", "##", "%%", "//", "^^",
              ",,", "-", "=", "+", "?", "#", "%", "/", ":", "^", ","]
  let op := ops.find? (fun o => rest.startsWith o)
  match op with
  | none =>
    if rest.isEmpty then return (st, value)
    throw (IO.userError ("lean-sh: ${" ++ inner ++ "}: 不支援的展開"))
  | some o =>
    let arg := strDrop rest o.length
    match o with
    | ":-" => if nonEmpty then return (st, value) else expandTextIO st arg
    | "-" => if isSet then return (st, value) else expandTextIO st arg
    | ":=" =>
      if nonEmpty then return (st, value)
      else
        let (st, v) ← expandTextIO st arg
        return ({ st with env := envSet st.env name v }, v)
    | "=" =>
      if isSet then return (st, value)
      else
        let (st, v) ← expandTextIO st arg
        return ({ st with env := envSet st.env name v }, v)
    | ":+" => if nonEmpty then expandTextIO st arg else return (st, "")
    | "+" => if isSet then expandTextIO st arg else return (st, "")
    | ":?" =>
      if nonEmpty then return (st, value)
      else
        let (_, msg) ← expandTextIO st arg
        throw (IO.userError s!"lean-sh: {name}: {if msg.isEmpty then "parameter null or not set" else msg}")
    | "?" =>
      if isSet then return (st, value)
      else
        let (_, msg) ← expandTextIO st arg
        throw (IO.userError s!"lean-sh: {name}: {if msg.isEmpty then "parameter not set" else msg}")
    | "#" =>
      let (st, pat) ← expandTextIO st arg
      return (st, removePrefixPat pat value false)
    | "##" =>
      let (st, pat) ← expandTextIO st arg
      return (st, removePrefixPat pat value true)
    | "%" =>
      let (st, pat) ← expandTextIO st arg
      return (st, removeSuffixPat pat value false)
    | "%%" =>
      let (st, pat) ← expandTextIO st arg
      return (st, removeSuffixPat pat value true)
    | "/" =>
      -- /pat/repl（repl 可省略）
      match arg.splitOn "/" with
      | pat :: replParts =>
        let (st, pat') ← expandTextIO st pat
        let (st, repl) ← expandTextIO st (String.intercalate "/" replParts)
        return (st, substPat pat' repl value false)
      | [] => return (st, value)
    | "//" =>
      match arg.splitOn "/" with
      | pat :: replParts =>
        let (st, pat') ← expandTextIO st pat
        let (st, repl) ← expandTextIO st (String.intercalate "/" replParts)
        return (st, substPat pat' repl value true)
      | [] => return (st, value)
    | "^^" => return (st, value.toUpper)
    | ",," => return (st, value.toLower)
    | "^" => return (st, (value.take 1).toString.toUpper ++ strDrop value 1)
    | "," => return (st, (value.take 1).toString.toLower ++ strDrop value 1)
    | ":" =>
      -- 子字串 ${var:offset} ${var:offset:length}（負 offset 需空格，子集支援 -N）
      let parts := arg.splitOn ":"
      let offsetStr := trimWs (parts[0]?.getD "0")
      let offset := offsetStr.toInt?.getD 0
      let start := if offset < 0 then
          if value.length ≥ offset.natAbs then value.length - offset.natAbs else 0
        else offset.toNat
      match parts[1]? with
      | some lenStr =>
        let len := ((trimWs lenStr).toInt?.getD 0).toNat
        return (st, ((strDrop value start).take len).toString)
      | none => return (st, strDrop value start)
    | _ => return (st, value)

/-- 展開 Word 成欄位陣列（word splitting + glob + "$@"）。 -/
partial def expandWordIO (st : State) (w : Word) : IO (State × Array String) := do
  -- $'...' ANSI-C 引號：段 "$" + 單引號段
  let segs := w.toList
  let mut st := st
  let mut fields : Array String := #[]
  let mut cur : Option String := none
  let mut first := true
  let mut idx := 0
  while idx < segs.length do
    let seg := segs[idx]!
    if seg.text.endsWith "$" && !seg.quoted && idx + 1 < segs.length
        && segs[idx + 1]!.quoted && !segs[idx + 1]!.expand then
      cur := some ((cur.getD "") ++ strDropRight seg.text 1)
      -- $'...' 跳脫展開
      let raw := segs[idx + 1]!.text
      let mut out := ""
      let mut chars := raw.toList
      while !chars.isEmpty do
        match chars with
        | '\\' :: 'n' :: r => out := out ++ "\n"; chars := r
        | '\\' :: 't' :: r => out := out ++ "\t"; chars := r
        | '\\' :: 'r' :: r => out := out ++ "\r"; chars := r
        | '\\' :: '\\' :: r => out := out ++ "\\"; chars := r
        | '\\' :: c :: r => out := out ++ String.ofList [c]; chars := r
        | c :: r => out := out ++ String.ofList [c]; chars := r
        | [] => chars := []
      cur := some ((cur.getD "") ++ out)
      idx := idx + 2
      first := false
      continue
    -- 開頭 ~ 展開（第一段未加引號）
    let segText := if first && !seg.quoted
        && (seg.text == "~" || seg.text.startsWith "~/") then
        envGet st.env "HOME" ++ strDrop seg.text 1
      else seg.text
    first := false
    if !seg.expand then
      cur := some ((cur.getD "") ++ segText)
    else if seg.quoted && (segText == "$@" || segText == "${@}") then
      if st.positional.isEmpty then
        pure ()
      else
        cur := some ((cur.getD "") ++ st.positional[0]!)
        for p in st.positional.extract 1 (st.positional.size - 1) do
          fields := fields.push (cur.getD "")
          cur := some p
        if st.positional.size > 1 then
          fields := fields.push (cur.getD "")
          cur := some st.positional[st.positional.size - 1]!
    else if seg.quoted then
      let (st', v) ← expandTextIO st segText
      st := st'
      cur := some ((cur.getD "") ++ v)
    else
      let (st', v) ← expandTextIO st segText
      st := st'
      if !v.isEmpty then
        let (lead, parts, trail) := splitFieldsInfo v
        if parts.isEmpty then
          -- 全空白：結束目前欄位
          if cur.isSome then
            fields := fields.push (cur.getD ""); cur := none
        else
          if lead && cur.isSome then
            fields := fields.push (cur.getD ""); cur := none
          cur := some ((cur.getD "") ++ parts[0]!)
          for p in parts.extract 1 (parts.size - 1) do
            fields := fields.push (cur.getD "")
            cur := some p
          if parts.size > 1 then
            fields := fields.push (cur.getD "")
            cur := some parts[parts.size - 1]!
          if trail then
            fields := fields.push (cur.getD ""); cur := none
    idx := idx + 1
  if cur.isSome then fields := fields.push (cur.getD "")
  -- glob
  if wordHasGlob w then
    let mut out : Array String := #[]
    for f in fields do
      if f.contains '*' || f.contains '?' then
        out := out ++ (← expandGlob f)
      else out := out.push f
    fields := out
  return (st, fields)

/-- 展開 Word 成單一字串（賦值/redirect/case 主詞，不切分不 glob）。 -/
partial def expandWordSingleIO (st : State) (w : Word) : IO (State × String) := do
  let mut st := st
  let mut out := ""
  let mut first := true
  for seg in w do
    let segText := if first && !seg.quoted
        && (seg.text == "~" || seg.text.startsWith "~/") then
        envGet st.env "HOME" ++ strDrop seg.text 1
      else seg.text
    first := false
    if seg.expand then
      let (st', v) ← expandTextIO st segText
      st := st'; out := out ++ v
    else out := out ++ segText
  return (st, out)

/-- 展開 argv：前綴賦值與 local/export 賦值參數不切分，其餘切分+glob。 -/
partial def expandArgvIO (st : State) (argv : Array Word)
    : IO (State × Array String) := do
  let mut st := st
  let mut out : Array String := #[]
  let mut prefixPhase := true
  let mut cmdName := ""
  for w in argv do
    let rawText := String.join (w.map (·.text)).toList
    let isAssign := (asAssignment rawText).isSome
      && !(w[0]?.any (·.quoted))
    if prefixPhase && isAssign then
      let (st', v) ← expandWordSingleIO st w
      st := st'; out := out.push v
    else if ["local", "export", "declare", "typeset", "readonly"].contains cmdName
        && isAssign then
      let (st', v) ← expandWordSingleIO st w
      st := st'; out := out.push v
    else
      let (st', fields) ← expandWordIO st w
      st := st'
      if prefixPhase && !fields.isEmpty then
        cmdName := fields[0]!
        prefixPhase := false
      out := out ++ fields
  return (st, out)

/-- 執行 builtin（argv 已展開）。回 (狀態, code, 輸出)。 -/
partial def runBuiltin (st : State) (argv : Array String) (capture : Bool)
    : IO (State × Nat × String) := do
  let args := argv.extract 1 argv.size
  match argv[0]? with
  | some "cd" =>
    let target := match args[0]? with
      | some "-" => envGet st.env "OLDPWD"
      | some d => d
      | none => envGet st.env "HOME"
    if target.isEmpty then
      return (st, 1, "lean-sh: cd: HOME/OLDPWD 未設定\n")
    let oldPwd ← getcwdFF
    if ← chdirFF target then
      let cwd ← getcwdFF
      let st := { st with env := envSet (envSet st.env "OLDPWD" oldPwd) "PWD" cwd }
      return (st, 0, if args[0]? == some "-" then cwd ++ "\n" else "")
    else return (st, 1, s!"lean-sh: cd: {target}: No such file or directory\n")
  | some "pwd" => return (st, 0, (← getcwdFF) ++ "\n")
  | some "exit" =>
    let code := args[0]?.bind (fun a => a.toInt?.map (fun n => n.toNat % 256))
      |>.getD st.lastCode
    return ({ st with shouldExit := true, exitCode := code }, code, "")
  | some "export" =>
    if args.isEmpty || args[0]? == some "-p" then
      let lines := st.env.map (fun p => s!"declare -x {p.1}=\"{p.2}\"\n")
      return (st, 0, String.join lines.toList)
    let mut st := st
    for a in args do
      if a == "-n" then pure ()
      else if let some (name, val) := splitEq a then
        st := { st with env := envSet st.env name val }
        let _ ← setenvFF name val
      else
        -- export VAR：確保已在環境中（未設定則設空）
        if (st.env.find? (·.1 == a)).isNone then
          st := { st with env := envSet st.env a "" }
        let _ ← setenvFF a (envGet st.env a)
    return (st, 0, "")
  | some "unset" =>
    let mut st := st
    for a in args do
      if a.startsWith "-" then pure ()
      else
        st := { st with env := st.env.filter (·.1 != a),
                        functions := st.functions.filter (·.1 != a) }
        let _ ← unsetenvFF a
    return (st, 0, "")
  | some "echo" =>
    let mut noNl := false
    let mut esc := false
    let mut rest := args
    while !rest.isEmpty && (rest[0]! == "-n" || rest[0]! == "-e"
        || rest[0]! == "-E" || rest[0]! == "-ne" || rest[0]! == "-en") do
      if rest[0]!.contains 'n' then noNl := true
      if rest[0]!.contains 'e' then esc := true
      if rest[0]! == "-E" then esc := false
      rest := rest.extract 1 rest.size
    let mut text := String.intercalate " " rest.toList
    if esc then
      text := text.replace "\\n" "\n" |>.replace "\\t" "\t"
        |>.replace "\\r" "\r" |>.replace "\\\\" "\\"
    return (st, 0, text ++ (if noNl then "" else "\n"))
  | some "printf" =>
    let (code, out) := printfBuiltin args
    return (st, code, out)
  | some "env" =>
    if args.isEmpty then
      return (st, 0, String.join (st.env.map (fun p => p.1 ++ "=" ++ p.2 ++ "\n")).toList)
    -- env VAR=val cmd...：交 pipeline 執行（賦值前綴邏輯）
    evalPipeline st (argvToPipeline args) capture true
  | some "wait" =>
    match args[0]? with
    | none =>
      let mut code := 0
      for job in st.jobs do
        code := (← waitpidFF job.pid.toInt32).toNatClampNeg
      return ({ st with jobs := #[] }, code, "")
    | some a =>
      match findJob st (some a) with
      | some job =>
        let code ← waitpidFF job.pid.toInt32
        return ({ st with jobs := st.jobs.filter (·.id != job.id) },
                code.toNatClampNeg, "")
      | none =>
        match a.toNat? with
        | some pid =>
          let code ← waitpidFF pid.toInt32
          return (st, code.toNatClampNeg, "")
        | none => return (st, 127, s!"lean-sh: wait: {a}: 不是 job 或 pid\n")
  | some "jobs" =>
    let (st, notes) ← checkJobs st
    let lines := st.jobs.map fun j => s!"[{j.id}] {j.pid} Running {j.cmd}\n"
    return (st, 0, notes ++ String.join lines.toList)
  | some "fg" =>
    match findJob st args[0]? with
    | none => return (st, 1, "lean-sh: fg: 無此 job\n")
    | some job =>
      let _ ← killFF job.pid.toInt32 18
      let code ← waitpidFF job.pid.toInt32
      let st := { st with jobs := st.jobs.filter (·.id != job.id) }
      return (st, code.toNatClampNeg, s!"[{job.id}] {job.cmd}\n")
  | some "bg" =>
    match findJob st args[0]? with
    | none => return (st, 1, "lean-sh: bg: 無此 job\n")
    | some job =>
      let _ ← killFF job.pid.toInt32 18
      return (st, 0, s!"[{job.id}] {job.pid} {job.cmd} &\n")
  | some "kill" =>
    let mut sig := 15
    let mut targets := args
    if !targets.isEmpty && targets[0]!.startsWith "-" then
      let s := strDrop targets[0]! 1
      sig := match s with
        | "TERM" => 15 | "KILL" => 9 | "INT" => 2 | "HUP" => 1
        | "CONT" => 18 | "STOP" => 19 | "USR1" => 10 | "USR2" => 12
        | _ => s.toNat?.getD 15
      targets := targets.extract 1 targets.size
    let mut code := 0
    for t in targets do
      let pid := match findJob st (some t) with
        | some job => job.pid
        | none => t.toNat?.getD 0
      if pid == 0 || !(← killFF pid.toInt32 sig.toInt32) then code := 1
    return (st, code, if code == 0 then "" else "lean-sh: kill: 失敗\n")
  | some "history" =>
    if args[0]? == some "-c" then return ({ st with history := #[] }, 0, "")
    let lines := st.history.mapIdx fun i h => s!"{i + 1}  {h}\n"
    return (st, 0, String.join lines.toList)
  | some "true" => return (st, 0, "")
  | some "false" => return (st, 1, "")
  | some ":" => return (st, 0, "")
  | some "test" =>
    return (st, if ← testEval args then 0 else 1, "")
  | some "[" =>
    if args.back? == some "]" then
      return (st, if ← testEval (args.extract 0 (args.size - 1)) then 0 else 1, "")
    return (st, 2, "lean-sh: [: 缺少 ]\n")
  | some "[[" =>
    if args.back? == some "]]" then
      return (st, if ← bracketEval (args.extract 0 (args.size - 1)) then 0 else 1, "")
    return (st, 2, "lean-sh: [[: 缺少 ]]\n")
  | some "read" =>
    let mut vars : Array String := #[]
    let mut prompt := ""
    let mut i := 0
    while i < args.size do
      let a := args[i]!
      if a == "-r" || a == "-s" then i := i + 1
      else if a == "-p" then prompt := args[i + 1]?.getD ""; i := i + 2
      else if a.startsWith "-" && a.length > 1 then i := i + 1
      else vars := vars.push a; i := i + 1
    if vars.isEmpty then vars := #["REPLY"]
    if !prompt.isEmpty then IO.eprint prompt
    let (st, lineOpt) ←
      if !st.stdinQueue.isEmpty then
        pure ({ st with stdinQueue := st.stdinQueue.extract 1 st.stdinQueue.size },
              some st.stdinQueue[0]!)
      else do
        let line ← (← IO.getStdin).getLine
        pure (st, if line.isEmpty then none
          else some (stripTrailingNewlines line))
    match lineOpt with
    | none =>
      let mut st := st
      for v in vars do st := { st with env := envSet st.env v "" }
      return (st, 1, "")
    | some line =>
      let fields := (splitFieldsInfo line).2.1
      let mut st := st
      for idx in List.range vars.size do
        let v := vars[idx]!
        let value := if idx + 1 == vars.size then
            String.intercalate " " (fields.extract idx fields.size).toList
          else fields[idx]?.getD ""
        st := { st with env := envSet st.env v value }
      return (st, 0, "")
  | some "shift" =>
    let n := args[0]?.bind String.toNat? |>.getD 1
    if n > st.positional.size then
      return (st, 1, "lean-sh: shift: 移位量超過參數數\n")
    return ({ st with positional := st.positional.extract n st.positional.size }, 0, "")
  | some "set" =>
    if args.isEmpty then
      let lines := st.env.map (fun p => s!"{p.1}={p.2}\n")
      return (st, 0, String.join lines.toList)
    let mut st := st
    let mut i := 0
    let mut positional : Option (Array String) := none
    while i < args.size do
      let a := args[i]!
      if a == "--" then
        positional := some (args.extract (i + 1) args.size); i := args.size
      else if a == "-e" then st := { st with errexit := true }; i := i + 1
      else if a == "+e" then st := { st with errexit := false }; i := i + 1
      else if a == "-x" then st := { st with xtrace := true }; i := i + 1
      else if a == "+x" then st := { st with xtrace := false }; i := i + 1
      else if a == "-o" || a == "+o" then
        match args[i + 1]? with
        | some "errexit" => st := { st with errexit := a == "-o" }; i := i + 2
        | some "xtrace" => st := { st with xtrace := a == "-o" }; i := i + 2
        | some _ => i := i + 2
        | none =>
          return (st, 0, s!"errexit\t{if st.errexit then "on" else "off"}\nxtrace\t{if st.xtrace then "on" else "off"}\n")
      else if a.startsWith "-" && a.length > 1 && a.toList.all (fun c => "-exu".contains c) then
        if a.contains 'e' then st := { st with errexit := true }
        if a.contains 'x' then st := { st with xtrace := true }
        i := i + 1
      else
        positional := some (args.extract i args.size); i := args.size
    match positional with
    | some p => return ({ st with positional := p }, 0, "")
    | none => return (st, 0, "")
  | some "local" | some "declare" | some "typeset" =>
    let isLocal := argv[0]? == some "local"
    if isLocal && st.funcDepth == 0 then
      return (st, 1, "lean-sh: local: 只能在函數內使用\n")
    let mut st := st
    for a in args do
      if a.startsWith "-" then pure ()
      else
        let (name, val) := match splitEq a with
          | some kv => kv
          | none => (a, "")
        if isLocal && !st.locals.isEmpty then
          let frame := st.locals[st.locals.size - 1]!
          if (frame.find? (·.1 == name)).isNone then
            let old := (st.env.find? (·.1 == name)).map (·.2)
            st := { st with locals := st.locals.set! (st.locals.size - 1) (frame.push (name, old)) }
        st := { st with env := envSet st.env name val }
    return (st, 0, "")
  | some "readonly" =>
    let mut st := st
    for a in args do
      if let some (name, val) := splitEq a then
        st := { st with env := envSet st.env name val }
    return (st, 0, "")
  | some "return" =>
    let code := args[0]?.bind String.toNat? |>.getD st.lastCode
    return ({ st with returnFlag := true, returnCode := code }, code, "")
  | some "break" =>
    let n := args[0]?.bind String.toNat? |>.getD 1
    return ({ st with breakCount := max n 1 }, 0, "")
  | some "continue" =>
    let n := args[0]?.bind String.toNat? |>.getD 1
    return ({ st with continueCount := max n 1 }, 0, "")
  | some "let" =>
    let mut st := st
    let mut code := 1
    for a in args do
      match evalArith st.env a with
      | .ok (v, env') => st := { st with env := env' }; code := if v != 0 then 0 else 1
      | .error e => return (st, 1, s!"lean-sh: let: {e}\n")
    return (st, code, "")
  | some "eval" =>
    evalScriptText st (String.intercalate " " args.toList) capture
  | some "source" | some "." =>
    match (args[0]? : Option String) with
    | none => return (st, 1, "lean-sh: source: 缺少檔案\n")
    | some file =>
      let contentOpt ← try
          pure (some (← IO.FS.readFile file))
        catch _ => pure none
      match contentOpt with
      | none => return (st, 1, s!"lean-sh: source: {file}: 無法讀取\n")
      | some content =>
        let savedPos := st.positional
        let stIn : State := if args.size > 1 then
            { st with positional := args.extract 1 args.size, sourceDepth := st.sourceDepth + 1 }
          else { st with sourceDepth := st.sourceDepth + 1 }
        let (st', code, out) ← evalScriptText stIn content capture
        let st' : State := { st' with positional := savedPos, sourceDepth := st.sourceDepth, returnFlag := false }
        return (st', code, out)
  | some "command" =>
    if args[0]? == some "-v" then
      match args[1]? with
      | some name =>
        if isBuiltin name || (st.functions.find? (·.1 == name)).isSome then
          return (st, 0, name ++ "\n")
        let found ← findInPath st name
        return (st, if found.isSome then 0 else 1, found.getD "" ++ if found.isSome then "\n" else "")
      | none => return (st, 1, "")
    else
      evalPipeline st (argvToPipeline args) capture true
  | some "type" =>
    let mut out := ""
    let mut code := 0
    for name in args do
      if (st.functions.find? (·.1 == name)).isSome then
        out := out ++ s!"{name} is a function\n"
      else if isBuiltin name then
        out := out ++ s!"{name} is a shell builtin\n"
      else
        match ← findInPath st name with
        | some path => out := out ++ s!"{name} is {path}\n"
        | none => out := out ++ s!"lean-sh: type: {name}: not found\n"; code := 1
    return (st, code, out)
  | some "exec" =>
    if args.isEmpty then return (st, 0, "")
    let (st', code, out) ← evalPipeline st (argvToPipeline args) capture true
    return ({ st' with shouldExit := true, exitCode := code }, code, out)
  | some name =>
    return (st, 127, s!"lean-sh: {name}: 不是 builtin\n")
  | none => return (st, 0, "")

partial def findInPath (st : State) (name : String) : IO (Option String) := do
  if name.contains '/' then
    return if ← (name : System.FilePath).pathExists then some name else none
  for dir in (envGet st.env "PATH").splitOn ":" do
    let candidate := (if dir.isEmpty then "." else dir) ++ "/" ++ name
    if ← (candidate : System.FilePath).pathExists then return some candidate
  return none

/-- 呼叫函數：位置參數/local 作用域/return 處理。 -/
partial def callFunction (st : State) (body : Stmt) (args : Array String)
    (capture : Bool) : IO (State × Nat × String) := do
  if st.funcDepth ≥ 500 then
    return (st, 1, "lean-sh: 函數遞迴深度超限\n")
  let savedPos := st.positional
  let stIn := { st with positional := args, funcDepth := st.funcDepth + 1,
                        locals := st.locals.push #[],
                        returnFlag := false, returnCode := 0 }
  let (st', code, out) ← evalStmt stIn body capture false
  -- 還原 local 變數
  let mut env := st'.env
  if !st'.locals.isEmpty then
    for (name, old) in st'.locals[st'.locals.size - 1]! do
      env := match old with
        | some v => envSet env name v
        | none => env.filter (·.1 != name)
  let code := if st'.returnFlag then st'.returnCode else code
  let stOut := { st' with env := env, positional := savedPos,
                          funcDepth := st.funcDepth,
                          locals := if st'.locals.isEmpty then st.locals
                            else st'.locals.extract 0 (st'.locals.size - 1),
                          returnFlag := false, returnCode := 0,
                          lastCode := code }
  return (stOut, code, out)

/-- 把輸出依 redirect 寫檔；回剩餘應印出的輸出。 -/
partial def applyOutputRedirs (redirs : Array (String × String)) (code : Nat)
    (out : String) : IO String := do
  let mut remaining := out
  for (kind, file) in redirs do
    match kind with
    | "out" | "outerr" =>
      IO.FS.writeFile file remaining; remaining := ""
    | "append" | "appenderr" =>
      let h ← IO.FS.Handle.mk file .append
      h.putStr remaining; remaining := ""
    | "err" =>
      if code != 0 && !remaining.isEmpty then
        IO.FS.writeFile file remaining; remaining := ""
      else
        IO.FS.writeFile file ""
    | "errappend" =>
      if code != 0 && !remaining.isEmpty then
        let h ← IO.FS.Handle.mk file .append
        h.putStr remaining; remaining := ""
    | _ => pure ()
  return remaining

/-- 載入輸入 redirect 到 stdinQueue（read 用）；失敗回 none。 -/
partial def loadInputRedir (st : State) (redirs : Array (String × String))
    : IO (Option State) := do
  let mut st := st
  for (kind, file) in redirs do
    if kind == "in" then
      try
        let content ← IO.FS.readFile file
        let lines := (content.splitOn "\n").toArray
        let lines := if !lines.isEmpty && lines[lines.size - 1]! == "" then
            lines.extract 0 (lines.size - 1) else lines
        st := { st with stdinQueue := lines, stdinFile := some file }
      catch _ => return none
  return some st

/-- 求值一個 pipeline（既有介面 + 函數/builtin/展開升級）。
    condCtx=true 表示在條件位置（set -e 豁免由呼叫端處理）。 -/
partial def evalPipeline (st : State) (pipe : Pipeline) (capture : Bool)
    (_condCtx : Bool) : IO (State × Nat × String) := do
  let mut st := { st with substRan := false }
  if st.xtrace && !pipe.cmds.isEmpty then
    IO.eprintln ("+ " ++ String.intercalate " | "
      (pipe.cmds.map (fun c => String.intercalate " "
        (c.argv.map (fun w => String.join (w.map (·.text)).toList)).toList)).toList)
  let mut expanded : Array (Array String × Array (String × String)) := #[]
  for cmd in pipe.cmds do
    let (st', argv) ← expandArgvIO st cmd.argv
    st := st'
    let mut redirs : Array (String × String) := #[]
    for r in cmd.redirects do
      let (st', file) ← expandWordSingleIO st r.file
      st := st'
      redirs := redirs.push (r.kind, file)
    expanded := expanded.push (argv, redirs)
  -- here-string <<<：寫暫存檔轉 input redirect
  let mut expanded2 : Array (Array String × Array (String × String)) := #[]
  for (argv, redirs) in expanded do
    let mut redirs' : Array (String × String) := #[]
    for (kind, file) in redirs do
      if kind == "herestring" then
        st := { st with tmpCounter := st.tmpCounter + 1 }
        let tmp := s!"/tmp/leanux_sh_hs_{(← getpidFF)}_{st.tmpCounter}"
        IO.FS.writeFile tmp (file ++ "\n")
        redirs' := redirs'.push ("in", tmp)
      else redirs' := redirs'.push (kind, file)
    expanded2 := expanded2.push (argv, redirs')
  expanded := expanded2
  -- VAR=val 前綴賦值
  let mut assigns : Array (String × String) := #[]
  if !expanded.isEmpty then
    let (argv0, _) := expanded[0]!
    let mut rest := argv0
    while !rest.isEmpty do
      match asAssignment rest[0]! with
      | some kv => assigns := assigns.push kv; rest := rest.extract 1 rest.size
      | none => break
    if !assigns.isEmpty then
      if rest.isEmpty && expanded.size == 1 then
        for (name, val) in assigns do
          st := { st with env := envSet st.env name val }
          let _ ← setenvFF name val
        let code := if st.substRan then st.lastSubstCode else 0
        return ({ st with lastCode := code }, code, "")
      if rest.isEmpty then
        expanded := expanded.set! 0 (#["true"], expanded[0]!.2)
      else
        expanded := expanded.set! 0 (rest, expanded[0]!.2)
  let saved := assigns.map fun (name, _) =>
    (name, (st.env.find? (·.1 == name)).map (·.2))
  for (name, val) in assigns do
    let _ ← setenvFF name val
  let stAssign := assigns.foldl (fun acc kv =>
    { acc with env := envSet acc.env kv.1 kv.2 }) st
  let restoreAssigns (st' : State) : IO State := do
    let mut env := st'.env
    for (name, old) in saved do
      match old with
      | some v => env := envSet env name v; let _ ← setenvFF name v
      | none => env := env.filter (·.1 != name); let _ ← unsetenvFF name
    return { st' with env := env }
  -- 單段：函數 / builtin 在行程內執行
  if expanded.size == 1 && !pipe.background then
    let (argv, redirs) := expanded[0]!
    if !argv.isEmpty then
      let name := argv[0]!
      let funcBody := (st.functions.find? (·.1 == name)).map (·.2)
      if funcBody.isSome || isBuiltin name then
        let hasOutRedir := redirs.any (fun r =>
          ["out", "append", "outerr", "appenderr", "err", "errappend"].contains r.1)
        let innerCapture := capture || hasOutRedir
        match ← loadInputRedir stAssign redirs with
        | none =>
          let _ ← restoreAssigns st
          return (st, 1, ← emitOut capture
            s!"lean-sh: {redirs.find? (·.1 == "in") |>.map (·.2) |>.getD ""}: No such file or directory\n")
        | some stIn =>
          let (st', code, out) ← match funcBody with
            | some body => callFunction stIn body (argv.extract 1 argv.size) innerCapture
            | none => runBuiltin stIn argv innerCapture
          let st' ← restoreAssigns st'
          let out ← applyOutputRedirs redirs code out
          return ({ st' with lastCode := code }, code, ← emitOut capture out)
  -- pipeline 中的函數/builtin：擷取輸出寫暫存檔，以 cat 接入 pipeline
  -- （狀態變更不回傳，符合 subshell 語意；輸入端不接，見 README）
  let mut tmpFiles : Array String := #[]
  if expanded.size > 1 then
    let mut stages : Array (Array String × Array (String × String)) := #[]
    for (argv, redirs) in expanded do
      if !argv.isEmpty && argv[0]! == "echo" then
        stages := stages.push (argv.set! 0 "/bin/echo", redirs)
      else if !argv.isEmpty
          && ((st.functions.find? (·.1 == argv[0]!)).isSome || isBuiltin argv[0]!) then
        let (_, _, out) ←
          match (st.functions.find? (·.1 == argv[0]!)).map (·.2) with
          | some body => callFunction stAssign body (argv.extract 1 argv.size) true
          | none => runBuiltin stAssign argv true
        st := { st with tmpCounter := st.tmpCounter + 1 }
        let tmp := s!"/tmp/leanux_sh_pipe_{(← getpidFF)}_{st.tmpCounter}"
        IO.FS.writeFile tmp out
        tmpFiles := tmpFiles.push tmp
        stages := stages.push (#["cat", tmp], redirs)
      else
        stages := stages.push (argv, redirs)
    expanded := stages
  -- compound/函數輸入 redirect：第一段外部命令接 stdin 檔
  if let some inFile := st.stdinFile then
    if !expanded.isEmpty && !(expanded[0]!.2.any (·.1 == "in")) then
      expanded := expanded.set! 0
        (expanded[0]!.1, expanded[0]!.2.push ("in", inFile))
  let (code, out) ← runExpanded expanded pipe.background capture
  for tmp in tmpFiles do
    try IO.FS.removeFile tmp catch _ => pure ()
  st ← restoreAssigns st
  if pipe.background then
    let cmdStr := String.intercalate " | "
      (expanded.map (fun a => String.intercalate " " a.1.toList)).toList
    let job : Job := ⟨st.nextJobId, code, cmdStr⟩
    let notice := s!"[{job.id}] {code}\n"
    return ({ st with jobs := st.jobs.push job, nextJobId := st.nextJobId + 1,
                      lastCode := 0 }, 0, ← emitOut capture notice)
  return ({ st with lastCode := code }, code,
          if capture then out else "")

/-- 求值 simple 原始文字（pipeline parser + evalPipeline）。 -/
partial def evalSimpleRaw (st : State) (raw : String) (capture condCtx : Bool)
    : IO (State × Nat × String) := do
  let trimmed := trimLine raw
  -- (( 算術命令 ))
  if trimmed.startsWith "((" && trimmed.endsWith "))" then
    let expr := strDropRight (strDrop trimmed 2) 2
    try
      let (st, expr') ← expandTextIO st expr
      match evalArith st.env expr' with
      | .error e => return (st, 1, ← emitOut capture s!"lean-sh: {e}\n")
      | .ok (v, env') =>
        let code := if v != 0 then 0 else 1
        return ({ st with env := env', lastCode := code }, code, "")
    catch e =>
      return (st, 1, ← emitOut capture s!"{e}\n")
  if trimmed.startsWith "[[ " && trimmed.endsWith " ]]" then
    -- [[ ]] 內 && || 不切 pipeline、右側 pattern 不做檔名 glob、不切分
    match lexScript trimmed with
    | .error e => return (st, 2, ← emitOut capture s!"lean-sh: {e}\n")
    | .ok toks =>
      let inner := toks.extract 1 (toks.size - 1)
      let mut st := st
      let mut args : Array String := #[]
      for t in inner do
        match t with
        | .word w =>
          let (st', v) ← expandWordSingleIO st (rawToWord w)
          st := st'; args := args.push v
        | .op o => args := args.push o
        | .nl => pure ()
      let code := if ← bracketEval args then 0 else 1
      return ({ st with lastCode := code, errexitExempt := false }, code, "")
  match parse raw with
  | .error e => return (st, 2, ← emitOut capture s!"lean-sh: {e}\n")
  | .ok pipes =>
    -- parse 只應回一個 pipeline（&&/||/; 已由腳本 parser 切分）
    let mut st := st
    let mut code := st.lastCode
    let mut out := ""
    for pipe in pipes do
      let shouldRun := match pipe.connector with
        | "&&" => code == 0
        | "||" => code != 0
        | _ => true
      if shouldRun then
        try
          let (st', c, o) ← evalPipeline st pipe capture condCtx
          st := st'; code := c; out := out ++ o
        catch e =>
          code := 1
          out := out ++ (← emitOut capture s!"{e}\n")
          st := { st with lastCode := code }
    return ({ st with errexitExempt := false }, code, out)

/-- 求值 Stmt。 -/
partial def evalStmt (st : State) (stmt : Stmt) (capture condCtx : Bool)
    : IO (State × Nat × String) := do
  match stmt with
  | .simple raw => evalSimpleRaw st raw capture condCtx
  | .seq items =>
    let mut st := st
    let mut code := st.lastCode
    let mut out := ""
    for item in items do
      if st.shouldExit || st.returnFlag || st.breakCount > 0
          || st.continueCount > 0 then break
      let (st', c, o) ← evalStmt st item capture condCtx
      st := st'; code := c; out := out ++ o
      if st.errexit && code != 0 && !condCtx && !st.errexitExempt
          && !st.returnFlag && st.breakCount == 0 && st.continueCount == 0 then
        st := { st with shouldExit := true, exitCode := code }
        break
    return (st, code, out)
  | .andOr l op r =>
    let (st, code, out) ← evalStmt st l capture true
    let shouldRun := if op == "&&" then code == 0 else code != 0
    if shouldRun && !st.shouldExit && !st.returnFlag then
      let (st, code2, out2) ← evalStmt st r capture condCtx
      return (st, code2, out ++ out2)
    return ({ st with errexitExempt := true }, code, out)
  | .notStmt s =>
    let (st, code, out) ← evalStmt st s capture true
    let code := if code == 0 then 1 else 0
    return ({ st with lastCode := code, errexitExempt := true }, code, out)
  | .pipeStmt l r =>
    let (st, _, out) ← evalStmt st l true condCtx
    let st := { st with tmpCounter := st.tmpCounter + 1 }
    let tmp := s!"/tmp/leanux_sh_pipein_{(← getpidFF)}_{st.tmpCounter}"
    IO.FS.writeFile tmp out
    let savedIn := st.stdinFile
    let lines := (out.splitOn "\n").toArray
    let stIn := { st with stdinFile := some tmp, stdinQueue := lines }
    let (st', code, out2) ← evalStmt stIn r capture condCtx
    try IO.FS.removeFile tmp catch _ => pure ()
    return ({ st' with stdinFile := savedIn, lastCode := code }, code, out2)
  | .background s =>
    -- compound 背景：同步執行（限制，見 README）；simple 背景走 shim
    let (st, _, out) ← evalStmt st s capture condCtx
    return ({ st with lastCode := 0 }, 0, out)
  | .ifStmt cond thn els =>
    let (st, code, out) ← evalStmt st cond capture true
    if st.shouldExit || st.returnFlag then return (st, code, out)
    let (st, code2, out2) ← evalStmt st (if code == 0 then thn else els)
      capture condCtx
    return (st, code2, out ++ out2)
  | .whileStmt isUntil cond body =>
    let mut st := { st with loopDepth := st.loopDepth + 1 }
    let mut code := 0
    let mut out := ""
    let mut iter := 0
    while iter < 1000000 do
      iter := iter + 1
      let (st', ccode, cout) ← evalStmt st cond capture true
      st := st'; out := out ++ cout
      let run := if isUntil then ccode != 0 else ccode == 0
      if !run || st.shouldExit || st.returnFlag then
        code := if iter == 1 && !run then 0 else code
        break
      let (st', bcode, bout) ← evalStmt st body capture condCtx
      st := st'; code := bcode; out := out ++ bout
      if st.breakCount > 0 then
        st := { st with breakCount := st.breakCount - 1 }
        break
      if st.continueCount > 0 then
        st := { st with continueCount := st.continueCount - 1 }
      if st.shouldExit || st.returnFlag then break
    st := { st with loopDepth := st.loopDepth - 1, lastCode := code }
    return (st, code, out)
  | .forStmt var words body =>
    let mut st := st
    let values ← match words with
      | none => pure st.positional
      | some ws =>
        let mut vals : Array String := #[]
        for w in ws do
          let (st', fields) ← expandWordIO st (rawToWord w)
          st := st'; vals := vals ++ fields
        pure vals
    st := { st with loopDepth := st.loopDepth + 1 }
    let mut code := 0
    let mut out := ""
    for v in values do
      st := { st with env := envSet st.env var v }
      let (st', bcode, bout) ← evalStmt st body capture condCtx
      st := st'; code := bcode; out := out ++ bout
      if st.breakCount > 0 then
        st := { st with breakCount := st.breakCount - 1 }
        break
      if st.continueCount > 0 then
        st := { st with continueCount := st.continueCount - 1 }
      if st.shouldExit || st.returnFlag then break
    st := { st with loopDepth := st.loopDepth - 1, lastCode := code }
    return (st, code, out)
  | .forArith init cond step body =>
    let mut st := st
    let runArith (st : State) (expr : String) : IO (State × Int) := do
      if trimLine expr |>.isEmpty then return (st, 1)
      let (st, expr') ← expandTextIO st expr
      match evalArith st.env expr' with
      | .ok (v, env') => return ({ st with env := env' }, v)
      | .error e => throw (IO.userError s!"lean-sh: {e}")
    try
      let (st', _) ← runArith st init
      st := { st' with loopDepth := st'.loopDepth + 1 }
      let mut code := 0
      let mut out := ""
      let mut iter := 0
      while iter < 1000000 do
        iter := iter + 1
        let (st', cv) ← runArith st cond
        st := st'
        if cv == 0 then break
        let (st', bcode, bout) ← evalStmt st body capture condCtx
        st := st'; code := bcode; out := out ++ bout
        if st.breakCount > 0 then
          st := { st with breakCount := st.breakCount - 1 }
          break
        if st.continueCount > 0 then
          st := { st with continueCount := st.continueCount - 1 }
        if st.shouldExit || st.returnFlag then break
        let (st', _) ← runArith st step
        st := st'
      st := { st with loopDepth := st.loopDepth - 1, lastCode := code }
      return (st, code, out)
    catch e =>
      return (st, 1, ← emitOut capture s!"{e}\n")
  | .caseStmt subject arms =>
    let (st, subj) ← expandWordSingleIO st (rawToWord subject)
    let mut st := st
    let mut code := 0
    let mut out := ""
    for (pats, body) in arms do
      let mut matched := false
      for pat in pats do
        let patText ← if pat.startsWith "\"" || pat.startsWith "'" then
            pure (← expandWordSingleIO st (rawToWord pat)).2
          else
            pure (← expandTextIO st pat).2
        if globMatch patText subj then matched := true
      if matched then
        let (st', c, o) ← evalStmt st body capture condCtx
        st := st'; code := c; out := out ++ o
        break
    return ({ st with lastCode := code }, code, out)
  | .funcDef name body =>
    let st := { st with functions :=
      (st.functions.filter (·.1 != name)).push (name, body), lastCode := 0 }
    return (st, 0, "")
  | .group body subshell =>
    if subshell then
      let sub := { st with shouldExit := false, returnFlag := false,
                           breakCount := 0, continueCount := 0 }
      let (_, code, out) ← evalStmt sub body capture condCtx
      return ({ st with lastCode := code }, code, out)
    else
      evalStmt st body capture condCtx
  | .redir s redirs =>
    let mut st := st
    let mut expanded : Array (String × String) := #[]
    for (kind, rawFile) in redirs do
      let (st', file) ← expandWordSingleIO st (rawToWord rawFile)
      st := st'; expanded := expanded.push (kind, file)
    match ← loadInputRedir st expanded with
    | none => return (st, 1, ← emitOut capture "lean-sh: redirect 輸入檔不存在\n")
    | some stIn =>
      let hasOut := expanded.any (fun r =>
        ["out", "append", "outerr", "appenderr", "err", "errappend"].contains r.1)
      let (st', code, out) ← evalStmt stIn s (capture || hasOut) condCtx
      let out ← applyOutputRedirs expanded code out
      return ({ st' with stdinFile := st.stdinFile }, code, ← emitOut capture out)

/-- 解析並求值腳本文字（多行/控制結構）。 -/
partial def evalScriptText (st : State) (text : String) (capture : Bool)
    : IO (State × Nat × String) := do
  match parseScript text with
  | .error e => return (st, 2, ← emitOut capture s!"lean-sh: {e}\n")
  | .ok stmt =>
    try
      evalStmt st stmt capture false
    catch e =>
      return (st, 1, ← emitOut capture s!"{e}\n")
end

/-- 求值一行/一段（互動用：歷史展開 + job 通知 + 記入歷史）。
    腳本模式請用 evalScriptText（不做歷史展開，同 bash 非互動）。 -/
def evalLine (st : State) (line : String) (capture : Bool)
    : IO (State × Nat × String) := do
  let (st, notes) ← checkJobs st
  match expandHistory st.history (trimLine line) with
  | .error e => return (st, 1, ← emitOut capture (notes ++ s!"lean-sh: {e}\n"))
  | .ok expandedLine =>
    let st := if expandedLine.isEmpty then st
      else { st with history := st.history.push expandedLine }
    let notesOut ← emitOut capture notes
    let (st, code, out) ← evalScriptText st expandedLine capture
    return (st, code, notesOut ++ out)



/-- 初始狀態：從行程環境載入常用變數；歷史只在 tty 載入（同 bash）。 -/
def initialState : IO State := do
  let mut env : Env := #[]
  for name in ["HOME", "PATH", "USER", "PWD", "SHELL", "TERM", "LANG"] do
    if let some v ← IO.getEnv name then
      env := envSet env name v
  let tty ← isattyStdinFF
  let history ← if tty then
      try
        let content ← IO.FS.readFile (envGet env "HOME" ++ "/.lean-sh_history")
        pure ((content.splitOn "\n").filter (fun l => !l.isEmpty)).toArray
      catch _ => pure #[]
    else pure #[]
  return { env := env, history := history }

/-- 輸入是否為未完成 compound（互動續行判讀）。 -/
private def isIncomplete (text : String) : Bool :=
  match parseScript text with
  | .ok _ => false
  | .error _ =>
    -- 引號未閉合或 compound 關鍵字未配對時視為未完成
    let words := text.splitOn " " |>.flatMap (·.splitOn "\n")
      |>.flatMap (·.splitOn ";") |>.map trimLine
    let count (w : String) := (words.filter (· == w)).length
    count "if" > count "fi" || count "for" + count "while" + count "until"
        > count "done"
      || count "case" > count "esac"
      || (text.toList.filter (· == '\'')).length % 2 == 1
      || (text.toList.filter (· == '"')).length % 2 == 1
      || (trimWs text).endsWith "\\"
      || (trimWs text).endsWith "|"
      || (trimWs text).endsWith "&&"
      || (trimWs text).endsWith "||"

/-- 主迴圈：tty 互動（prompt + 續行 + 歷史檔）；
    非 tty 把 stdin 全部讀入當腳本（支援多行控制結構）。 -/
def repl (st0 : State) : IO Nat := do
  let tty ← isattyStdinFF
  let stdin ← IO.getStdin
  if !tty then
    let mut text := ""
    while true do
      let line ← stdin.getLine
      if line.isEmpty then break
      text := text ++ line
    let (st, code, _) ← evalScriptText st0 text false
    for job in st.jobs do
      let _ ← waitpidFF job.pid.toInt32
    return if st.shouldExit then st.exitCode else code
  let mut st := st0
  let mut buffer := ""
  while !st.shouldExit do
    IO.print (if buffer.isEmpty then "lean-sh$ " else "> ")
    (← IO.getStdout).flush
    let line ← stdin.getLine
    if line.isEmpty then break  -- EOF
    buffer := buffer ++ line
    if isIncomplete buffer then continue
    let histBefore := st.history.size
    let (st', _, _) ← evalLine st buffer false
    st := st'
    buffer := ""
    if st.history.size > histBefore then
      try
        let h ← IO.FS.Handle.mk (envGet st.env "HOME" ++ "/.lean-sh_history") .append
        h.putStr (st.history.back?.getD "" ++ "\n")
      catch _ => pure ()
  for job in st.jobs do
    let _ ← waitpidFF job.pid.toInt32
  return if st.shouldExit then st.exitCode else st.lastCode

end Sh

/-- lean-sh 進入點：
    `lean-sh [-e] [-x] -c cmd [name [args...]]`
    `lean-sh [-e] [-x] script.sh [args...]`（$0=script，$1.. 為 args，shebang 忽略）
    `lean-sh` 互動/stdin 腳本。 -/
def main (args : List String) : IO UInt32 := do
  let st ← Sh.initialState
  let mut st := st
  let mut rest := args
  while !rest.isEmpty && (rest.head! == "-e" || rest.head! == "-x"
      || rest.head! == "-ex" || rest.head! == "-xe") do
    if rest.head!.contains 'e' then st := { st with errexit := true }
    if rest.head!.contains 'x' then st := { st with xtrace := true }
    rest := rest.drop 1
  match rest with
  | "-c" :: cmd :: nameAndArgs =>
    st := { st with scriptName := nameAndArgs.head?.getD "lean-sh", positional := (nameAndArgs.drop 1).toArray }
    let (stOut, code, _) ← Sh.evalScriptText st cmd false
    for job in stOut.jobs do
      let _ ← Sh.waitpidFF job.pid.toInt32
    return (if stOut.shouldExit then stOut.exitCode else code).toUInt32
  | file :: scriptArgs =>
    let contentOpt ← try
        pure (some (← IO.FS.readFile file))
      catch _ => pure none
    match contentOpt with
    | none =>
      IO.eprintln s!"lean-sh: {file}: 無法讀取"
      return 127
    | some content =>
      st := { st with scriptName := file, positional := scriptArgs.toArray }
      let (stOut, code, _) ← Sh.evalScriptText st content false
      for job in stOut.jobs do
        let _ ← Sh.waitpidFF job.pid.toInt32
      return (if stOut.shouldExit then stOut.exitCode else code).toUInt32
  | [] => return (← Sh.repl st).toUInt32
