import Pkg

/-! PkgCheck：固定樣本解析測試 + 真實 dpkg/apt 冒煙測試（含 dpkg -l 數量對照）。
    跑法（主線把 lean_lib Pkg 接入 lakefile 後）：
      lake env lean --run pkg/tests/PkgCheck.lean
    接入前可用：LEAN_PATH=pkg:$LEAN_PATH lean --run pkg/tests/PkgCheck.lean
    （需先 lean pkg/Pkg/Dpkg.lean、pkg/Pkg/Apt.lean、pkg/Pkg.lean 產生 olean） -/

open Pkg

def statusSample : String :=
  "Package: bash\n" ++
  "Status: install ok installed\n" ++
  "Architecture: amd64\n" ++
  "Version: 5.2.21-2ubuntu4\n" ++
  "Installed-Size: 1900\n" ++
  "Section: shells\n" ++
  "Pre-Depends: libc6 (>= 2.38)\n" ++
  "Depends: base-files (>= 2.1.12), debianutils (>= 5.6-0.1)\n" ++
  "Description: GNU Bourne Again SHell\n" ++
  " Bash is an sh-compatible shell.\n" ++
  " .\n" ++
  " Second paragraph.\n" ++
  "\n" ++
  "Package: libc6\n" ++
  "Status: install ok installed\n" ++
  "Architecture: amd64\n" ++
  "Version: 2.39-0ubuntu8\n" ++
  "Provides: libc6.1\n" ++
  "Description: GNU C Library\n" ++
  "\n" ++
  "Package: oldpkg\n" ++
  "Status: deinstall ok config-files\n" ++
  "Architecture: all\n" ++
  "Version: 1.0\n" ++
  "Depends: nonexistent-thing | libc6.1, ghost (>= 9)\n" ++
  "Description: removed but config remains\n"

def samplePkgs : Array Package := (parseStatus statusSample).toOption.getD #[]

def pureChecks : List (String × Bool) :=
  [ ("sample 套件數", samplePkgs.size == 3),
    ("sample installed 數（config-files 不算）", (installed samplePkgs).size == 2),
    ("find? bash 版本",
      (find? samplePkgs "bash").map Package.version == some "5.2.21-2ubuntu4"),
    ("find? 不存在", (find? samplePkgs "nope").isNone),
    ("description 多行 + 空行還原",
      (find? samplePkgs "bash").map Package.description
        == some "GNU Bourne Again SHell\nBash is an sh-compatible shell.\n\nSecond paragraph."),
    ("summary 首行",
      (find? samplePkgs "bash").map Package.summary == some "GNU Bourne Again SHell"),
    ("installedSize", (find? samplePkgs "bash").bind Package.installedSize == some 1900),
    ("depends 子句數（pre+dep）",
      (find? samplePkgs "bash").map (fun p => p.depends.length) == some 3),
    ("depends 關係解析",
      (parseDepends "libc6 (>= 2.38)").head?.bind List.head?
        == some { name := "libc6", relation := some ">=", version := some "2.38" }),
    ("depends 替代 + arch 限定",
      (parseDepends "a | b:any").head?.map (fun c => c.map DepAlt.name) == some ["a", "b"]
        && ((parseDepends "b:any").head?.bind List.head?).bind DepAlt.archQual == some "any"),
    ("depends 空", parseDepends "" == []),
    ("provides 名稱",
      (find? samplePkgs "libc6").map Package.providesNames == some ["libc6.1"]),
    ("missingDepends：Provides 滿足替代、ghost 缺",
      (find? samplePkgs "oldpkg").map
          (fun p => (missingDepends samplePkgs p).map (fun c => c.map DepAlt.name))
        == some [["ghost"]]),
    ("whoDependsOn libc6 含 bash",
      (whoDependsOn samplePkgs "libc6").any (fun p => p.name == "bash")),
    ("stanza 缺 Package → error",
      (parseStatus "Version: 1.0\n").toOption.isNone),
    ("壞行 → error", (parseStanzas "not a field line\n").toOption.isNone),
    ("apt policy 解析",
      Apt.parsePolicy "bash:\n  Installed: 5.2\n  Candidate: 5.3\n"
        == #[{ name := "bash", installed := some "5.2", candidate := some "5.3" }]),
    ("apt index 樣本解析",
      ((Apt.parsePackagesIndex
          "Package: bash\nVersion: 5.2\nArchitecture: amd64\nFilename: pool/main/b/bash/bash_5.2_amd64.deb\nSize: 12345\n")
        |>.toOption |>.bind (·[0]?) |>.map (fun e => (e.name, e.size)))
        == some ("bash", some 12345)) ]

def main : IO UInt32 := do
  let passedRef ← IO.mkRef 0
  let totalRef ← IO.mkRef 0
  let check (name : String) (ok : Bool) : IO Unit := do
    totalRef.modify (· + 1)
    if ok then
      passedRef.modify (· + 1)
      IO.println s!"PASS {name}"
    else
      IO.println s!"FAIL {name}"
  for (name, ok) in pureChecks do
    check name ok
  -- 真實 dpkg status 冒煙 + dpkg -l 對照
  try
    let pkgs ← readStatus
    let inst := installed pkgs
    IO.println s!"real dpkg: total={pkgs.size} installed={inst.size}"
    check "real dpkg 套件數 > 0" (pkgs.size > 0)
    check "real dpkg 找得到 bash 或 libc6"
      ((find? pkgs "bash").isSome || (find? pkgs "libc6").isSome)
    check "real bash 已安裝且版本非空"
      ((find? pkgs "bash").map (fun p => p.isInstalled && !p.version.isEmpty) == some true)
    check "real bash missingDepends 為空（名稱層級）"
      ((find? pkgs "bash").map (fun p => (missingDepends pkgs p).isEmpty) == some true)
    let out ← IO.Process.output { cmd := "dpkg", args := #["-l"] }
    if out.exitCode == 0 then
      let iiCount := (out.stdout.splitOn "\n").countP (fun l => l.startsWith "ii ")
      IO.println s!"real dpkg -l ii 行數={iiCount}"
      check "real installed 數 == dpkg -l ii 數" (inst.size == iiCount)
    else
      IO.println "SKIP dpkg -l 對照（dpkg 指令不可用）"
  catch e =>
    check s!"real dpkg status 可讀（{e}）" false
  -- 真實 apt 索引 + apt-cache policy
  try
    let files ← Apt.listIndexFiles
    IO.println s!"real apt index files={files.size}"
    check "real apt 索引檔存在" (!files.isEmpty)
    let hits ← Apt.findInAllIndexes "bash"
    IO.println s!"real apt index bash 條目={hits.size} 版本={hits.map Apt.IndexEntry.version}"
    check "real apt 索引找得到 bash" (!hits.isEmpty)
    check "real apt bash 條目有 Filename"
      (hits.any (fun e => e.filename.startsWith "pool/"))
  catch e =>
    check s!"real apt 索引可讀（{e}）" false
  try
    let pol ← Apt.policyOf "bash"
    IO.println s!"real apt-cache policy bash: installed={pol.installed} candidate={pol.candidate}"
    check "real apt-cache policy bash candidate 有值" pol.candidate.isSome
    let pkgs ← readStatus
    check "real policy installed == dpkg bash 版本"
      (pol.installed == (find? pkgs "bash").map Package.version)
  catch e =>
    check s!"real apt-cache policy 可用（{e}）" false
  let passed ← passedRef.get
  let total ← totalRef.get
  IO.println s!"{passed}/{total} passed"
  return if passed == total then 0 else 1
