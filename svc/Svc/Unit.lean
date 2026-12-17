import Proc.Parse

/-!
# Svc.Unit — systemd unit 檔純 Lean 解析/產生（leanux v0.3）

支援 systemd.syntax 子集：
- `[Section]` 區段（[Unit]/[Service]/[Install] 等任意名稱）
- `key=value`（value 可空；`key=` 在 systemd 語意是重置該 key，
  這裡保留為空字串值，呼叫端自行判讀）
- 多值 key：同一 key 出現多次，`getAll` 依序回傳全部
- 註解：行首 `#` 或 `;`（前置空白允許）；空行忽略
- 續行：行尾 `\` 接下一行（systemd 會把換行換成空白）
- key/value 前後空白修剪；section 名修剪

不支援：`.include`、specifier（%n 等）展開、引號內特殊語意——
原樣保留字串。解析失敗回 `Except.error` 附行號，不 crash。
-/

namespace Svc

/-- 一個 key=value 項目（保留出現順序，多值 key 不合併）。 -/
structure UnitEntry where
  key : String
  value : String
deriving Repr, DecidableEq, Inhabited

/-- 一個 [Section] 及其 entries。 -/
structure UnitSection where
  name : String
  entries : List UnitEntry
deriving Repr, DecidableEq, Inhabited

/-- 整份 unit 檔：sections 依出現順序；同名 section 不合併
    （systemd 允許重複 section，語意上合併，查詢時跨段搜尋）。 -/
structure UnitFile where
  sections : List UnitSection
deriving Repr, DecidableEq, Inhabited

namespace UnitFile

/-- 某 section 內某 key 的全部值（跨同名 section，依序）。 -/
def getAll (u : UnitFile) (sec key : String) : List String :=
  u.sections.filter (·.name == sec) |>.flatMap fun s =>
    s.entries.filter (·.key == key) |>.map (·.value)

/-- 某 section 內某 key 的最後一個值（systemd 多數 key 後者覆蓋前者）。 -/
def get? (u : UnitFile) (sec key : String) : Option String :=
  (u.getAll sec key).getLast?

/-- 全部 section 名（去重，保留首次出現順序）。 -/
def sectionNames (u : UnitFile) : List String :=
  u.sections.foldl (fun acc s => if acc.contains s.name then acc else acc ++ [s.name]) []

end UnitFile

private def trim (s : String) : String := Proc.trimWs s

/-- 把續行接起來：行尾 `\`（修剪尾空白後）→ 與下一行以空白相接。 -/
private partial def joinContinuations : List String → List String
  | [] => []
  | [l] => [l]
  | l :: rest =>
    let t := String.ofList (l.toList.reverse.dropWhile Char.isWhitespace |>.reverse)
    if t.endsWith "\\" then
      joinContinuations ((Proc.trimWs (String.ofList t.toList.dropLast) ++ " " ++ Proc.trimWs (rest.head?.getD "")) :: rest.tail!)
    else
      l :: joinContinuations rest

/-- 解析 unit 檔文字。 -/
def parseUnit (text : String) : Except String UnitFile := do
  let lines := joinContinuations (text.splitOn "\n")
  let mut sections : List UnitSection := []
  let mut cur : Option UnitSection := none
  let mut lineno := 0
  for raw in lines do
    lineno := lineno + 1
    let line := trim raw
    if line.isEmpty || line.startsWith "#" || line.startsWith ";" then
      continue
    if line.startsWith "[" then
      if !line.endsWith "]" then
        throw s!"第 {lineno} 行：section 標題缺少 ]：{raw}"
      let name := trim (String.ofList (line.toList.drop 1 |>.dropLast))
      if name.isEmpty then
        throw s!"第 {lineno} 行：section 名為空"
      if let some s := cur then sections := sections ++ [s]
      cur := some ⟨name, []⟩
    else
      match line.splitOn "=" with
      | [] => throw s!"第 {lineno} 行：無法解析：{raw}"
      | [_] => throw s!"第 {lineno} 行：缺少 =：{raw}"
      | key :: rest =>
        let key := trim key
        if key.isEmpty then throw s!"第 {lineno} 行：key 為空"
        let value := trim ("=".intercalate rest)
        match cur with
        | none => throw s!"第 {lineno} 行：key=value 出現在任何 section 之前：{raw}"
        | some s => cur := some ⟨s.name, s.entries ++ [⟨key, value⟩]⟩
  if let some s := cur then sections := sections ++ [s]
  return ⟨sections⟩

/-- 產生 unit 檔文字（正規化格式：section 間空一行、key=value 無空白）。 -/
def renderUnit (u : UnitFile) : String :=
  let renderSection (s : UnitSection) : String :=
    "[" ++ s.name ++ "]\n" ++
    "\n".intercalate (s.entries.map fun e => e.key ++ "=" ++ e.value)
  "\n\n".intercalate (u.sections.map renderSection) ++
    (if u.sections.isEmpty then "" else "\n")

/-- roundtrip 性質（parse ∘ render = id）以 SvcCheck 樣本測試覆蓋；
    一般情形的完整證明需對 parser 狀態機歸納，列為後續證明線項目，
    不在此以 sorry 佔位。 -/
def roundtripOk (u : UnitFile) : Bool :=
  match parseUnit (renderUnit u) with | .ok u' => u' == u | .error _ => false

/-- 讀取並解析 unit 檔。 -/
def readUnitFile (path : System.FilePath) : IO (Except String UnitFile) := do
  let text ← IO.FS.readFile path
  return parseUnit text

end Svc
