import Tools
import Proc
import Sys
import Fs
import App.Top
import App.Log
import App.Bpf
import Net
import Svc
import Kern.Ptrace
import Kern.Perf
import Kern.Fuse
import Kern.BpfLoad
import Proto.Dhcp
import Proto.Dns
import Proto.Mqtt
import Data.Sqlite

/-!
leanux multi-call 入口（busybox 風格）：
  leanux <cat|wc|head|tail|ls|ps|free|df|grep|sort|uniq|du> [args]

ps/free 接 Proc 層解析 /proc，df 接 Sys.Env.statvfs。
-/

open Tools

def usage : String :=
  "用法: leanux <子命令> [args]\n" ++
  "  cat [檔案...]          印出檔案（無檔案讀 stdin）\n" ++
  "  wc [-l|-w|-c] [檔案...] 行/字/byte 計數\n" ++
  "  head [-n N] [檔案]     前 N 行（預設 10）\n" ++
  "  tail [-n N] [檔案]     後 N 行（預設 10）\n" ++
  "  ls [-la] [目錄]        列目錄（一行一名，排序）\n" ++
  "  ps                     列 process（pid + comm，讀 /proc）\n" ++
  "  free                   記憶體用量（讀 /proc/meminfo，KiB）\n" ++
  "  df [-h] [路徑...]      磁碟用量（statvfs，預設 /）\n" ++
  "  grep [-ni] PATTERN [檔案...]  子字串搜尋（非 regex；無匹配 exit 1）\n" ++
  "  sort [-rn] [檔案]      排序行（-n 數值、-r 反轉）\n" ++
  "  uniq [-c] [檔案]       相鄰去重（-c 附計數）\n" ++
  "  du [-h] [路徑...]      遞迴加總大小（預設 .，對照 du -sb）\n" ++
  "  top [--sort cpu|mem]   系統監控（TUI）\n" ++
  "  log [檔案|筆數]        journal/log 分析\n" ++
  "  find [路徑] [-name GLOB] [-type f|d|l] [-size SPEC] [-mtime SPEC]\n" ++
  "  xargs [-n N] [-I REPL] [命令...]  stdin 切詞組 argv 執行\n" ++
  "  tee [-a] [檔案...]     stdin 同時寫 stdout 與檔案\n" ++
  "  cut (-d D -f LIST|-c LIST) [-s] [檔案...]\n" ++
  "  tr [-ds] SET1 [SET2]   字元轉換/刪除/壓縮\n" ++
  "  paste [-d D] [-s] [檔案...]  逐行併排\n" ++
  "  seq [-s SEP] [-w] [FIRST [STEP]] LAST\n" ++
  "  yes [字串] [--count N] 重複印行（預設上限 1000000）\n" ++
  "  env [VAR=VAL...] [命令...] / printenv [VAR]\n" ++
  "  date [-u] [-d @EPOCH] [+FORMAT]（UTC）\n" ++
  "  stat [-c FORMAT] 檔案...\n" ++
  "  file 檔案...           magic 類型判定子集\n" ++
  "  md5sum/sha256sum [檔案...]  純 Lean 雜湊\n" ++
  "  base64 [-d] [-w N] [檔案]\n" ++
  "  hexdump [-C] [檔案]\n" ++
  "  diff [-u] [--label A] [--label B] 檔案1 檔案2\n" ++
  "  patch 原檔 [patch檔]   套用 unified diff\n" ++
  "  grep -E / egrep        regex 搜尋（ERE 子集）\n" ++
  "  sed [-n] SCRIPT [檔案] s///g、p、d、行址\n" ++
  "  awk [-F SEP] PROG [檔案] 欄位/print/pattern 子集\n" ++
  "  tar -c|-t|-x [-z] -f ARCHIVE [路徑...]\n" ++
  "  gzip/gunzip [-c] [檔案] 純 Lean（壓縮為 stored）\n" ++
  "  curl [-X M] [-H H] [-d D] [-o F] URL（http）\n" ++
  "  nc [-l -p PORT] [host port]\n" ++
  "  ss [-l] / ip addr|route|link\n" ++
  "  systemctl ARGS / journalctl [-n N] [-u UNIT]\n" ++
  "  watch [--timeout MS] [-e CMD...] PATH...\n" ++
  "  crontab --check EXPR [--next EPOCH] | FILE\n" ++
  "  strace [-f] [-c] [-e trace=a,b] [-p PID] [--] CMD...\n" ++
  "  bpf [list|probe|load-test]  eBPF 列舉/權限探測/載入嘗試\n" ++
  "  perf [probe|stat -- CMD...] perf_event 探測/量測\n" ++
  "  fuse MOUNTPOINT        掛載記憶體 FS（hello.txt + /proc 映射）\n" ++
  "  dhcpd [--host H] [--port P] [--max N] [--server-ip IP] [--pool A-B]\n" ++
  "  dnsd [--host H] [--port P] [--max N] [--upstream H:P] [name=ip...]\n" ++
  "  mqttd [--host H] [--port P] [--max-clients N]\n" ++
  "  sqlite DB [SQL]        查詢/執行（無 SQL 讀 stdin）\n" ++
  "  pg [--host H] [--port P] [--user U] [--db D] SQL（trust/cleartext）\n" ++
  "  --help                 本說明"

def errln (s : String) : IO Unit := IO.eprintln s

/-- 讀檔案或 stdin（path = "-" 或 none 讀 stdin）。 -/
def readInput (path : Option String) : IO String := do
  match path with
  | none => (← IO.getStdin).readToEnd
  | some "-" => (← IO.getStdin).readToEnd
  | some p => IO.FS.readFile p

/-- 包一層 try/catch，錯誤印 stderr 回 exit 1。 -/
def run (act : IO UInt32) : IO UInt32 := do
  try act
  catch e => errln s!"leanux: {e}"; return 1

def cmdCat (args : List String) : IO UInt32 := run do
  if args.isEmpty then
    IO.print (← readInput none)
  else
    for f in args do IO.print (← readInput (some f))
  return 0

def cmdWc (args : List String) : IO UInt32 := run do
  let mut showL := false; let mut showW := false; let mut showC := false
  let mut files : List String := []
  for a in args do
    if a.startsWith "-" && a.length > 1 && !(a == "-") then
      for c in a.toList.drop 1 do
        match c with
        | 'l' => showL := true
        | 'w' => showW := true
        | 'c' => showC := true
        | _ => errln s!"leanux wc: 未知選項 -{c}"; return 2
    else files := files ++ [a]
  if !showL && !showW && !showC then showL := true; showW := true; showC := true
  let targets : List (Option String) :=
    if files.isEmpty then [none] else files.map some
  let mut totL := 0; let mut totW := 0; let mut totC := 0
  for t in targets do
    let (l, w, c) := wcCounts (← readInput t)
    totL := totL + l; totW := totW + w; totC := totC + c
    let mut parts : List String := []
    if showL then parts := parts ++ [toString l]
    if showW then parts := parts ++ [toString w]
    if showC then parts := parts ++ [toString c]
    let name := t.getD ""
    IO.println (String.intercalate " " parts ++ (if name.isEmpty then "" else " " ++ name))
  if targets.length > 1 then
    let mut parts : List String := []
    if showL then parts := parts ++ [toString totL]
    if showW then parts := parts ++ [toString totW]
    if showC then parts := parts ++ [toString totC]
    IO.println (String.intercalate " " parts ++ " total")
  return 0

/-- 解析 head/tail 參數：-n N、-N、檔案。 -/
def parseHeadTail (args : List String) : Except String (Nat × Option String) := do
  let mut n : Nat := 10
  let mut file : Option String := none
  let mut rest := args
  while !rest.isEmpty do
    match rest with
    | "-n" :: v :: tl =>
      match v.toNat? with
      | some k => n := k; rest := tl
      | none => throw s!"-n 需要數字，得到 {v}"
    | a :: tl =>
      if a.startsWith "-" && a.length > 1 && (a.drop 1).all Char.isDigit then
        n := (a.drop 1).toNat!; rest := tl
      else if file.isNone then
        file := some a; rest := tl
      else throw "只支援一個檔案"
    | [] => rest := []
  return (n, file)

def cmdHeadTail (isHead : Bool) (args : List String) : IO UInt32 := run do
  match parseHeadTail args with
  | .error e => errln s!"leanux: {e}"; return 2
  | .ok (n, file) =>
    let s ← readInput file
    let out := if isHead then takeLines n s else dropLines n s
    if !out.isEmpty then IO.println out
    return 0

def cmdLs (args : List String) : IO UInt32 := run do
  let mut longFmt := false; let mut all := false
  let mut dir : String := "."
  for a in args do
    if a.startsWith "-" && a.length > 1 then
      for c in a.toList.drop 1 do
        match c with
        | 'l' => longFmt := true
        | 'a' => all := true
        | _ => errln s!"leanux ls: 未知選項 -{c}（v0.1 只支援 -l -a）"; return 2
    else dir := a
  let entries ← System.FilePath.readDir dir
  let mut names : List String := []
  for e in entries do
    let name := e.fileName
    if all || !name.startsWith "." then names := names ++ [name]
  names := names.mergeSort (· ≤ ·)
  for name in names do
    if longFmt then
      let path : System.FilePath := dir / name
      let md ← path.metadata
      let kind := match md.type with
        | .dir => "d" | .symlink => "l" | .file => "-" | _ => "?"
      IO.println s!"{kind} {md.byteSize} {name}"
    else
      IO.println name
  return 0

def cmdPs (_args : List String) : IO UInt32 := run do
  let procs ← Proc.readAllProcesses
  IO.println "PID PPID STATE COMM"
  for p in procs do IO.println s!"{p.pid} {p.ppid} {p.state} {p.comm}"
  return 0

def cmdFree (_args : List String) : IO UInt32 := run do
  let m ← Proc.readMeminfo
  let kib (b : Nat) : Nat := b / 1024
  let buffCache := kib (m.buffers + m.cached + (m.get? "SReclaimable").getD 0)
  IO.println "              total        used        free      shared  buff/cache   available"
  IO.println s!"Mem:     {kib m.memTotal}    {kib m.used}    {kib m.memFree}    {kib m.shmem}    {buffCache}    {kib m.memAvailable}"
  IO.println s!"Swap:    {kib m.swapTotal}    {kib (m.swapTotal - m.swapFree)}    {kib m.swapFree}"
  return 0

/-- 人類可讀容量（df -h）。 -/
def human (b : Nat) : String :=
  let units := ["B", "K", "M", "G", "T", "P"]
  let rec go : Nat → List String → String
    | v, [u] => s!"{v}{u}"
    | v, u :: us => if v < 1024 then s!"{v}{u}" else go (v / 1024) us
    | v, [] => toString v
  go b units

def cmdDf (args : List String) : IO UInt32 := run do
  let humanFmt := args.contains "-h"
  let paths := args.filter (· != "-h")
  let paths := if paths.isEmpty then ["/"] else paths
  IO.println "Filesystem      Size      Used     Avail Use% Mounted on"
  for path in paths do
    let st ← Sys.Env.statvfs path
    let used := st.totalBytes - st.freeBytes
    let pct := if st.totalBytes == 0 then 0 else used * 100 / st.totalBytes
    if humanFmt then
      IO.println s!"leanux          {human st.totalBytes}      {human used}     {human st.availBytes}  {pct}% {path}"
    else
      IO.println s!"leanux          {st.totalBytes / 1024}      {used / 1024}     {st.availBytes / 1024}  {pct}% {path}"
  return 0

/-- grep -E：regex 模式（cmdGrep 的 -E 分支共用輸出邏輯）。 -/
def cmdGrepE (lineNum ignoreCase : Bool) (pattern : String)
    (files : List String) : IO UInt32 := do
  match Regex.parse pattern with
  | .error e => errln s!"leanux grep: {e}"; return 2
  | .ok re =>
    let targets : List (Option String) :=
      if files.isEmpty then [none] else files.map some
    let multi := targets.length > 1
    let mut found := false
    let mut hadError := false
    for t in targets do
      try
        let content ← readInput t
        for (line, idx) in (textLines content).zipIdx do
          let hay := if ignoreCase then line.toLower else line
          let re' := if ignoreCase then (Regex.parse pattern.toLower).toOption.getD re else re
          if re'.isMatch hay then
            found := true
            let pfx := (if multi then t.getD "" ++ ":" else "") ++
              (if lineNum then s!"{idx + 1}:" else "")
            IO.println (pfx ++ line)
      catch e =>
        errln s!"leanux grep: {t.getD "stdin"}: {e}"
        hadError := true
    return if hadError then 2 else if found then 0 else 1

/-- grep [-n] [-i] PATTERN [檔案...]：子字串比對（非 regex）。
    有匹配 exit 0、無匹配 exit 1、錯誤 exit 2（對照 GNU）。 -/
def cmdGrep (args : List String) : IO UInt32 := do
  let mut lineNum := false; let mut ignoreCase := false; let mut regexMode := false
  let mut rest : List String := []
  let mut seenDashDash := false
  for a in args do
    if !seenDashDash && rest.isEmpty && a == "--" then seenDashDash := true
    else if !seenDashDash && rest.isEmpty && a.startsWith "-" && a.length > 1 then
      for c in a.toList.drop 1 do
        match c with
        | 'n' => lineNum := true
        | 'i' => ignoreCase := true
        | 'E' => regexMode := true
        | _ => errln s!"leanux grep: 未知選項 -{c}"; return 2
    else rest := rest ++ [a]
  match rest with
  | [] => errln "leanux grep: 缺少 PATTERN"; return 2
  | pattern :: files =>
    if regexMode then return ← cmdGrepE lineNum ignoreCase pattern files
    let targets : List (Option String) :=
      if files.isEmpty then [none] else files.map some
    let multi := targets.length > 1
    let mut found := false
    let mut hadError := false
    for t in targets do
      try
        let content ← readInput t
        for (n, line) in grepLines ignoreCase pattern (textLines content) do
          found := true
          let pfx :=
            (if multi then t.getD "" ++ ":" else "") ++
            (if lineNum then s!"{n}:" else "")
          IO.println (pfx ++ line)
      catch e =>
        errln s!"leanux grep: {t.getD "stdin"}: {e}"
        hadError := true
    return if hadError then 2 else if found then 0 else 1

/-- sort [-r] [-n] [檔案]。 -/
def cmdSort (args : List String) : IO UInt32 := run do
  let mut rev := false; let mut numeric := false
  let mut file : Option String := none
  for a in args do
    if a.startsWith "-" && a.length > 1 && a != "-" then
      for c in a.toList.drop 1 do
        match c with
        | 'r' => rev := true
        | 'n' => numeric := true
        | _ => errln s!"leanux sort: 未知選項 -{c}"; return 2
    else if file.isNone then file := some a
    else errln "leanux sort: 只支援一個檔案"; return 2
  let content ← readInput file
  for line in sortLines numeric rev (textLines content) do IO.println line
  return 0

/-- uniq [-c] [檔案]。 -/
def cmdUniq (args : List String) : IO UInt32 := run do
  let mut counts := false
  let mut file : Option String := none
  for a in args do
    if a.startsWith "-" && a.length > 1 && a != "-" then
      for c in a.toList.drop 1 do
        match c with
        | 'c' => counts := true
        | _ => errln s!"leanux uniq: 未知選項 -{c}"; return 2
    else if file.isNone then file := some a
    else errln "leanux uniq: 只支援一個檔案"; return 2
  let content ← readInput file
  for (n, line) in uniqCounts (textLines content) do
    if counts then IO.println s!"{n} {line}" else IO.println line
  return 0

/-- du 遞迴加總：檔案與 symlink 計 apparent size、目錄本身不計，
    不跟隨 symlink（對照 du -sb）。 -/
partial def duSize (path : System.FilePath) : IO Nat := do
  let md ← path.symlinkMetadata
  match md.type with
  | .dir =>
    let mut total := 0  -- GNU du -sb 不計目錄本身的 st_size
    for e in ← path.readDir do
      total := total + (← duSize e.path)
    return total
  | _ => return md.byteSize.toNat

/-- du [-h] [路徑...]。 -/
def cmdDu (args : List String) : IO UInt32 := run do
  let humanFmt := args.contains "-h"
  let paths := args.filter (· != "-h")
  let paths := if paths.isEmpty then ["."] else paths
  for path in paths do
    let size ← duSize path
    if humanFmt then IO.println s!"{human size}\t{path}"
    else IO.println s!"{size}\t{path}"
  return 0


/-! ## 第三批（v0.7）：find/xargs/tee/cut/tr/paste/seq/yes/env/date/stat/
    file/md5sum/sha256sum/base64/hexdump/diff/patch -/

def readBytesInput (path : Option String) : IO ByteArray := do
  match path with
  | none => (← IO.getStdin).read 104857600
  | some "-" => (← IO.getStdin).read 104857600
  | some p => IO.FS.readBinFile p

/-- 現在 epoch 秒：/proc/stat btime + /proc/uptime。 -/
def nowEpoch : IO Int := do
  let stat ← IO.FS.readFile "/proc/stat"
  let mut btime : Int := 0
  for line in stat.splitOn "\n" do
    if line.startsWith "btime " then
      btime := ((line.drop 6).trimAscii.toString).toInt?.getD 0
  let up ← IO.FS.readFile "/proc/uptime"
  let upSec := ((up.splitOn " ").head?.getD "0").splitOn "." |>.head?.getD "0"
  return btime + (upSec.toInt?.getD 0)

/-- find [路徑...] [-name GLOB] [-type f|d|l] [-size SPEC] [-mtime SPEC]
    [-maxdepth N]。不跟隨 symlink 目錄（Fs.walk）。 -/
def cmdFind (args : List String) : IO UInt32 := run do
  let mut roots : List String := []
  let mut namePat : Option String := none
  let mut typeFilter : Option String := none
  let mut sizeSpec : Option (Char × Nat) := none
  let mut mtimeSpec : Option (Char × Nat) := none
  let mut maxDepth : Nat := 100
  let mut rest := args
  while !rest.isEmpty do
    match rest with
    | "-name" :: v :: tl => namePat := some v; rest := tl
    | "-type" :: v :: tl => typeFilter := some v; rest := tl
    | "-size" :: v :: tl =>
      match parseSizeSpec v with
      | some sp => sizeSpec := some sp; rest := tl
      | none => errln s!"leanux find: -size 規格錯誤 {v}"; return 2
    | "-mtime" :: v :: tl =>
      match parseMtimeSpec v with
      | some sp => mtimeSpec := some sp; rest := tl
      | none => errln s!"leanux find: -mtime 規格錯誤 {v}"; return 2
    | "-maxdepth" :: v :: tl =>
      match v.toNat? with
      | some n => maxDepth := n; rest := tl
      | none => errln "leanux find: -maxdepth 需要數字"; return 2
    | "-print" :: tl => rest := tl
    | a :: tl =>
      if a.startsWith "-" then
        errln s!"leanux find: 未知述詞 {a}"; return 2
      roots := roots ++ [a]; rest := tl
    | [] => rest := []
  if roots.isEmpty then roots := ["."]
  let now ← nowEpoch
  let mut hadError := false
  for root in roots do
    let paths ← try Fs.walk root maxDepth
      catch e => errln s!"leanux find: {root}: {e}"; hadError := true; pure #[]
    for path in paths do
      let base := (path.splitOn "/").getLast?.getD path
      let nameOk := match namePat with
        | none => true
        | some pat => Fs.globMatch pat base
      if !nameOk then continue
      let fi ← try Fs.lstat path catch _ => continue
      let typeOk := match typeFilter with
        | none => true
        | some "f" => fi.isFile
        | some "d" => fi.isDir
        | some "l" => fi.isSymlink
        | some _ => false
      if !typeOk then continue
      let sizeOk := match sizeSpec with
        | none => true
        | some sp => sizeMatches sp fi.size.toNatClampNeg
      if !sizeOk then continue
      let mtimeOk := match mtimeSpec with
        | none => true
        | some sp => mtimeMatches sp now fi.mtimeSec.toInt
      if mtimeOk then IO.println path
  return if hadError then 1 else 0

/-- xargs [-n N] [-I REPL] [--] [命令...]：stdin 切詞組 argv 執行（預設 echo）。 -/
def cmdXargs (args : List String) : IO UInt32 := run do
  let mut perRun : Option Nat := none
  let mut repl : Option String := none
  let mut cmd : List String := []
  let mut rest := args
  let mut seenDashDash := false
  while !rest.isEmpty do
    match rest with
    | "-n" :: v :: tl =>
      if cmd.isEmpty && !seenDashDash then
        perRun := v.toNat?; rest := tl
      else cmd := cmd ++ ["-n", v]; rest := tl
    | "-I" :: v :: tl =>
      if cmd.isEmpty && !seenDashDash then repl := some v; rest := tl
      else cmd := cmd ++ ["-I", v]; rest := tl
    | "--" :: tl =>
      if cmd.isEmpty && !seenDashDash then seenDashDash := true; rest := tl
      else cmd := cmd ++ ["--"]; rest := tl
    | a :: tl =>
      if cmd.isEmpty && !seenDashDash && a.startsWith "-n" && a.length > 2 then
        perRun := (a.drop 2).toString.toNat?; rest := tl
      else if cmd.isEmpty && !seenDashDash && a.startsWith "-I" && a.length > 2 then
        repl := some (a.drop 2).toString; rest := tl
      else cmd := cmd ++ [a]; rest := tl
    | [] => rest := []
  if cmd.isEmpty then cmd := ["echo"]
  let input ← readInput none
  let mut worst : UInt32 := 0
  match repl with
  | some r =>
    for line in textLines input do
      if line.trimAscii.isEmpty then continue
      let argv := cmd.map (fun a => a.replace r line.trimAscii.toString)
      let code ← Sys.Process.spawn argv.toArray
      if code != 0 then worst := code
  | none =>
    let toks := xargsSplit input
    if toks.isEmpty then
      -- GNU xargs 無輸入仍執行一次（除非 -r）
      let code ← Sys.Process.spawn cmd.toArray
      return code
    let chunkSize := perRun.getD toks.length
    let mut i := 0
    while i < toks.length do
      let chunk := (toks.drop i).take chunkSize
      let code ← Sys.Process.spawn (cmd ++ chunk).toArray
      if code != 0 then worst := code
      i := i + chunkSize
  return worst

/-- tee [-a] [檔案...]：stdin 同時寫 stdout 與檔案。 -/
def cmdTee (args : List String) : IO UInt32 := run do
  let append := args.contains "-a"
  let files := args.filter (· != "-a")
  let data ← readBytesInput none
  (← IO.getStdout).write data
  for f in files do
    if append then
      let h ← IO.FS.Handle.mk f .append
      h.write data
      h.flush
    else
      IO.FS.writeBinFile f data
  return 0

/-- cut (-d DELIM -f LIST | -c LIST) [-s] [檔案...]。 -/
def cmdCut (args : List String) : IO UInt32 := run do
  let mut delim : Char := '\t'
  let mut fields : Option (List Nat) := none
  let mut chars : Option (List Nat) := none
  let mut suppress := false
  let mut files : List String := []
  let mut rest := args
  while !rest.isEmpty do
    match rest with
    | "-d" :: v :: tl =>
      delim := v.toList.head?.getD '\t'; rest := tl
    | "-f" :: v :: tl => fields := parseFieldList v; rest := tl
    | "-c" :: v :: tl => chars := parseFieldList v; rest := tl
    | "-s" :: tl => suppress := true; rest := tl
    | a :: tl =>
      if a.startsWith "-d" && a.length > 2 then
        delim := (a.drop 2).toString.toList.head?.getD '\t'
      else if a.startsWith "-f" && a.length > 2 then
        fields := parseFieldList (a.drop 2).toString
      else if a.startsWith "-c" && a.length > 2 then
        chars := parseFieldList (a.drop 2).toString
      else files := files ++ [a]
      rest := tl
    | [] => rest := []
  if fields.isNone && chars.isNone then
    errln "leanux cut: 需要 -f 或 -c"; return 2
  let targets : List (Option String) :=
    if files.isEmpty then [none] else files.map some
  for t in targets do
    for line in textLines (← readInput t) do
      match chars with
      | some cs => IO.println (cutChars cs line)
      | none =>
        match cutFields delim (fields.getD []) suppress line with
        | some out => IO.println out
        | none => pure ()
  return 0

/-- tr [-d] [-s] SET1 [SET2]：stdin 字元轉換/刪除/壓縮。 -/
def cmdTr (args : List String) : IO UInt32 := run do
  let mut delete := false
  let mut squeeze := false
  let mut sets : List String := []
  for a in args do
    if sets.isEmpty && a.startsWith "-" && a.length > 1 && a != "-" then
      for c in a.toList.drop 1 do
        match c with
        | 'd' => delete := true
        | 's' => squeeze := true
        | _ => errln s!"leanux tr: 未知選項 -{c}"; return 2
    else sets := sets ++ [a]
  match sets with
  | [s1] =>
    let input ← readInput none
    if delete then IO.print (trDelete (expandTrSet s1) input)
    else if squeeze then IO.print (trSqueeze (expandTrSet s1) input)
    else errln "leanux tr: 需要 SET2 或 -d/-s"; return 2
  | [s1, s2] =>
    let input ← readInput none
    let out := trTranslate (expandTrSet s1) (expandTrSet s2) input
    IO.print (if squeeze then trSqueeze (expandTrSet s2) out else out)
  | _ => errln "leanux tr: 用法 tr [-ds] SET1 [SET2]"; return 2
  return 0

/-- paste [-d DELIM] [-s] [檔案...]。 -/
def cmdPaste (args : List String) : IO UInt32 := run do
  let mut delim := "\t"
  let mut serial := false
  let mut files : List String := []
  let mut rest := args
  while !rest.isEmpty do
    match rest with
    | "-d" :: v :: tl => delim := v; rest := tl
    | "-s" :: tl => serial := true; rest := tl
    | a :: tl =>
      if a.startsWith "-d" && a.length > 2 then delim := (a.drop 2).toString
      else files := files ++ [a]
      rest := tl
    | [] => rest := []
  let targets : List (Option String) :=
    if files.isEmpty then [none] else files.map some
  let mut contents : List (List String) := []
  for t in targets do
    contents := contents ++ [textLines (← readInput t)]
  let out := if serial then pasteSerial delim contents
             else pasteLines delim contents
  for line in out do IO.println line
  return 0

/-- seq [-s SEP] [-w] [FIRST [STEP]] LAST（整數）。 -/
def cmdSeq (args : List String) : IO UInt32 := run do
  let mut sep := "\n"
  let mut width := false
  let mut nums : List Int := []
  let mut rest := args
  while !rest.isEmpty do
    match rest with
    | "-s" :: v :: tl => sep := v; rest := tl
    | "-w" :: tl => width := true; rest := tl
    | a :: tl =>
      if a.startsWith "-s" && a.length > 2 then
        sep := (a.drop 2).toString; rest := tl
      else match a.toInt? with
      | some n => nums := nums ++ [n]; rest := tl
      | none => errln s!"leanux seq: 非整數 {a}（只支援整數）"; return 2
    | [] => rest := []
  let (first, step, last) := match nums with
    | [l] => (1, 1, l)
    | [f, l] => (f, if f ≤ l then 1 else -1, l)
    | [f, s, l] => (f, s, l)
    | _ => (0, 0, 0)
  if nums.isEmpty || nums.length > 3 then
    errln "leanux seq: 用法 seq [FIRST [STEP]] LAST"; return 2
  if step == 0 then errln "leanux seq: STEP 不可為 0"; return 2
  let vals := seqList first step last
  let strs := vals.map toString
  let strs := if width then
      let w := strs.foldl (fun acc s => max acc s.length) 0
      strs.map fun s =>
        if s.startsWith "-" then
          "-" ++ String.ofList (List.replicate (w - s.length) '0') ++ (s.drop 1).toString
        else String.ofList (List.replicate (w - s.length) '0') ++ s
    else strs
  if !strs.isEmpty then IO.println (String.intercalate sep strs)
  return 0

/-- yes [字串] [--count N]：預設上限 1000000 行防無限（與 GNU 差異，見 README）。 -/
def cmdYes (args : List String) : IO UInt32 := run do
  let mut count : Nat := 1000000
  let mut words : List String := []
  let mut rest := args
  while !rest.isEmpty do
    match rest with
    | "--count" :: v :: tl => count := v.toNat?.getD count; rest := tl
    | "-n" :: v :: tl => count := v.toNat?.getD count; rest := tl
    | a :: tl => words := words ++ [a]; rest := tl
    | [] => rest := []
  let line := if words.isEmpty then "y" else String.intercalate " " words
  let stdout ← IO.getStdout
  let chunk := String.join (List.replicate 1000 (line ++ "\n"))
  let mut remaining := count
  while remaining ≥ 1000 do
    stdout.putStr chunk
    remaining := remaining - 1000
  for _ in List.range remaining do IO.println line
  return 0

/-- 環境變數清單（讀 /proc/self/environ）。 -/
def environList : IO (List String) := do
  let data ← IO.FS.readBinFile "/proc/self/environ"
  let s := String.fromUTF8? data |>.getD ""
  return (s.splitOn "\x00").filter (· != "")

/-- env [VAR=VAL...] [命令...] / printenv [VAR]。 -/
def cmdEnv (isPrintenv : Bool) (args : List String) : IO UInt32 := run do
  if isPrintenv then
    match args with
    | [] => for e in ← environList do IO.println e; return 0
    | [name] =>
      match ← IO.getEnv name with
      | some v => IO.println v; return 0
      | none => return 1
    | _ => errln "leanux printenv: 只接受一個變數名"; return 2
  let mut assigns : List (String × String) := []
  let mut cmd : List String := []
  for a in args do
    if cmd.isEmpty && a.contains '=' && !(a.startsWith "=") then
      match a.splitOn "=" with
      | k :: rest => assigns := assigns ++ [(k, String.intercalate "=" rest)]
      | [] => cmd := cmd ++ [a]
    else cmd := cmd ++ [a]
  if cmd.isEmpty then
    let base ← environList
    let overridden := assigns.map (·.1)
    for e in base do
      let k := (e.splitOn "=").head?.getD ""
      if !overridden.contains k then IO.println e
    for (k, v) in assigns do IO.println s!"{k}={v}"
    return 0
  let child ← IO.Process.spawn
    { cmd := cmd.head!, args := cmd.tail!.toArray, env := (assigns.map fun (k, v) => (k, some v)).toArray }
  return ← child.wait

/-- date [-u] [-d @EPOCH] [+FORMAT]（UTC 計算）。 -/
def cmdDate (args : List String) : IO UInt32 := run do
  let mut fmt := "%a %b %e %H:%M:%S %Z %Y"
  let mut epoch : Option Int := none
  let mut rest := args
  while !rest.isEmpty do
    match rest with
    | "-u" :: tl => rest := tl
    | "--utc" :: tl => rest := tl
    | "-d" :: v :: tl =>
      if v.startsWith "@" then epoch := (v.drop 1).toString.toInt?
      else errln "leanux date: -d 只支援 @EPOCH"; return 2
      rest := tl
    | a :: tl =>
      if a.startsWith "+" then fmt := (a.drop 1).toString; rest := tl
      else errln s!"leanux date: 未知參數 {a}"; return 2
    | [] => rest := []
  let ep ← match epoch with
    | some e => pure e
    | none => nowEpoch
  IO.println (formatDate ep fmt)
  return 0

/-- 權限位元八進位字串（如 "640"、"4755"）。 -/
def octalPerm (bits : UInt32) : String :=
  let cs := (List.range 4).map fun i =>
    Char.ofNat (48 + (bits.toNat >>> ((3 - i) * 3)) % 8)
  String.ofList (if cs.head? == some '0' then cs.tail! else cs)

/-- stat [-c FORMAT] 檔案...（%n %s %a %A %F %Y %u %g 子集）。 -/
def cmdStat (args : List String) : IO UInt32 := run do
  let mut fmt : Option String := none
  let mut files : List String := []
  let mut rest := args
  while !rest.isEmpty do
    match rest with
    | "-c" :: v :: tl => fmt := some v; rest := tl
    | a :: tl =>
      if a.startsWith "-c" && a.length > 2 then fmt := some (a.drop 2).toString
      else files := files ++ [a]
      rest := tl
    | [] => rest := []
  if files.isEmpty then errln "leanux stat: 需要檔案"; return 2
  let mut hadError := false
  for f in files do
    try
      let fi ← Fs.stat f
      let typeName := match fi.fileType with
        | .regular => "regular file"
        | .directory => "directory"
        | .symlink => "symbolic link"
        | .fifo => "fifo"
        | .socket => "socket"
        | .charDevice => "character special file"
        | .blockDevice => "block special file"
        | .unknown => "unknown"
      match fmt with
      | some format =>
        let mut out := format
        out := out.replace "%n" f
        out := out.replace "%s" (toString fi.size)
        out := out.replace "%a" (octalPerm fi.permBits)
        out := out.replace "%A" fi.modeString
        out := out.replace "%F" typeName
        out := out.replace "%Y" (toString fi.mtimeSec)
        out := out.replace "%u" (toString fi.uid)
        out := out.replace "%g" (toString fi.gid)
        IO.println out
      | none =>
        IO.println s!"  File: {f}"
        IO.println s!"  Size: {fi.size}\tType: {typeName}"
        IO.println s!"Access: ({octalPerm fi.permBits}/{fi.modeString})  Uid: {fi.uid}  Gid: {fi.gid}"
        IO.println s!"Modify: {formatDate fi.mtimeSec.toInt "%Y-%m-%d %H:%M:%S"} UTC ({fi.mtimeSec})"
    catch e =>
      errln s!"leanux stat: {f}: {e}"
      hadError := true
  return if hadError then 1 else 0

/-- file 檔案...（magic 子集；- 讀 stdin）。 -/
def cmdFile (args : List String) : IO UInt32 := run do
  let files := if args.isEmpty then ["-"] else args
  let mut hadError := false
  for f in files do
    try
      let data ← readBytesInput (some f)
      IO.println s!"{f}: {fileMagic data}"
    catch e =>
      errln s!"leanux file: {f}: {e}"
      hadError := true
  return if hadError then 1 else 0

/-- md5sum/sha256sum [檔案...]（純 Lean 雜湊）。 -/
def cmdSum (isSha : Bool) (args : List String) : IO UInt32 := run do
  let files := args.filter (fun a => a != "-b" && a != "--binary" && a != "-t" && a != "--text")
  let targets : List (Option String) :=
    if files.isEmpty then [none] else files.map some
  let mut hadError := false
  for t in targets do
    try
      let data ← readBytesInput t
      let hash := if isSha then sha256Hex data else md5Hex data
      IO.println s!"{hash}  {t.getD "-"}"
    catch e =>
      errln s!"leanux {if isSha then "sha256sum" else "md5sum"}: {t.getD "-"}: {e}"
      hadError := true
  return if hadError then 1 else 0

/-- base64 [-d] [-w N] [檔案]。 -/
def cmdBase64 (args : List String) : IO UInt32 := run do
  let mut decode := false
  let mut width : Nat := 76
  let mut file : Option String := none
  let mut rest := args
  while !rest.isEmpty do
    match rest with
    | "-d" :: tl => decode := true; rest := tl
    | "--decode" :: tl => decode := true; rest := tl
    | "-w" :: v :: tl => width := v.toNat?.getD 76; rest := tl
    | a :: tl =>
      if a.startsWith "-w" && a.length > 2 then width := (a.drop 2).toString.toNat?.getD 76
      else if file.isNone then file := some a
      else errln "leanux base64: 只支援一個檔案"; return 2
      rest := tl
    | [] => rest := []
  if decode then
    let text ← readInput file
    match base64Decode text with
    | some data => (← IO.getStdout).write data; return 0
    | none => errln "leanux base64: 輸入非法"; return 1
  let data ← readBytesInput file
  let encoded := wrapColumns width (base64Encode data)
  if !encoded.isEmpty then IO.println encoded
  return 0

/-- hexdump [-C] [檔案]。 -/
def cmdHexdump (args : List String) : IO UInt32 := run do
  let files := args.filter (· != "-C")
  if files.length > 1 then errln "leanux hexdump: 只支援一個檔案"; return 2
  let data ← readBytesInput files.head?
  IO.println (hexdumpC data)
  return 0

/-- diff [-u] [--label A] [--label B] 檔案1 檔案2（exit 0/1/2 對照 GNU）。 -/
def cmdDiff (args : List String) : IO UInt32 := do
  let mut labels : List String := []
  let mut files : List String := []
  let mut rest := args
  while !rest.isEmpty do
    match rest with
    | "-u" :: tl => rest := tl
    | "--label" :: v :: tl => labels := labels ++ [v]; rest := tl
    | a :: tl => files := files ++ [a]; rest := tl
    | [] => rest := []
  match files with
  | [f1, f2] =>
    try
      let a := textLines (← readInput (some f1))
      let b := textLines (← readInput (some f2))
      let labelA := labels[0]?.getD f1
      let labelB := labels[1]?.getD f2
      let out := unifiedDiff labelA labelB a b
      if out.isEmpty then return 0
      IO.print out
      return 1
    catch e =>
      errln s!"leanux diff: {e}"
      return 2
  | _ =>
    errln "leanux diff: 用法 diff [-u] 檔案1 檔案2"
    return 2

/-- patch 原檔 [patch檔]：套用 unified diff 寫回原檔（patch 預設 stdin）。 -/
def cmdPatch (args : List String) : IO UInt32 := run do
  match args with
  | [orig] => patchFile orig none
  | [orig, patchPath] => patchFile orig (some patchPath)
  | _ => errln "leanux patch: 用法 patch 原檔 [patch檔]"; return 2
where
  patchFile (orig : String) (patchPath : Option String) : IO UInt32 := do
    let origLines := textLines (← readInput (some orig))
    let patchText ← readInput patchPath
    match applyPatch origLines patchText with
    | .error e => errln s!"leanux {e}"; return 1
    | .ok newLines =>
      IO.FS.writeFile orig (String.intercalate "\n" newLines ++ "\n")
      IO.println s!"patching file {orig}"
      return 0


/-! ## 第四批（v0.9）子命令 -/


/-- sed [-n] [-e SCRIPT] [SCRIPT] [檔案...] -/
def cmdSed (args : List String) : IO UInt32 := run do
  let mut suppress := false
  let mut script : Option String := none
  let mut files : List String := []
  let mut rest := args
  while !rest.isEmpty do
    match rest with
    | "-n" :: tl => suppress := true; rest := tl
    | "-e" :: s :: tl => script := some (script.getD "" ++ (if script.isSome then ";" else "") ++ s); rest := tl
    | a :: tl =>
      if script.isNone then script := some a else files := files ++ [a]
      rest := tl
    | [] => rest := []
  match script with
  | none => errln "leanux sed: 缺少 script"; return 2
  | some scriptStr =>
    match parseSed scriptStr with
    | .error e => errln s!"leanux sed: {e}"; return 2
    | .ok cmds =>
      let targets : List (Option String) :=
        if files.isEmpty then [none] else files.map some
      for t in targets do
        let content ← readInput t
        for line in sedRun cmds suppress (textLines content) do
          IO.println line
      return 0

/-- awk [-F SEP] PROGRAM [檔案...] -/
def cmdAwk (args : List String) : IO UInt32 := run do
  let mut sep : Option Char := none
  let mut prog : Option String := none
  let mut files : List String := []
  let mut rest := args
  while !rest.isEmpty do
    match rest with
    | "-F" :: s :: tl =>
      sep := s.toList.head?; rest := tl
    | a :: tl =>
      if a.startsWith "-F" && a.length > 2 then
        sep := (a.drop 2).toString.toList.head?; rest := tl
      else if prog.isNone then prog := some a; rest := tl
      else files := files ++ [a]; rest := tl
    | [] => rest := []
  match prog with
  | none => errln "leanux awk: 缺少 program"; return 2
  | some progStr =>
    match parseAwk progStr with
    | .error e => errln s!"leanux awk: {e}"; return 2
    | .ok rules =>
      let targets : List (Option String) :=
        if files.isEmpty then [none] else files.map some
      for t in targets do
        let content ← readInput t
        for line in awkRun rules sep (textLines content) do
          IO.println line
      return 0

/-- tar 子集：-cf ARCHIVE 路徑... / -tf ARCHIVE / -xf ARCHIVE [-C DIR]
    （ARCHIVE 為 - 表示 stdout/stdin；-z 配合 gzip 純 Lean 壓縮/解壓） -/
def cmdTar (args : List String) : IO UInt32 := run do
  let mut tarMode : Char := ' '
  let mut archive : Option String := none
  let mut useGzip := false
  let mut chdir : Option String := none
  let mut paths : List String := []
  let mut rest := args
  while !rest.isEmpty do
    match rest with
    | "-C" :: d :: tl => chdir := some d; rest := tl
    | a :: tl =>
      let a' := if a.startsWith "-" then (a.drop 1).toString else a
      if tarMode == ' ' && (a'.contains 'c' || a'.contains 't' || a'.contains 'x')
          && a'.all (fun c => "ctxfzv".toList.contains c) then
        tarMode := if a'.contains 'c' then 'c' else if a'.contains 't' then 't' else 'x'
        useGzip := a'.contains 'z'
        if a'.contains 'f' then
          match tl with
          | f :: tl2 => archive := some f; rest := tl2
          | [] => errln "leanux tar: -f 需要檔案名"; return 2
        else rest := tl
      else paths := paths ++ [a]; rest := tl
    | [] => rest := []
  let readArchive : IO ByteArray := do
    let raw ← match archive with
      | some "-" | none => (← IO.getStdin).readBinToEnd
      | some f => IO.FS.readBinFile f
    if useGzip || (raw.size >= 2 && raw[0]! == 0x1f && raw[1]! == 0x8b) then
      match gzipDecompress raw with
      | .ok d => return d
      | .error e => throw (IO.userError e)
    else return raw
  match tarMode with
  | 'c' =>
    let mut entries : List TarEntry := []
    for p in paths do
      let all ← Fs.walk p
      for path in all do
        let fi ← Fs.lstat path
        let perm := fi.permBits.toNat
        let mt := fi.mtimeSec.toNatClampNeg
        if fi.isDir then
          entries := entries ++ [TarEntry.mk (path ++ "/") perm mt '5' ByteArray.empty]
        else if fi.isFile then
          let data ← IO.FS.readBinFile path
          entries := entries ++ [TarEntry.mk path perm mt '0' data]
    match tarCreate entries with
    | .error e => errln s!"leanux tar: {e}"; return 2
    | .ok bytes =>
      let out := if useGzip then gzipCompress bytes else bytes
      match archive with
      | some "-" | none => (← IO.getStdout).write out
      | some f => IO.FS.writeBinFile f out
      return 0
  | 't' =>
    match tarParse (← readArchive) with
    | .error e => errln s!"leanux tar: {e}"; return 2
    | .ok entries =>
      for e in entries do IO.println e.name
      return 0
  | 'x' =>
    match tarParse (← readArchive) with
    | .error e => errln s!"leanux tar: {e}"; return 2
    | .ok entries =>
      let base := chdir.getD "."
      for e in entries do
        -- 路徑穿越防護：拒絕絕對路徑與 ..
        if e.name.startsWith "/" || (e.name.splitOn "/").contains ".." then
          errln s!"leanux tar: 拒絕不安全路徑 {e.name}"; return 2
        let dest : System.FilePath := base / e.name
        if e.typeflag == '5' then
          IO.FS.createDirAll dest
        else
          if let some parent := dest.parent then IO.FS.createDirAll parent
          IO.FS.writeBinFile dest e.data
      return 0
  | _ => errln "leanux tar: 需要 -c/-t/-x"; return 2

/-- gzip [-c] [檔案] / gunzip [-c] [檔案]（純 Lean；-c 輸出 stdout，
    無 -c 時 gzip 寫 檔案.gz 並保留原檔——與 GNU 不同，不刪原檔）。 -/
def cmdGzip (decompress : Bool) (args : List String) : IO UInt32 := run do
  let toStdout := args.contains "-c"
  let files := args.filter (fun a => !a.startsWith "-")
  let targets : List (Option String) :=
    if files.isEmpty then [none] else files.map some
  for t in targets do
    let data ← match t with
      | none => (← IO.getStdin).readBinToEnd
      | some "-" => (← IO.getStdin).readBinToEnd
      | some f => IO.FS.readBinFile f
    let out ← if decompress then
        match gzipDecompress data with
        | .ok d => pure d
        | .error e => throw (IO.userError e)
      else pure (gzipCompress data)
    if toStdout || t.isNone || t == some "-" then
      (← IO.getStdout).write out
    else
      let f := t.get!
      let dest := if decompress then
          if f.endsWith ".gz" then String.ofList (f.toList.take (f.length - 3)) else f ++ ".out"
        else f ++ ".gz"
      IO.FS.writeBinFile dest out
  return 0

/-- 解析 http://host[:port]/path（僅 http；https 需 TLS，未支援）。 -/
def parseHttpUrl (url : String) : Except String (String × Nat × String) := do
  unless url.startsWith "http://" do
    throw s!"只支援 http://（https 未支援）: {url}"
  let rest := (url.drop 7).toString
  let (authority, path) := match rest.splitOn "/" with
    | a :: tl => (a, "/" ++ String.intercalate "/" tl)
    | [] => (rest, "/")
  match authority.splitOn ":" with
  | [host] => return (host, 80, path)
  | [host, port] => match port.toNat? with
    | some p => return (host, p, path)
    | none => throw s!"port 非數字: {port}"
  | _ => throw s!"URL 格式錯誤: {url}"

/-- curl 子集：[-X METHOD] [-H 'K: V']... [-d DATA] [-o FILE] [-i] URL -/
def cmdCurl (args : List String) : IO UInt32 := run do
  let mut method : Option String := none
  let mut headers : List String := []
  let mut data : Option String := none
  let mut outfile : Option String := none
  let mut showHeaders := false
  let mut url : Option String := none
  let mut rest := args
  while !rest.isEmpty do
    match rest with
    | "-X" :: m :: tl => method := some m; rest := tl
    | "-H" :: h :: tl => headers := headers ++ [h]; rest := tl
    | "-d" :: d :: tl => data := some d; rest := tl
    | "--data" :: d :: tl => data := some d; rest := tl
    | "-o" :: f :: tl => outfile := some f; rest := tl
    | "-i" :: tl => showHeaders := true; rest := tl
    | "-s" :: tl => rest := tl
    | a :: tl =>
      if a.startsWith "-H" && a.length > 2 then headers := headers ++ [(a.drop 2).toString]
      else if url.isNone then url := some a
      rest := tl
    | [] => rest := []
  match url with
  | none => errln "leanux curl: 缺少 URL"; return 2
  | some urlStr =>
    match parseHttpUrl urlStr with
    | .error e => errln s!"leanux curl: {e}"; return 2
    | .ok (host, port, path) =>
      let m := method.getD (if data.isSome then "POST" else "GET")
      let body := data.getD ""
      let mut req := s!"{m} {path} HTTP/1.1\r\nHost: {host}\r\nConnection: close\r\n"
      if data.isSome then
        req := req ++ s!"Content-Length: {body.toUTF8.size}\r\n" ++
          "Content-Type: application/x-www-form-urlencoded\r\n"
      for h in headers do req := req ++ h ++ "\r\n"
      req := req ++ "\r\n" ++ body
      let ip ← Net.resolve host
      let stream ← Net.tcpConnect ip port
      let _ ← stream.sendStr req
      let resp ← stream.recvAll
      stream.close
      let respStr := (String.fromUTF8? resp).getD ""
      let (head, respBody) := match respStr.splitOn "\r\n\r\n" with
        | h :: tl => (h, String.intercalate "\r\n\r\n" tl)
        | [] => (respStr, "")
      -- chunked 解碼子集
      let respBody := if head.toLower.contains "transfer-encoding: chunked" then
          Id.run do
            let mut out := ""
            let mut rest := respBody
            let mut done := false
            while !done do
              match rest.splitOn "\r\n" with
              | [] => done := true
              | sizeLine :: tl =>
                let size := (sizeLine.splitOn ";").head!.trimAscii.toString
                let n := size.toList.foldl (fun acc c =>
                  acc * 16 + (if c.isDigit then c.toNat - '0'.toNat
                    else if 'a' ≤ c && c ≤ 'f' then c.toNat - 'a'.toNat + 10
                    else if 'A' ≤ c && c ≤ 'F' then c.toNat - 'A'.toNat + 10 else 0)) 0
                if n == 0 then done := true
                else
                  let chunk := String.intercalate "\r\n" tl
                  out := out ++ String.ofList (chunk.toList.take n)
                  rest := String.ofList (chunk.toList.drop (n + 2))
            return out
        else respBody
      if showHeaders then IO.println head; IO.println ""
      match outfile with
      | some f => IO.FS.writeFile f respBody
      | none => IO.print respBody
      -- 狀態碼 >= 400 回傳非零（近似 curl --fail 的弱版：仍輸出 body）
      let status := ((head.splitOn " ")[1]?.getD "0").toNat?.getD 0
      return if status >= 400 then 22 else 0

/-- nc 子集：nc [-l] [-p PORT] [host port]（TCP；stdin→socket→stdout）。 -/
def cmdNc (args : List String) : IO UInt32 := run do
  let mut listen := false
  let mut port : Option Nat := none
  let mut positional : List String := []
  let mut rest := args
  while !rest.isEmpty do
    match rest with
    | "-l" :: tl => listen := true; rest := tl
    | "-p" :: p :: tl => port := p.toNat?; rest := tl
    | a :: tl => positional := positional ++ [a]; rest := tl
    | [] => rest := []
  let relay (stream : Net.Stream) : IO UInt32 := do
    -- 先把 stdin 全部送出（若有資料），再讀回應至 EOF
    let input ← (← IO.getStdin).readBinToEnd
    if !input.isEmpty then
      let _ ← stream.sendAll input
      stream.shutdown Net.SHUT_WR
    let resp ← stream.recvAll
    (← IO.getStdout).write resp
    stream.close
    return 0
  if listen then
    let p := port.or (positional.head?.bind (·.toNat?)) |>.getD 0
    if p == 0 then errln "leanux nc: -l 需要 -p PORT"; return 2
    let listener ← Net.TcpListener.bind "0.0.0.0" p
    let stream ← listener.accept
    listener.close
    relay stream
  else
    match positional with
    | [host, portStr] =>
      match portStr.toNat? with
      | some p =>
        let ip ← Net.resolve host
        relay (← Net.tcpConnect ip p)
      | none => errln "leanux nc: port 非數字"; return 2
    | _ => errln "leanux nc: 用法 nc host port 或 nc -l -p port"; return 2

/-- ss 子集：列 TCP 連線（讀 /proc/net/tcp{,6}）。 -/
def cmdSs (args : List String) : IO UInt32 := run do
  let listeningOnly := args.contains "-l"
  IO.println "State  Local Address:Port  Peer Address:Port"
  let stateName : Nat → String
    | 1 => "ESTAB" | 2 => "SYN-SENT" | 3 => "SYN-RECV" | 4 => "FIN-WAIT-1"
    | 5 => "FIN-WAIT-2" | 6 => "TIME-WAIT" | 7 => "CLOSE" | 8 => "CLOSE-WAIT"
    | 9 => "LAST-ACK" | 10 => "LISTEN" | 11 => "CLOSING" | _ => "UNKNOWN"
  let hexNat (s : String) : Nat := s.toList.foldl (fun acc c =>
    acc * 16 + (if c.isDigit then c.toNat - '0'.toNat
      else if 'A' ≤ c && c ≤ 'F' then c.toNat - 'A'.toNat + 10
      else if 'a' ≤ c && c ≤ 'f' then c.toNat - 'a'.toNat + 10 else 0)) 0
  let fmtAddr (s : String) : String :=
    match s.splitOn ":" with
    | [ipHex, portHex] =>
      let ip := if ipHex.length == 8 then
          let bs := (List.range 4).map fun i =>
            hexNat (String.ofList ((ipHex.toList.drop (i * 2)).take 2))
          -- /proc/net/tcp IPv4 為 little-endian
          String.intercalate "." (bs.reverse.map toString)
        else s!"[{ipHex}]"
      s!"{ip}:{hexNat portHex}"
    | _ => s
  for file in ["/proc/net/tcp", "/proc/net/tcp6"] do
    let content ← try IO.FS.readFile file catch _ => pure ""
    for line in (textLines content).drop 1 do
      let fields := (line.splitOn " ").filter (fun s => !s.isEmpty)
      match fields with
      | _ :: loc :: remote :: st :: _ =>
        let state := hexNat st
        if !listeningOnly || state == 10 then
          IO.println s!"{stateName state}  {fmtAddr loc}  {fmtAddr remote}"
      | _ => pure ()
  return 0

/-- ip 子集：ip addr|route|link（接 Net.Netlink）。 -/
def cmdIp (args : List String) : IO UInt32 := run do
  let links ← Net.nlLinks
  match args with
  | "link" :: _ =>
    for l in links do
      let flags := (if l.up then "UP" else "DOWN") ++
        (if l.running then ",RUNNING" else "")
      IO.println s!"{l.index}: {l.name}: <{flags}> mtu {l.mtu}"
      IO.println s!"    link/ether {l.mac}"
    return 0
  | "addr" :: _ | "a" :: _ =>
    let addrs ← Net.nlAddrs
    for l in links do
      IO.println s!"{l.index}: {l.name}: <{if l.up then "UP" else "DOWN"}> mtu {l.mtu}"
      for a in addrs do
        if a.index == l.index then
          let fam := if a.family == 2 then "inet" else "inet6"
          IO.println s!"    {fam} {a.address}/{a.prefixLen} scope {a.scope} {a.label}"
    return 0
  | "route" :: _ | "r" :: _ =>
    let routes ← Net.nlRoutes
    for r in routes do
      if (r.table == 254 || r.table == 0) && r.family == 2 then  -- main table, IPv4
        let dst := if r.isDefault then "default"
          else s!"{r.dst}/{r.dstLen}"
        let via := if r.gateway.isEmpty then "" else s!" via {r.gateway}"
        IO.println s!"{dst}{via} dev {r.devName links} metric {r.metric}"
    return 0
  | _ => errln "leanux ip: 用法 ip addr|route|link"; return 2

/-- systemctl 子集：list-units / is-active UNIT / status UNIT
    （呼叫系統 systemctl 解析輸出；無 systemd 時誠實報錯）。 -/
def cmdSystemctl (args : List String) : IO UInt32 := run do
  let out ← try
      IO.Process.output
        { cmd := "systemctl", args := (args ++ ["--no-pager", "--no-legend"]).toArray }
    catch e => throw (IO.userError s!"無法執行 systemctl: {e}")
  IO.print out.stdout
  if !out.stderr.isEmpty then errln out.stderr.trimAscii.toString
  return out.exitCode

/-- journalctl 子集：[-n N] [-u UNIT]（接 Svc.queryJournal）。 -/
def cmdJournalctl (args : List String) : IO UInt32 := run do
  let mut count := 20
  let mut unit : Option String := none
  let mut rest := args
  while !rest.isEmpty do
    match rest with
    | "-n" :: n :: tl => count := n.toNat?.getD 20; rest := tl
    | "-u" :: u :: tl => unit := some u; rest := tl
    | a :: tl =>
      if a.startsWith "-n" && a.length > 2 then count := (a.drop 2).toNat?.getD 20
      rest := tl
    | [] => rest := []
  match ← Svc.queryJournal count unit with
  | .error e => errln s!"leanux journalctl: {e}"; return 1
  | .ok entries =>
    for e in entries do
      let ts := match e.realtimeUsec with
        | some us => formatDate (us / 1000000) "%b %d %H:%M:%S"
        | none => "--- -- --:--:--"
      IO.println s!"{ts} {e.hostname.getD ""} {e.unit.getD ""}[{e.pid.getD 0}]: {e.message}"
    return 0

/-- watch 子集：watch [--timeout MS] [-e CMD...] PATH...
    inotify 監看；事件印出（或執行命令），逾時結束。 -/
def cmdWatch (args : List String) : IO UInt32 := run do
  let mut timeoutMs : Int32 := -1
  let mut cmd : List String := []
  let mut paths : List String := []
  let mut rest := args
  while !rest.isEmpty do
    match rest with
    | "--timeout" :: n :: tl => timeoutMs := (n.toInt?.getD 0).toInt32; rest := tl
    | "-e" :: tl => cmd := tl; rest := []
    | a :: tl => paths := paths ++ [a]; rest := tl
    | [] => rest := []
  if paths.isEmpty then errln "leanux watch: 需要至少一個路徑"; return 2
  let watcher ← Fs.Watch.init
  let mut wdPath : List (Int32 × String) := []
  for p in paths do
    let wd ← watcher.addWatch p
    wdPath := wdPath ++ [(wd, p)]
  let start ← IO.monoMsNow
  let mut done := false
  while !done do
    let now ← IO.monoMsNow
    let remain : Int32 := if timeoutMs < 0 then -1
      else
        let r := timeoutMs.toInt - (now - start)
        if r ≤ 0 then 0 else r.toInt32
    if timeoutMs >= 0 && remain == 0 then done := true
    else
      let events ← watcher.readEvents remain
      if events.isEmpty && timeoutMs >= 0 then done := true
      for ev in events do
        let base := (wdPath.find? (fun (wd, _) => wd == ev.wd)).map (·.2) |>.getD "?"
        let full := if ev.name.isEmpty then base else base ++ "/" ++ ev.name
        let names := String.intercalate "," (Fs.Watch.maskNames ev.mask)
        IO.println s!"{names} {full}"
        (← IO.getStdout).flush
        if !cmd.isEmpty then
          let _ ← Sys.Process.spawn cmd.toArray
  watcher.close
  return 0

/-- crontab 子集：
    crontab --check "EXPR" [--next EPOCH]  驗證並印下次執行（UTC）
    crontab FILE                            驗證檔案每行（# 註解/空行跳過） -/
def cmdCrontab (args : List String) : IO UInt32 := run do
  match args with
  | "--check" :: expr :: rest =>
    match parseCron expr with
    | .error e => errln s!"leanux crontab: {e}"; return 1
    | .ok c =>
      IO.println s!"ok: {expr}"
      let after : Int := match rest with
        | "--next" :: n :: _ => n.toInt?.getD 0
        | _ => 0
      match cronNext c after with
      | some t =>
        IO.println s!"next: {t} ({formatDate t "%Y-%m-%d %H:%M:%S %a"} UTC)"
        return 0
      | none => errln "leanux crontab: 5 年內無執行時間"; return 1
  | [file] =>
    let content ← IO.FS.readFile file
    let mut bad := 0
    for (line, idx) in (textLines content).zipIdx do
      let t := line.trimAscii.toString
      if !t.isEmpty && !t.startsWith "#" then
        -- 前 5 欄位為表達式，其餘為命令
        let fields := (t.splitOn " ").filter (fun s => !s.isEmpty)
        let expr := String.intercalate " " (fields.take 5)
        match parseCron expr with
        | .ok _ => IO.println s!"line {idx + 1}: ok"
        | .error e =>
          IO.println s!"line {idx + 1}: {e}"
          bad := bad + 1
    return if bad == 0 then 0 else 1
  | _ =>
    errln "leanux crontab: 用法 crontab --check \"EXPR\" [--next EPOCH] 或 crontab FILE"
    return 2


/-! ## v1.7 子命令補齊：strace/bpf/perf/fuse/伺服器/sqlite/pg -/

/-- strace 子集：strace [-f] [-c] [-e trace=a,b] [-p PID] [--] CMD... -/
def cmdStrace (args : List String) : IO UInt32 := run do
  let mut opts : Kern.TraceOptions := {}
  let mut attachPid : Option Int32 := none
  let mut cmd : List String := []
  let mut rest := args
  while !rest.isEmpty && cmd.isEmpty do
    match rest with
    | "-f" :: tl => opts := { opts with followFork := true }; rest := tl
    | "-c" :: tl => opts := { opts with summaryOnly := true }; rest := tl
    | "-e" :: v :: tl =>
      let names := ((v.splitOn "=").getLast?.getD v).splitOn ","
      opts := { opts with filter := names.filter (· != "") }; rest := tl
    | "-p" :: v :: tl =>
      attachPid := v.toInt?.map Int.toInt32; rest := tl
    | "--" :: tl => cmd := tl; rest := []
    | a :: tl =>
      if a.startsWith "-e" && a.length > 2 then
        let v := (a.drop 2).toString
        let names := ((v.splitOn "=").getLast?.getD v).splitOn ","
        opts := { opts with filter := names.filter (· != "") }; rest := tl
      else cmd := a :: tl; rest := []
    | [] => rest := []
  match attachPid, cmd with
  | some pid, _ =>
    let r ← Kern.traceAttach pid opts
    return r.exitCode.toUInt32
  | none, [] =>
    errln "leanux strace: 用法 strace [-f] [-c] [-e trace=a,b] [-p PID] [--] CMD..."
    return 2
  | none, _ =>
    let r ← Kern.traceCommand cmd opts
    return r.exitCode.toUInt32

/-- bpf：list（唯讀列舉，App.Bpf）/ probe（權限探測）/ load-test（載入嘗試）。 -/
def cmdBpf (args : List String) : IO UInt32 := run do
  match args with
  | [] | ["list"] => Bpf.runBpfArgs []
  | ["probe"] =>
    IO.println (← Kern.BpfLoad.probe)
    return 0
  | ["load-test"] =>
    IO.println (← Kern.BpfLoad.probe)
    match ← Kern.BpfLoad.Prog.load .xdp Kern.BpfLoad.progXdpPass
        "GPL" "leanux_xdp_pass" with
    | .ok p =>
      IO.println s!"XDP pass 程式載入成功 fd={p.fd}"
      p.close
      return 0
    | .error e =>
      errln s!"載入失敗（權限/環境限制）：{e}"
      return 1
  | _ =>
    errln "leanux bpf: 用法 bpf [list|probe|load-test]"
    return 2

/-- perf：probe（paranoid + 開計數器探測）/ stat -- CMD...（量測外部命令）。 -/
def cmdPerf (args : List String) : IO UInt32 := run do
  match args with
  | [] | ["probe"] =>
    let paranoid ← Kern.Perf.paranoid
    IO.println s!"perf_event_paranoid={paranoid.map toString |>.getD "?"}"
    match Kern.Perf.probe with
    | .ok () => IO.println "perf_event 可用"; return 0
    | .error e => IO.println s!"perf_event 不可用：{e}"; return 1
  | "stat" :: rest =>
    let cmd := match rest with | "--" :: tl => tl | _ => rest
    if cmd.isEmpty then
      errln "leanux perf stat: 需要命令"; return 2
    match ← Kern.Perf.measureCmd cmd with
    | .ok (counts, code) =>
      IO.println counts.format
      return code.toNat.toUInt32
    | .error e =>
      errln s!"leanux perf stat: {e}"; return 1
  | _ =>
    errln "leanux perf: 用法 perf [probe|stat -- CMD...]"
    return 2

/-- fuse MOUNTPOINT：記憶體 FS（hello.txt）+ /proc 映射，阻塞至卸載。 -/
def cmdFuse (args : List String) : IO UInt32 := run do
  match args with
  | [mountpoint] =>
    if !(← Kern.Fuse.deviceAvailable) then
      errln "leanux fuse: /dev/fuse 不存在，此環境無法掛載"
      return 1
    let fs : Kern.Fuse.MemFS :=
      { root := .dir [("hello.txt",
          .file "hello from Lean FUSE\n".toUTF8)] }
    let procMap := [("/uptime", "/proc/uptime"),
      ("/meminfo", "/proc/meminfo"), ("/version", "/proc/version"),
      ("/loadavg", "/proc/loadavg")]
    IO.println s!"掛載於 {mountpoint}（fusermount3 -u {mountpoint} 卸載）"
    let rc ← Kern.Fuse.mount fs mountpoint procMap
    return rc.toUInt32
  | _ =>
    errln "leanux fuse: 用法 fuse MOUNTPOINT"
    return 2

/-- 解析 server 類選項（host/port/max），回 (host, port, max, 其餘)。 -/
def parseServerOpts (args : List String) (defPort : Nat) :
    String × Nat × Nat × List String := Id.run do
  let mut host := "127.0.0.1"
  let mut port := defPort
  let mut maxN := 0
  let mut rest : List String := []
  let mut xs := args
  while !xs.isEmpty do
    match xs with
    | "--host" :: v :: tl => host := v; xs := tl
    | "--port" :: v :: tl => port := v.toNat?.getD defPort; xs := tl
    | "--max" :: v :: tl => maxN := v.toNat?.getD 0; xs := tl
    | "--max-clients" :: v :: tl => maxN := v.toNat?.getD 0; xs := tl
    | a :: tl => rest := rest ++ [a]; xs := tl
    | [] => xs := []
  return (host, port, maxN, rest)

/-- dhcpd：DHCP server 子集（預設 port 67 需特權；測試用 --port 高位）。 -/
def cmdDhcpd (args : List String) : IO UInt32 := run do
  let (host, port, maxN, rest) := parseServerOpts args 67
  let mut cfg : Proto.Dhcp.Config := {}
  let mut xs := rest
  while !xs.isEmpty do
    match xs with
    | "--server-ip" :: v :: tl =>
      cfg := { cfg with serverIp := v, router := v, dns := v }; xs := tl
    | "--pool" :: v :: tl =>
      match v.splitOn "-" with
      | [a, b] => cfg := { cfg with poolStart := a, poolEnd := b }
      | _ => errln s!"leanux dhcpd: --pool 需 A-B 格式，得到 {v}"; return 2
      xs := tl
    | a :: _ => errln s!"leanux dhcpd: 未知參數 {a}"; return 2
    | [] => xs := []
  IO.println s!"dhcpd 監聽 {host}:{port}（server {cfg.serverIp}，池 {cfg.poolStart}-{cfg.poolEnd}）"
  let leases ← Proto.Dhcp.serveUdp cfg host port maxN
  IO.println s!"結束，租約 {leases.length} 筆"
  return 0

/-- dnsd：靜態 zone DNS server；name=ip 參數加 A 記錄。 -/
def cmdDnsd (args : List String) : IO UInt32 := run do
  let (host, port, maxN, rest) := parseServerOpts args 53
  let mut zone : Proto.Dns.Zone :=
    [{ name := "localhost", rtype := Proto.Dns.TYPE_A, ttl := 300,
       rdata := Proto.Dns.aData "127.0.0.1" }]
  let mut upstream : Option (String × Nat) := none
  let mut xs := rest
  while !xs.isEmpty do
    match xs with
    | "--upstream" :: v :: tl =>
      match v.splitOn ":" with
      | [h, p] => upstream := some (h, p.toNat?.getD 53)
      | _ => upstream := some (v, 53)
      xs := tl
    | a :: tl =>
      match a.splitOn "=" with
      | [name, ip] =>
        zone := zone ++ [{ name, rtype := Proto.Dns.TYPE_A, ttl := 300,
                            rdata := Proto.Dns.aData ip }]
      | _ => errln s!"leanux dnsd: 參數需 name=ip，得到 {a}"; return 2
      xs := tl
    | [] => xs := []
  IO.println s!"dnsd 監聽 {host}:{port}（zone {zone.length} 筆）"
  Proto.Dns.serveUdp zone host port upstream maxN
  return 0

/-- mqttd：MQTT broker 子集。 -/
def cmdMqttd (args : List String) : IO UInt32 := run do
  let (host, port, maxN, rest) := parseServerOpts args 1883
  if !rest.isEmpty then
    errln s!"leanux mqttd: 未知參數 {rest.head!}"; return 2
  IO.println s!"mqttd 監聽 {host}:{port}"
  Proto.Mqtt.serve host port maxN
  return 0

/-- sqlite DB [SQL]：SELECT/PRAGMA/WITH 印列（tab 分隔），其餘 exec。 -/
def cmdSqlite (args : List String) : IO UInt32 := run do
  match args with
  | [] =>
    errln "leanux sqlite: 用法 sqlite DB [SQL]"; return 2
  | dbPath :: sqlParts =>
    let sql ← if sqlParts.isEmpty then readInput none
      else pure (String.intercalate " " sqlParts)
    let head := (sql.trimAscii.toString.splitOn " ").head?.getD ""
      |>.toLower
    Data.Sqlite.withDb dbPath fun db => do
      if head == "select" || head == "pragma" || head == "with" then
        let rows ← db.query sql
        for row in rows do
          IO.println (String.intercalate "\t"
            (row.map toString).toList)
      else
        db.exec sql
        IO.println s!"ok（changes={← db.changes}）"
    return 0

/-! ### pg：PostgreSQL wire protocol 子集（Simple Query，trust/cleartext） -/

private def pgPut32 (n : Nat) : ByteArray :=
  ⟨#[(n / 16777216).toUInt8, (n / 65536).toUInt8,
     (n / 256).toUInt8, n.toUInt8]⟩

private def pgGet32 (b : ByteArray) (i : Nat) : Nat :=
  (b.get! i).toNat * 16777216 + (b.get! (i+1)).toNat * 65536 +
  (b.get! (i+2)).toNat * 256 + (b.get! (i+3)).toNat

/-- 串流讀取器：buffer 暫存未消費 bytes。 -/
private structure PgConn where
  stream : Net.Stream
  buf : IO.Ref ByteArray

private partial def pgReadExact (c : PgConn) (n : Nat) : IO ByteArray := do
  let cur ← c.buf.get
  if cur.size >= n then
    c.buf.set (cur.extract n cur.size)
    return cur.extract 0 n
  let chunk ← c.stream.recv 8192
  if chunk.isEmpty then
    throw (IO.userError "pg: 連線被關閉")
  c.buf.set (cur ++ chunk)
  pgReadExact c n

/-- 讀一則後端訊息：(type byte, body)。 -/
private def pgReadMsg (c : PgConn) : IO (UInt8 × ByteArray) := do
  let hdr ← pgReadExact c 5
  let len := pgGet32 hdr 1
  let body ← pgReadExact c (len - 4)
  return (hdr.get! 0, body)

private def pgCStr (b : ByteArray) (i : Nat) : String × Nat := Id.run do
  let mut j := i
  while j < b.size && b.get! j != 0 do j := j + 1
  return (String.fromUTF8! (b.extract i j), j + 1)

/-- pg [--host H] [--port P] [--user U] [--db D] [--password PW] SQL
    Simple Query 子集；auth 支援 trust 與 cleartext，MD5/SCRAM 誠實報錯。 -/
def cmdPg (args : List String) : IO UInt32 := run do
  let mut host := "127.0.0.1"
  let mut port := 5432
  let mut user := "postgres"
  let mut db := ""
  let mut password := ""
  let mut sqlParts : List String := []
  let mut xs := args
  while !xs.isEmpty do
    match xs with
    | "--host" :: v :: tl => host := v; xs := tl
    | "--port" :: v :: tl => port := v.toNat?.getD 5432; xs := tl
    | "--user" :: v :: tl => user := v; xs := tl
    | "--db" :: v :: tl => db := v; xs := tl
    | "--password" :: v :: tl => password := v; xs := tl
    | a :: tl => sqlParts := sqlParts ++ [a]; xs := tl
    | [] => xs := []
  if sqlParts.isEmpty then
    errln "leanux pg: 用法 pg [--host H] [--port P] [--user U] [--db D] SQL"
    return 2
  let sql := String.intercalate " " sqlParts
  let stream ← Net.tcpConnect host port
  let conn : PgConn := ⟨stream, ← IO.mkRef ByteArray.empty⟩
  -- StartupMessage：len + protocol 196608 + user/database 參數
  let params := "user".toUTF8 ++ ⟨#[0]⟩ ++ user.toUTF8 ++ ⟨#[0]⟩ ++
    (if db.isEmpty then ByteArray.empty
     else "database".toUTF8 ++ ⟨#[0]⟩ ++ db.toUTF8 ++ ⟨#[0]⟩) ++ ⟨#[0]⟩
  let startup := pgPut32 (8 + params.size) ++ pgPut32 196608 ++ params
  let _ ← stream.sendAll startup
  -- 等 ReadyForQuery（處理 auth）
  let mut ready := false
  while !ready do
    let (ty, body) ← pgReadMsg conn
    match ty with
    | 82 =>  -- 'R' Authentication
      let code := pgGet32 body 0
      if code == 0 then pure ()  -- trust/ok
      else if code == 3 then     -- cleartext
        let msg := ⟨#[112]⟩ ++ pgPut32 (password.length + 5) ++
          password.toUTF8 ++ ⟨#[0]⟩
        let _ ← stream.sendAll msg
      else
        errln s!"leanux pg: 不支援的 auth 方式 code={code}（僅 trust/cleartext；MD5/SCRAM 未實作）"
        return 1
    | 90 => ready := true        -- 'Z' ReadyForQuery
    | 69 =>                      -- 'E' ErrorResponse
      errln s!"leanux pg: {(pgCStr body 1).1}"
      return 1
    | _ => pure ()               -- S/K/N 等忽略
  -- Simple Query 'Q'
  let q := ⟨#[81]⟩ ++ pgPut32 (sql.length + 5) ++ sql.toUTF8 ++ ⟨#[0]⟩
  let _ ← stream.sendAll q
  let mut exitCode : UInt32 := 0
  let mut done := false
  while !done do
    let (ty, body) ← pgReadMsg conn
    match ty with
    | 68 =>  -- 'D' DataRow
      let ncols := (body.get! 0).toNat * 256 + (body.get! 1).toNat
      let mut i := 2
      let mut cells : List String := []
      for _ in [:ncols] do
        let len := pgGet32 body i
        i := i + 4
        if len == 4294967295 then
          cells := cells ++ ["NULL"]
        else
          cells := cells ++ [String.fromUTF8! (body.extract i (i + len))]
          i := i + len
      IO.println (String.intercalate "\t" cells)
    | 67 =>  -- 'C' CommandComplete
      IO.println (pgCStr body 0).1
    | 69 =>  -- 'E' ErrorResponse：欄位 S/V/C/M...
      let mut i := 0
      let mut msg := ""
      while i < body.size && body.get! i != 0 do
        let field := body.get! i
        let (val, next) := pgCStr body (i + 1)
        if field == 77 then msg := val  -- 'M'
        i := next
      errln s!"leanux pg: {msg}"
      exitCode := 1
    | 90 => done := true
    | _ => pure ()
  -- Terminate 'X'
  let _ ← stream.sendAll (⟨#[88]⟩ ++ pgPut32 4)
  stream.close
  return exitCode


def main (args : List String) : IO UInt32 := do
  match args with
  | [] => IO.println usage; return 0
  | "--help" :: _ => IO.println usage; return 0
  | "-h" :: _ => IO.println usage; return 0
  | "cat" :: rest => cmdCat rest
  | "wc" :: rest => cmdWc rest
  | "head" :: rest => cmdHeadTail true rest
  | "tail" :: rest => cmdHeadTail false rest
  | "ls" :: rest => cmdLs rest
  | "ps" :: rest => cmdPs rest
  | "free" :: rest => cmdFree rest
  | "df" :: rest => cmdDf rest
  | "top" :: rest => Top.runTopArgs rest
  | "log" :: rest => run do
      match rest with
      | [] => Log.analyzeJournal; return 0
      | [a] => match a.toNat? with
        | some n => Log.analyzeJournal n; return 0
        | none => Log.analyzeFile a; return 0
      | _ => errln "leanux log: 只接受一個參數"; return 2
  | "grep" :: rest => cmdGrep rest
  | "sort" :: rest => cmdSort rest
  | "uniq" :: rest => cmdUniq rest
  | "du" :: rest => cmdDu rest
  | "find" :: rest => cmdFind rest
  | "xargs" :: rest => cmdXargs rest
  | "tee" :: rest => cmdTee rest
  | "cut" :: rest => cmdCut rest
  | "tr" :: rest => cmdTr rest
  | "paste" :: rest => cmdPaste rest
  | "seq" :: rest => cmdSeq rest
  | "yes" :: rest => cmdYes rest
  | "env" :: rest => cmdEnv false rest
  | "printenv" :: rest => cmdEnv true rest
  | "date" :: rest => cmdDate rest
  | "stat" :: rest => cmdStat rest
  | "file" :: rest => cmdFile rest
  | "md5sum" :: rest => cmdSum false rest
  | "sha256sum" :: rest => cmdSum true rest
  | "base64" :: rest => cmdBase64 rest
  | "hexdump" :: rest => cmdHexdump rest
  | "diff" :: rest => cmdDiff rest
  | "patch" :: rest => cmdPatch rest
  | "egrep" :: rest => cmdGrep ("-E" :: rest)
  | "sed" :: rest => cmdSed rest
  | "awk" :: rest => cmdAwk rest
  | "tar" :: rest => cmdTar rest
  | "gzip" :: rest => cmdGzip false rest
  | "gunzip" :: rest => cmdGzip true rest
  | "curl" :: rest => cmdCurl rest
  | "nc" :: rest => cmdNc rest
  | "ss" :: rest => cmdSs rest
  | "ip" :: rest => cmdIp rest
  | "systemctl" :: rest => cmdSystemctl rest
  | "journalctl" :: rest => cmdJournalctl rest
  | "watch" :: rest => cmdWatch rest
  | "crontab" :: rest => cmdCrontab rest
  | "strace" :: rest => cmdStrace rest
  | "bpf" :: rest => cmdBpf rest
  | "perf" :: rest => cmdPerf rest
  | "fuse" :: rest => cmdFuse rest
  | "dhcpd" :: rest => cmdDhcpd rest
  | "dnsd" :: rest => cmdDnsd rest
  | "mqttd" :: rest => cmdMqttd rest
  | "sqlite" :: rest => cmdSqlite rest
  | "pg" :: rest => cmdPg rest
  | cmd :: _ =>
    errln s!"leanux: 未知子命令 {cmd}\n{usage}"
    return 2
