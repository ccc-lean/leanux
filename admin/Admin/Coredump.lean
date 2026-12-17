import Kern.Elf

/-!
# Admin.Coredump — ELF core 解析 + coredumpctl 輸出（leanux v1.6）

解析 PT_NOTE 段：NT_PRSTATUS（pid/訊號/x86_64 暫存器）、NT_PRPSINFO
（fname/psargs）、NT_FILE（映射檔）、NT_AUXV。backtrace 子集：從 rsp
掃描 stack 記憶體，收集落在可執行 PT_LOAD 內的位址，以符號表最近
符號命名——啟發式（無 frame pointer unwind/DWARF CFI），可能含
非 return address 的殘值，誠實標示。

VM 實測：core size limit 為 0 且無法提高（ulimit Operation not
permitted），無法產生真 core；測試以合成 core（手組 ELF+notes+stack）
驗證解析。coredumpctl 亦未安裝，輸出解析以合成樣本驗證。
-/

namespace Admin

open Kern

structure Note where
  name : String
  noteType : Nat
  desc : ByteArray
deriving Inhabited

/-- 解析 PT_NOTE 段內容（namesz/descsz/type + name/desc 各 4-byte 對齊）。 -/
partial def parseNotes (data : ByteArray) : List Note := Id.run do
  let mut notes : List Note := []
  let mut pos := 0
  while pos + 12 <= data.size do
    let namesz := rd32 data pos
    let descsz := rd32 data (pos + 4)
    let ntype := rd32 data (pos + 8)
    let nameOff := pos + 12
    let descOff := nameOff + ((namesz + 3) / 4) * 4
    if descOff + descsz > data.size then break
    let name := cstrAt data nameOff
    notes := notes ++ [{ name, noteType := ntype,
                         desc := data.extract descOff (descOff + descsz) }]
    pos := descOff + ((descsz + 3) / 4) * 4
  return notes

structure PrStatus where
  cursig : Nat
  pid : Nat
  ppid : Nat
  pgrp : Nat
  sid : Nat
  regs : Array Nat    -- x86_64 user_regs_struct 順序 27 個
deriving Repr, Inhabited

/-- x86_64 暫存器名（user_regs_struct 順序）。 -/
def regNames : List String :=
  ["r15","r14","r13","r12","rbp","rbx","r11","r10","r9","r8","rax","rcx",
   "rdx","rsi","rdi","orig_rax","rip","cs","eflags","rsp","ss","fs_base",
   "gs_base","ds","es","fs","gs"]

namespace PrStatus
def reg (p : PrStatus) (name : String) : Nat :=
  match regNames.zipIdx.find? (·.1 == name) with
  | some (_, i) => p.regs[i]?.getD 0
  | none => 0
def rip (p : PrStatus) : Nat := p.reg "rip"
def rsp (p : PrStatus) : Nat := p.reg "rsp"
def rbp (p : PrStatus) : Nat := p.reg "rbp"
end PrStatus

/-- NT_PRSTATUS（x86_64 elf_prstatus，336 bytes；regs 在 offset 112）。 -/
def parsePrStatus (desc : ByteArray) : Option PrStatus :=
  if desc.size < 112 + 27 * 8 then none
  else some {
    cursig := rd16 desc 12,
    pid := rd32 desc 32, ppid := rd32 desc 36,
    pgrp := rd32 desc 40, sid := rd32 desc 44,
    regs := (Array.range 27).map fun i => rd64 desc (112 + i * 8) }

structure PrPsInfo where
  state : Nat
  sname : String
  uid : Nat
  gid : Nat
  pid : Nat
  ppid : Nat
  fname : String
  psargs : String
deriving Repr, Inhabited

/-- NT_PRPSINFO（elf_prpsinfo 136 bytes；fname@40[16]、psargs@56[80]）。 -/
def parsePrPsInfo (desc : ByteArray) : Option PrPsInfo :=
  if desc.size < 136 then none
  else some {
    state := rd8 desc 0,
    sname := String.ofList [Char.ofNat (rd8 desc 1)],
    uid := rd32 desc 16, gid := rd32 desc 20,
    pid := rd32 desc 24, ppid := rd32 desc 28,
    fname := cstrAt desc 40, psargs := cstrAt desc 56 }

structure FileMapping where
  startAddr : Nat
  endAddr : Nat
  fileOfs : Nat    -- 以 page 為單位
  path : String
deriving Repr, Inhabited

/-- NT_FILE：count、page_size、(start,end,ofs)×count、接著 count 個檔名字串。 -/
def parseNtFile (desc : ByteArray) : List FileMapping := Id.run do
  if desc.size < 16 then return []
  let count := rd64 desc 0
  let mut entries : List (Nat × Nat × Nat) := []
  for i in List.range count do
    let off := 16 + i * 24
    if off + 24 <= desc.size then
      entries := entries ++ [(rd64 desc off, rd64 desc (off + 8), rd64 desc (off + 16))]
  let mut names : List String := []
  let mut pos := 16 + count * 24
  for _ in List.range count do
    let name := cstrAt desc pos
    names := names ++ [name]
    pos := pos + name.length + 1
  return entries.zip names |>.map fun ((s, e, o), p) =>
    { startAddr := s, endAddr := e, fileOfs := o, path := p }

/-- NT_AUXV：(type, value) 對，AT_NULL(0) 結束。 -/
def parseAuxv (desc : ByteArray) : List (Nat × Nat) := Id.run do
  let mut out : List (Nat × Nat) := []
  let mut pos := 0
  while pos + 16 <= desc.size do
    let t := rd64 desc pos
    let v := rd64 desc (pos + 8)
    if t == 0 then break
    out := out ++ [(t, v)]
    pos := pos + 16
  return out

structure CoreDump where
  elf : ElfFile
  notes : List Note
  threads : List PrStatus      -- 每個 NT_PRSTATUS 一個 thread
  psinfo : Option PrPsInfo
  files : List FileMapping
  auxv : List (Nat × Nat)
deriving Inhabited

/-- 解析 ELF core（ET_CORE）。 -/
def parseCore (data : ByteArray) : Except String CoreDump := do
  let elf ← parseElf data
  if elf.header.elfType != 4 then
    throw s!"不是 core 檔（e_type={elf.header.elfType}，應為 4 ET_CORE）"
  let mut notes : List Note := []
  for p in elf.phdrs do
    if p.pType == 4 then   -- PT_NOTE
      notes := notes ++ parseNotes (data.extract p.offset (p.offset + p.filesz))
  let threads := notes.filter (·.noteType == 1)
    |>.filterMap (fun n => parsePrStatus n.desc)
  let psinfo := (notes.find? (·.noteType == 3)).bind (fun n => parsePrPsInfo n.desc)
  let files := match notes.find? (·.noteType == 0x46494c45) with
    | some n => parseNtFile n.desc | none => []
  let auxv := match notes.find? (·.noteType == 6) with
    | some n => parseAuxv n.desc | none => []
  return { elf, notes, threads, psinfo, files, auxv }

namespace CoreDump
/-- 虛擬位址 → core 檔 offset（經 PT_LOAD）。 -/
def vaddrToOffset (c : CoreDump) (vaddr : Nat) : Option Nat :=
  match c.elf.phdrs.find? fun p =>
      p.pType == 1 && vaddr >= p.vaddr && vaddr < p.vaddr + p.filesz with
  | some p => some (p.offset + (vaddr - p.vaddr))
  | none => none

/-- 位址是否落在可執行 PT_LOAD（flags X=1）內。 -/
def isExecutableAddr (c : CoreDump) (vaddr : Nat) : Bool :=
  c.elf.phdrs.any fun p =>
    p.pType == 1 && p.flags % 2 == 1 &&
    vaddr >= p.vaddr && vaddr < p.vaddr + p.memsz

end CoreDump

/-- 以符號表命名位址：找 value ≤ addr 的最近函數符號（type 2 FUNC 或任意非空名）。 -/
def symbolize (syms : Array Symbol) (addr : Nat) : String :=
  let cands := syms.filter fun s => !s.name.isEmpty && s.value <= addr && s.value != 0
  match cands.foldl (fun best s =>
      match best with
      | none => some s
      | some b => if s.value > b.value then some s else some b) none with
  | some s => s!"{s.name}+0x{String.ofList (Nat.toDigits 16 (addr - s.value))}"
  | none => s!"0x{String.ofList (Nat.toDigits 16 addr)}"

/-- backtrace 子集：rip + stack 掃描（rsp 起掃 maxScan 個 qword，
    收集可執行位址）。啟發式，可能含殘值；frame pointer 鏈優先：
    若 rbp 鏈可走（[rbp]=舊 rbp、[rbp+8]=return addr）先用它。 -/
def backtrace (c : CoreDump) (t : PrStatus) (syms : Array Symbol := #[])
    (maxScan : Nat := 512) : List (Nat × String) := Id.run do
  let mut frames : List Nat := [t.rip]
  -- frame pointer 鏈
  let mut rbp := t.rbp
  let mut guard := 0
  while rbp != 0 && guard < 64 do
    guard := guard + 1
    match c.vaddrToOffset rbp with
    | none => break
    | some off =>
      let ret := rd64 c.elf.data (off + 8)
      let next := rd64 c.elf.data off
      if ret == 0 || !c.isExecutableAddr ret then break
      frames := frames ++ [ret]
      if next <= rbp then break
      rbp := next
  if frames.length == 1 then
    -- 無 frame chain：stack 掃描
    match c.vaddrToOffset t.rsp with
    | none => pure ()
    | some off =>
      for i in List.range maxScan do
        let v := rd64 c.elf.data (off + i * 8)
        if v != 0 && c.isExecutableAddr v && !frames.contains v then
          frames := frames ++ [v]
  return frames.map fun a => (a, symbolize syms a)

/-! ## coredumpctl 輸出解析 -/

structure CoredumpEntry where
  pid : Nat
  uid : Nat
  gid : Nat
  signal : Nat
  exe : String
  timestamp : String := ""
deriving Repr, Inhabited

private def trimC (s : String) : String :=
  String.ofList (s.toList.dropWhile Char.isWhitespace
    |>.reverse.dropWhile Char.isWhitespace |>.reverse)

/-- 解析 `coredumpctl info` 的 key: value 區塊。 -/
def parseCoredumpctlInfo (out : String) : CoredumpEntry := Id.run do
  let mut e : CoredumpEntry := { pid := 0, uid := 0, gid := 0, signal := 0, exe := "" }
  for line in out.splitOn "\n" do
    match line.splitOn ":" with
    | key :: rest =>
      let k := trimC key
      let v := trimC (":".intercalate rest)
      match k with
      | "PID" => e := { e with pid := v.toNat?.getD 0 }
      | "UID" => e := { e with uid := (v.splitOn " ").head?.bind String.toNat? |>.getD 0 }
      | "GID" => e := { e with gid := (v.splitOn " ").head?.bind String.toNat? |>.getD 0 }
      | "Signal" => e := { e with signal := (v.splitOn " ").head?.bind String.toNat? |>.getD 0 }
      | "Executable" => e := { e with exe := v }
      | "Timestamp" => e := { e with timestamp := v }
      | _ => pure ()
    | [] => pure ()
  return e

/-- 解析 `coredumpctl list --no-legend` 行：
    `Mon 2026-12-17 20:00:00 CST  1234 1000 1000 SIGABRT present /usr/bin/foo`
    取 PID/UID/GID/Signal 名/Executable（signal 名轉號碼子集）。 -/
def parseCoredumpctlList (out : String) : List CoredumpEntry :=
  let sigNum : String → Nat
    | "SIGABRT" => 6 | "SIGSEGV" => 11 | "SIGBUS" => 7 | "SIGILL" => 4
    | "SIGFPE" => 8 | "SIGKILL" => 9 | "SIGTERM" => 15 | _ => 0
  (out.splitOn "\n").filterMap fun line =>
    let ws := (line.splitOn " ").filter (fun w => !w.isEmpty)
    -- 找 SIG* 欄位，其前三欄為 pid uid gid，其後跳過 present/missing 取 exe
    match ws.zipIdx.find? (fun (w, _) => w.startsWith "SIG") with
    | some (sig, i) =>
      if i >= 3 then
        let exe := (ws.drop (i + 1)).filter (fun w => w != "present" && w != "missing")
          |>.head?.getD ""
        some { pid := (ws[i - 3]?.bind String.toNat?).getD 0,
               uid := (ws[i - 2]?.bind String.toNat?).getD 0,
               gid := (ws[i - 1]?.bind String.toNat?).getD 0,
               signal := sigNum sig, exe }
      else none
    | none => none

theorem regNames_length : regNames.length = 27 := by native_decide
theorem parseNotes_empty : parseNotes ByteArray.empty = [] := by native_decide

end Admin
