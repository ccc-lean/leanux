import Pkg.Dpkg

/-!
# Pkg.Apt — apt 套件索引解析子集（leanux v0.3）

兩條路，都只讀不寫、不需要 root：

1. `/var/lib/apt/lists/*_Packages`：apt update 下載的套件索引，
   格式同 deb822（與 dpkg status 共用 `Pkg.parseStanzas`）。
   本機（Ubuntu 24.04 VM）索引為未壓縮檔，可直接解析；
   若只有 `.lz4`/`.gz` 壓縮版，`listIndexFiles` 會回空陣列，
   呼叫端應誠實標示「索引不可用」，不要假裝查無套件。
2. `apt-cache policy <pkg>` 輸出解析：Installed / Candidate 版本。
   apt-cache 不存在或執行失敗時以 IO 例外呈現。

注意：universe 索引可達數十 MB，`readIndexFile` 逐檔解析；
`findInAllIndexes` 會依序掃全部索引檔，找到即停——查常用套件
（在 main）很快，查不到的名稱會掃完全部，較慢。
-/

namespace Pkg.Apt

open Pkg

/-- apt 索引中的一個套件條目（可安裝版本）。 -/
structure IndexEntry where
  name : String
  version : String := ""
  architecture : String := ""
  sectionName : String := ""
  /-- .deb 在 mirror 上的相對路徑，如 `pool/main/b/bash/bash_..._amd64.deb`。 -/
  filename : String := ""
  /-- .deb 檔案大小（bytes），若有。 -/
  size : Option Nat := none
  sha256 : String := ""
  dependsRaw : String := ""
  description : String := ""
  fields : Stanza := []
deriving Repr, Inhabited

def IndexEntry.summary (e : IndexEntry) : String :=
  (e.description.splitOn "\n").headD ""

def IndexEntry.ofStanza (st : Stanza) : Except String IndexEntry := do
  let some name := stanzaField st "Package"
    | throw "索引 stanza 缺少 Package 欄位"
  let get (k : String) : String := (stanzaField st k).getD ""
  return {
    name
    version := get "Version"
    architecture := get "Architecture"
    sectionName := get "Section"
    filename := get "Filename"
    size := (stanzaField st "Size").bind (fun v => (trimWs v).toNat?)
    sha256 := get "SHA256"
    dependsRaw := get "Depends"
    description := get "Description"
    fields := st
  }

/-- 解析一份 Packages 索引全文。 -/
def parsePackagesIndex (s : String) : Except String (Array IndexEntry) := do
  let stanzas ← parseStanzas s
  stanzas.mapM IndexEntry.ofStanza

/-- apt lists 目錄。 -/
def listsDir : System.FilePath := "/var/lib/apt/lists"

/-- 列出未壓縮的 `*_Packages` 索引檔（依檔名排序）。
    目錄不存在或只有壓縮索引時回空陣列。 -/
def listIndexFiles (dir : System.FilePath := listsDir) : IO (Array System.FilePath) := do
  if !(← dir.pathExists) then return #[]
  let entries ← dir.readDir
  let files := entries.filterMap fun e =>
    if e.fileName.endsWith "_Packages" then some e.path else none
  return files.qsort (fun a b => a.toString < b.toString)

/-- 讀並解析一份索引檔。 -/
def readIndexFile (path : System.FilePath) : IO (Array IndexEntry) := do
  let content ← IO.FS.readFile path
  match parsePackagesIndex content with
  | .ok es => return es
  | .error e => throw (IO.userError s!"解析 {path} 失敗：{e}")

/-- 在已解析索引中依名稱找全部版本條目。 -/
def findInIndex (entries : Array IndexEntry) (name : String) : Array IndexEntry :=
  entries.filter (fun e => e.name == name)

/-- 依序掃全部索引檔找套件（找到第一份含該套件的索引即回其全部條目；
    全部掃完都沒有回空陣列）。 -/
def findInAllIndexes (name : String) : IO (Array IndexEntry) := do
  for path in ← listIndexFiles do
    let entries ← readIndexFile path
    let hits := findInIndex entries name
    if !hits.isEmpty then return hits
  return #[]

/-- `apt-cache policy <pkg>` 的解析結果。 -/
structure Policy where
  name : String
  /-- 已安裝版本；`(none)` → none。 -/
  installed : Option String := none
  /-- 候選（apt 會安裝的）版本；`(none)` → none。 -/
  candidate : Option String := none
deriving Repr, DecidableEq, Inhabited

/-- 解析 `apt-cache policy` 輸出（可含多個套件段落，取全部）。 -/
def parsePolicy (s : String) : Array Policy := Id.run do
  let mut result : Array Policy := #[]
  let mut cur : Option Policy := none
  for line in s.splitOn "\n" do
    let t := trimWs line
    if t.isEmpty then
      continue
    else if !line.startsWith " " && !line.startsWith "\t" && t.endsWith ":" then
      if let some p := cur then result := result.push p
      cur := some { name := String.ofList t.toList.dropLast }
    else if let some p := cur then
      let val (pfx : String) : Option String :=
        if t.startsWith pfx then
          let v := trimWs (t.drop pfx.length).toString
          if v == "(none)" || v.isEmpty then none else some v
        else none
      if t.startsWith "Installed:" then
        cur := some { p with installed := val "Installed:" }
      else if t.startsWith "Candidate:" then
        cur := some { p with candidate := val "Candidate:" }
  if let some p := cur then result := result.push p
  return result

/-- 執行 `apt-cache policy <name>` 並解析。apt-cache 不存在/失敗 → IO 例外。 -/
def policyOf (name : String) : IO Policy := do
  let out ← IO.Process.output { cmd := "apt-cache", args := #["policy", name] }
  if out.exitCode != 0 then
    throw (IO.userError s!"apt-cache policy {name} 失敗（exit {out.exitCode}）：{trimWs out.stderr}")
  match (parsePolicy out.stdout).find? (fun p => p.name == name) with
  | some p => return p
  | none => throw (IO.userError s!"apt-cache policy {name} 輸出無法解析：{out.stdout}")

/-! ## 定理 -/

theorem parsePolicy_sample :
    parsePolicy "bash:\n  Installed: 5.2.21-2ubuntu4\n  Candidate: 5.2.21-2ubuntu4\n"
      = #[{ name := "bash", installed := some "5.2.21-2ubuntu4",
            candidate := some "5.2.21-2ubuntu4" }] := by
  native_decide

theorem parsePolicy_none :
    (parsePolicy "foo:\n  Installed: (none)\n  Candidate: 1.0\n")[0]?.map Policy.installed
      = some none := by
  native_decide

end Pkg.Apt
