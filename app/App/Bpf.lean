/-!
# Bpf — eBPF 唯讀列舉（leanux v0.7）

解析 `bpftool prog/map/link list` 輸出（純函數，可合成樣本測試），
並列舉 `/sys/fs/bpf` pinned 物件（子集：兩層目錄）。
不載入、不修改任何 eBPF 程式——唯讀列舉，維持 roadmap 範圍。

實機狀態誠實標示：bpftool 未安裝或權限不足時，`collect` 的 notes
會說明原因，progs/maps/links 為空陣列（不假裝有資料）。
-/

namespace Bpf

/-- bpftool prog list 的一筆（首行欄位；續行細節保留在 raw）。 -/
structure Prog where
  id : Nat
  type : String
  name : String
  tag : String
  raw : String
deriving Repr, BEq, Inhabited

/-- bpftool map list 的一筆。 -/
structure Map where
  id : Nat
  type : String
  name : String
  raw : String
deriving Repr, BEq, Inhabited

/-- bpftool link list 的一筆。 -/
structure Link where
  id : Nat
  type : String
  progId : Option Nat
  raw : String
deriving Repr, BEq, Inhabited

/-! ## 純解析 -/

/-- 去頭尾空白（Lean 4.36 無 String.trim）。 -/
def trimWs (s : String) : String :=
  let isWs (c : Char) := c == ' ' || c == '\t' || c == '\r'
  String.ofList ((s.toList.dropWhile isWs).reverse.dropWhile isWs |>.reverse)

/-- 首行是否為 "<id>: <type> ..." 形式；回 (id, type, 其餘 tokens)。 -/
def parseHeadLine (line : String) : Option (Nat × String × List String) :=
  match line.splitOn ": " with
  | idStr :: rest =>
    match idStr.toNat?, rest with
    | some id, _ :: _ =>
      let toks := (trimWs (String.intercalate ": " rest)).splitOn " "
        |>.filter (fun t => !t.isEmpty)
      match toks with
      | type :: tail => some (id, type, tail)
      | [] => none
    | _, _ => none
  | _ => none

/-- tokens 中找 "key value" 對的值（bpftool 首行 name/tag/prog 等）。 -/
def tokenValue (toks : List String) (key : String) : String :=
  match toks with
  | k :: v :: rest => if k == key then v else tokenValue (v :: rest) key
  | _ => ""

/-- 把多行輸出切成 (首行, 完整區塊文字) 清單：非縮排且符合首行格式者開新區塊，
    縮排續行併入前一區塊。 -/
def splitBlocks (output : String) : List (Nat × String × List String × String) :=
  let step (acc : List (Nat × String × List String × String)) (line : String) :=
    if line.startsWith " " || line.startsWith "\t" then
      match acc with
      | (id, ty, toks, raw) :: rest => (id, ty, toks, raw ++ "\n" ++ line) :: rest
      | [] => acc
    else match parseHeadLine line with
      | some (id, ty, toks) => (id, ty, toks, line) :: acc
      | none => acc
  (output.splitOn "\n").foldl step [] |>.reverse

def parseProgs (output : String) : Array Prog :=
  (splitBlocks output).map (fun (id, ty, toks, raw) =>
    { id, type := ty, name := tokenValue toks "name",
      tag := tokenValue toks "tag", raw }) |>.toArray

def parseMaps (output : String) : Array Map :=
  (splitBlocks output).map (fun (id, ty, toks, raw) =>
    { id, type := ty, name := tokenValue toks "name", raw }) |>.toArray

def parseLinks (output : String) : Array Link :=
  (splitBlocks output).map (fun (id, ty, toks, raw) =>
    { id, type := ty, progId := (tokenValue toks "prog").toNat?, raw }) |>.toArray

/-! ## IO 探測與列舉 -/

structure Report where
  progs : Array Prog := #[]
  maps : Array Map := #[]
  links : Array Link := #[]
  /-- /sys/fs/bpf pinned 物件路徑（相對路徑，兩層內）。 -/
  pinned : Array String := #[]
  /-- 探測說明（bpftool 缺失/權限/目錄不存在等誠實標示）。 -/
  notes : Array String := #[]
deriving Repr, Inhabited

/-- 跑 bpftool <kind> list；失敗回 error 說明。 -/
def runBpftool (kind : String) : IO (Except String String) := do
  try
    let out ← IO.Process.output { cmd := "bpftool", args := #[kind, "list"] }
    if out.exitCode == 0 then return .ok out.stdout
    else return .error s!"bpftool {kind} list 失敗 (exit {out.exitCode}): {trimWs out.stderr}"
  catch e =>
    return .error s!"bpftool 不可用（未安裝？）: {e}"

/-- 列舉 /sys/fs/bpf pinned 物件（兩層，唯讀）。目錄不存在回空 + 說明。 -/
def listPinned (root : String := "/sys/fs/bpf") : IO (Array String × Option String) := do
  try
    let entries ← System.FilePath.readDir root
    let mut out : Array String := #[]
    for e in entries do
      out := out.push e.fileName
      try
        let sub ← System.FilePath.readDir e.path
        for s in sub do
          out := out.push (e.fileName ++ "/" ++ s.fileName)
      catch _ => pure ()
    return (out.qsort (· < ·), none)
  catch e =>
    return (#[], some s!"{root} 無法列舉（未掛載 bpffs 或無權限）: {e}")

/-- 收集完整報告（唯讀）。 -/
def collect : IO Report := do
  let mut report : Report := {}
  match ← runBpftool "prog" with
  | .ok out => report := { report with progs := parseProgs out }
  | .error e => report := { report with notes := report.notes.push e }
  match ← runBpftool "map" with
  | .ok out => report := { report with maps := parseMaps out }
  | .error e => report := { report with notes := report.notes.push e }
  match ← runBpftool "link" with
  | .ok out => report := { report with links := parseLinks out }
  | .error e => report := { report with notes := report.notes.push e }
  let (pinned, note) ← listPinned
  report := { report with pinned }
  if let some n := note then
    report := { report with notes := report.notes.push n }
  return report

/-- 報告渲染（純函數）。 -/
def renderReport (r : Report) : String :=
  let progLines := r.progs.map fun p =>
    s!"  prog {p.id}: {p.type} name={p.name} tag={p.tag}"
  let mapLines := r.maps.map fun m =>
    s!"  map {m.id}: {m.type} name={m.name}"
  let linkLines := r.links.map fun l =>
    s!"  link {l.id}: {l.type} prog={l.progId.map toString |>.getD "-"}"
  let pinLines := r.pinned.map fun p => s!"  pinned {p}"
  let noteLines := r.notes.map fun n => s!"  note: {n}"
  String.intercalate "\n" ([
    s!"eBPF 列舉（唯讀）：progs={r.progs.size} maps={r.maps.size} " ++
      s!"links={r.links.size} pinned={r.pinned.size}"]
    ++ progLines.toList ++ mapLines.toList ++ linkLines.toList
    ++ pinLines.toList ++ noteLines.toList)

/-- 命令列版：印報告；--help 顯示用法。回 exit code。 -/
def runBpfArgs (args : List String) : IO UInt32 := do
  if args.contains "--help" || args.contains "-h" then
    IO.println "usage: leanux bpf [--help]  # eBPF 唯讀列舉（bpftool + /sys/fs/bpf）"
    return 0
  IO.println (renderReport (← collect))
  return 0

end Bpf
