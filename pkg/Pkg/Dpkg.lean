/-!
# Pkg.Dpkg — /var/lib/dpkg/status 純 Lean 解析（leanux v0.3）

Debian control 格式（deb822）：stanza 以空行分隔，欄位 `Name: value`，
續行以空白開頭（Description 多行、Conffiles 等）。本模組提供：

- `parseStanzas`：通用 deb822 stanza 解析（Apt 索引共用）。
- `parseStatus`：dpkg status → `Array Package`。
- 查詢：`installed`、`find?`/`findAll`、`depends`（Depends+Pre-Depends 解析）、
  `missingDepends`、`whoDependsOn`。
- `readStatus`：讀真實 `/var/lib/dpkg/status`。

純 Lean、無 FFI。依賴解析是子集：名稱、`:arch` 限定、版本關係
`(>= 1.2)`、`a | b` 替代；`[amd64]` 架構限制括號會被略過（不影響
名稱/關係），版本比較（Debian version algorithm）不在本批。
-/

namespace Pkg

/-- 去掉頭尾空白（Lean 4.36 無 String.trim，自行實作；同 Proc.trimWs）。 -/
def trimWs (s : String) : String :=
  String.ofList ((s.toList.dropWhile Char.isWhitespace).reverse
    |>.dropWhile Char.isWhitespace |>.reverse)

/-- 一個 deb822 stanza：欄位名 → 值（保持檔案順序；多行值以 `\n` 連接，
    ` .` 空行還原為空行）。 -/
abbrev Stanza := List (String × String)

/-- 取 stanza 欄位（第一個同名欄位）。 -/
def stanzaField (st : Stanza) (name : String) : Option String :=
  (st.find? (fun kv => kv.1 == name)).map (·.2)

/-- 解析 deb822 文字為 stanza 陣列。格式錯誤（非續行又無冒號）回 `Except.error`。 -/
def parseStanzas (s : String) : Except String (Array Stanza) := do
  let mut stanzas : Array Stanza := #[]
  let mut cur : List (String × String) := []  -- 反序累積
  let mut lineNo := 0
  for line in s.splitOn "\n" do
    lineNo := lineNo + 1
    if line.isEmpty then
      if !cur.isEmpty then
        stanzas := stanzas.push cur.reverse
        cur := []
    else if line.startsWith " " || line.startsWith "\t" then
      -- 續行：去掉第一個空白；" ." 表示空行
      let cont := (line.drop 1).toString
      let cont := if cont == "." then "" else cont
      match cur with
      | (k, v) :: rest => cur := (k, v ++ "\n" ++ cont) :: rest
      | [] => throw s!"第 {lineNo} 行：續行前沒有欄位"
    else
      match line.splitOn ":" with
      | name :: rest =>
        if name.isEmpty || name.any (fun c => c == ' ' || c == '\t') then
          throw s!"第 {lineNo} 行：欄位名不合法：{line}"
        let value := trimWs (String.intercalate ":" rest)
        cur := (name, value) :: cur
      | [] => throw s!"第 {lineNo} 行：缺少冒號：{line}"
  if !cur.isEmpty then
    stanzas := stanzas.push cur.reverse
  return stanzas

/-- 依賴的一個替代選項，如 `libc6 (>= 2.38)`、`debconf-2.0`、`python3:any`。 -/
structure DepAlt where
  name : String
  /-- `:any` / `:amd64` 等架構限定（若有）。 -/
  archQual : Option String := none
  /-- 版本關係：`<<`、`<=`、`=`、`>=`、`>>`（若有）。 -/
  relation : Option String := none
  version : Option String := none
deriving Repr, BEq, Inhabited

/-- 一個依賴子句：`a (>= 1) | b` 是兩個替代選項，任一滿足即可。 -/
abbrev DepClause := List DepAlt

private def parseDepAlt (raw : String) : DepAlt :=
  let t := trimWs raw
  -- 名稱：到空白、'(' 或 '[' 為止
  let namePart := (t.takeWhile (fun c => c != ' ' && c != '\t' && c != '(' && c != '[')).toString
  let (name, archQual) := match namePart.splitOn ":" with
    | [n] => (n, none)
    | n :: q :: _ => (n, some q)
    | [] => (namePart, none)
  -- 版本關係：括號內容，如 ">= 2.38"
  let (relation, version) := match t.splitOn "(" with
    | _ :: rest :: _ =>
      let inside := trimWs (rest.takeWhile (· != ')')).toString
      match inside.splitOn " " |>.filter (fun x => !x.isEmpty) with
      | [r, v] => (some r, some v)
      | [v] => (some "=", some v)
      | _ => (none, none)
    | _ => (none, none)
  { name, archQual, relation, version }

/-- 解析 Depends 欄位：逗號分子句、`|` 分替代選項。空字串 → `[]`。 -/
def parseDepends (s : String) : List DepClause :=
  if (trimWs s).isEmpty then []
  else
    (s.splitOn ",").filterMap fun (clause : String) =>
      let alts := (clause.splitOn "|").map parseDepAlt |>.filter (fun a => !a.name.isEmpty)
      if alts.isEmpty then none else some alts

/-- dpkg status 中的一個套件紀錄。 -/
structure Package where
  name : String
  version : String := ""
  architecture : String := ""
  /-- 原始 Status 欄位，如 `install ok installed`、`deinstall ok config-files`。 -/
  status : String := ""
  sectionName : String := ""
  maintainer : String := ""
  /-- Installed-Size（KiB），若有。 -/
  installedSize : Option Nat := none
  dependsRaw : String := ""
  preDependsRaw : String := ""
  providesRaw : String := ""
  /-- Description 全文（首行摘要 + 續行長描述）。 -/
  description : String := ""
  /-- 原始 stanza（查任意欄位用）。 -/
  fields : Stanza := []
deriving Repr, Inhabited

/-- Description 首行摘要。 -/
def Package.summary (p : Package) : String :=
  (p.description.splitOn "\n").headD ""

/-- Status 三段式（want error state）的 state 段，如 `installed`。 -/
def Package.statusState (p : Package) : String :=
  ((p.status.splitOn " ").filter (fun x => !x.isEmpty)).getLast?.getD ""

/-- 是否已安裝（state = installed；config-files 殘留不算）。 -/
def Package.isInstalled (p : Package) : Bool :=
  p.statusState == "installed"

/-- stanza → Package；缺 Package 欄位回錯誤。 -/
def Package.ofStanza (st : Stanza) : Except String Package := do
  let some name := stanzaField st "Package"
    | throw "stanza 缺少 Package 欄位"
  let get (k : String) : String := (stanzaField st k).getD ""
  return {
    name
    version := get "Version"
    architecture := get "Architecture"
    status := get "Status"
    sectionName := get "Section"
    maintainer := get "Maintainer"
    installedSize := (stanzaField st "Installed-Size").bind (fun v => (trimWs v).toNat?)
    dependsRaw := get "Depends"
    preDependsRaw := get "Pre-Depends"
    providesRaw := get "Provides"
    description := get "Description"
    fields := st
  }

/-- 解析 dpkg status 全文。 -/
def parseStatus (s : String) : Except String (Array Package) := do
  let stanzas ← parseStanzas s
  stanzas.mapM Package.ofStanza

/-- dpkg status 預設路徑。 -/
def statusPath : System.FilePath := "/var/lib/dpkg/status"

/-- 讀真實 /var/lib/dpkg/status。檔案不存在/格式錯誤以 IO 例外呈現。 -/
def readStatus (path : System.FilePath := statusPath) : IO (Array Package) := do
  let content ← IO.FS.readFile path
  match parseStatus content with
  | .ok pkgs => return pkgs
  | .error e => throw (IO.userError s!"解析 {path} 失敗：{e}")

/-- 已安裝套件清單。 -/
def installed (pkgs : Array Package) : Array Package :=
  pkgs.filter Package.isInstalled

/-- 依名稱找第一個套件（multi-arch 同名有多筆時用 `findAll`）。 -/
def find? (pkgs : Array Package) (name : String) : Option Package :=
  pkgs.find? (fun p => p.name == name)

/-- 依名稱找全部（multi-arch：amd64 + i386 同名等）。 -/
def findAll (pkgs : Array Package) (name : String) : Array Package :=
  pkgs.filter (fun p => p.name == name)

/-- 套件的全部依賴子句（Pre-Depends 在前，Depends 在後）。 -/
def Package.depends (p : Package) : List DepClause :=
  parseDepends p.preDependsRaw ++ parseDepends p.dependsRaw

/-- 套件 Provides 的虛擬套件名稱。 -/
def Package.providesNames (p : Package) : List String :=
  (parseDepends p.providesRaw).flatMap (fun clause => clause.map DepAlt.name)

/-- 已安裝集合（含 Provides 虛擬名稱）是否滿足某依賴子句（任一替代選項在集合中）。
    注意：只查名稱存在，不做版本關係比較。 -/
def clauseSatisfied (present : Array String) (clause : DepClause) : Bool :=
  clause.any (fun alt => present.contains alt.name)

/-- 某套件未被已安裝集合滿足的依賴子句（名稱層級；正常系統應為空）。 -/
def missingDepends (pkgs : Array Package) (p : Package) : List DepClause :=
  let inst := installed pkgs
  let present := inst.map Package.name ++ inst.flatMap (fun q => q.providesNames.toArray)
  p.depends.filter (fun clause => !clauseSatisfied present clause)

/-- 反向依賴：已安裝套件中，誰（任一替代選項）依賴 name。 -/
def whoDependsOn (pkgs : Array Package) (name : String) : Array Package :=
  (installed pkgs).filter fun p =>
    p.depends.any (fun clause => clause.any (fun alt => alt.name == name))

/-- 一行摘要，如 `bash 5.2.21-2ubuntu4 amd64 installed`。 -/
def Package.line (p : Package) : String :=
  s!"{p.name} {p.version} {p.architecture} {p.statusState}"

/-! ## 定理 -/

theorem parseDepends_empty : parseDepends "" = [] := by native_decide

theorem parseDepends_alt :
    (parseDepends "libc6 (>= 2.38) | libc6.1, debconf-2.0").length = 2 := by
  native_decide

theorem stanzaField_head (k v : String) (rest : Stanza) :
    stanzaField ((k, v) :: rest) k = some v := by
  simp [stanzaField]

theorem installed_size_le (pkgs : Array Package) :
    (installed pkgs).size ≤ pkgs.size :=
  Array.size_filter_le

theorem isInstalled_example :
    Package.isInstalled { name := "bash", status := "install ok installed" } = true := by
  native_decide

theorem notInstalled_configFiles :
    Package.isInstalled { name := "x", status := "deinstall ok config-files" } = false := by
  native_decide

end Pkg
