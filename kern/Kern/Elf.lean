/-! # Kern.Elf — ELF64 解析 + DWARF 子集（leanux v1.3）

純 Lean 解析（little-endian ELF64 為主；ELF32/大端明確回錯誤）：
header、program headers、section headers、symbol table（.symtab/.dynsym）、
dynamic entries（DT_NEEDED 等）、PT_INTERP、字串表。

DWARF 子集（誠實範圍）：
- `.debug_line`：DWARF32、version 2–4 的 line program header
  （include dirs / file entries）+ 狀態機執行（standard/extended/
  special opcodes）產出 (address, file, line, column) rows。
- `.debug_abbrev`：abbrev 表解析（code/tag/hasChildren/attr-form 對）。
- `.debug_info`：只解析 compilation unit header 骨架，不走 DIE 樹。
- 不支援：DWARF64、version 5 line header（目錄/檔案表格式不同）、
  .debug_line_str/.debug_str 間接字串、split DWARF、type units。
-/

namespace Kern

/-- 小端讀取輔助：越界回 0（呼叫端先做長度檢查）。 -/
def rd8 (b : ByteArray) (off : Nat) : Nat :=
  match b[off]? with
  | some v => v.toNat
  | none => 0

def rd16 (b : ByteArray) (off : Nat) : Nat :=
  rd8 b off + rd8 b (off + 1) * 256

def rd32 (b : ByteArray) (off : Nat) : Nat :=
  rd16 b off + rd16 b (off + 2) * 65536

def rd64 (b : ByteArray) (off : Nat) : Nat :=
  rd32 b off + rd32 b (off + 4) * 4294967296

/-- 從字串表 offset 讀 null 結尾字串。 -/
def cstrAt (b : ByteArray) (off : Nat) : String := Id.run do
  let mut s := ""
  let mut i := off
  while i < b.size && rd8 b i != 0 do
    s := s.push (Char.ofNat (rd8 b i))
    i := i + 1
  return s

structure ElfHeader where
  elfClass : Nat      -- 2 = ELF64
  dataEnc : Nat       -- 1 = little endian
  osabi : Nat
  elfType : Nat       -- 1 REL, 2 EXEC, 3 DYN, 4 CORE
  machine : Nat       -- 62 = x86_64, 183 = AArch64, 243 = RISC-V
  entry : Nat
  phoff : Nat
  shoff : Nat
  flags : Nat
  ehsize : Nat
  phentsize : Nat
  phnum : Nat
  shentsize : Nat
  shnum : Nat
  shstrndx : Nat
deriving Repr, Inhabited

structure Phdr where
  pType : Nat         -- 1 LOAD, 2 DYNAMIC, 3 INTERP, 6 PHDR, 7 TLS, 0x6474e550 GNU_EH_FRAME…
  flags : Nat         -- R=4 W=2 X=1
  offset : Nat
  vaddr : Nat
  paddr : Nat
  filesz : Nat
  memsz : Nat
  align : Nat
deriving Repr, Inhabited

structure Shdr where
  nameOff : Nat
  name : String := ""
  shType : Nat        -- 1 PROGBITS, 2 SYMTAB, 3 STRTAB, 6 DYNAMIC, 11 DYNSYM…
  flags : Nat
  addr : Nat
  offset : Nat
  size : Nat
  link : Nat
  info : Nat
  addralign : Nat
  entsize : Nat
deriving Repr, Inhabited

structure Symbol where
  name : String
  info : Nat          -- bind = info >>> 4, type = info &&& 0xf
  other : Nat
  shndx : Nat
  value : Nat
  size : Nat
deriving Repr, Inhabited

namespace Symbol
def bind (s : Symbol) : Nat := s.info / 16
def symType (s : Symbol) : Nat := s.info % 16
end Symbol

structure DynEntry where
  tag : Int           -- 1 NEEDED, 14 SONAME, 15 RPATH, 29 RUNPATH…
  val : Nat
  str : String := ""  -- tag 為字串型時解析後填入
deriving Repr, Inhabited

structure ElfFile where
  header : ElfHeader
  phdrs : Array Phdr
  shdrs : Array Shdr
  data : ByteArray
deriving Inhabited

namespace ElfFile

def typeName (e : ElfFile) : String :=
  match e.header.elfType with
  | 1 => "REL" | 2 => "EXEC" | 3 => "DYN" | 4 => "CORE"
  | n => s!"TYPE({n})"

def machineName (e : ElfFile) : String :=
  match e.header.machine with
  | 62 => "x86_64" | 183 => "AArch64" | 243 => "RISC-V" | 40 => "ARM"
  | n => s!"MACHINE({n})"

/-- PIE（DYN 且有 PT_INTERP）或 shared object。 -/
def isPie (e : ElfFile) : Bool :=
  e.header.elfType == 3 && e.phdrs.any (·.pType == 3)

def sectionByName (e : ElfFile) (name : String) : Option Shdr :=
  e.shdrs.find? (·.name == name)

def sectionData (e : ElfFile) (s : Shdr) : ByteArray :=
  e.data.extract s.offset (s.offset + s.size)

/-- 解析某 symbol table section（link 指向其字串表）。 -/
def symbolsIn (e : ElfFile) (secName : String) : Array Symbol := Id.run do
  match e.sectionByName secName with
  | none => return #[]
  | some sec =>
    if sec.entsize == 0 then return #[]
    let strSec := e.shdrs[sec.link]?
    let count := sec.size / sec.entsize
    let mut out : Array Symbol := #[]
    for i in [0:count] do
      let off := sec.offset + i * sec.entsize
      let nameOff := rd32 e.data off
      let name := match strSec with
        | some ss => cstrAt e.data (ss.offset + nameOff)
        | none => ""
      out := out.push {
        name := name, info := rd8 e.data (off + 4), other := rd8 e.data (off + 5),
        shndx := rd16 e.data (off + 6), value := rd64 e.data (off + 8),
        size := rd64 e.data (off + 16) }
    return out

def dynSymbols (e : ElfFile) : Array Symbol := e.symbolsIn ".dynsym"
def symbols (e : ElfFile) : Array Symbol := e.symbolsIn ".symtab"

/-- PT_DYNAMIC entries；字串型 tag（NEEDED/SONAME/RPATH/RUNPATH）
    以 DT_STRTAB 虛擬位址換算檔案 offset 解析。 -/
def dynamic (e : ElfFile) : Array DynEntry := Id.run do
  match e.phdrs.find? (·.pType == 2) with
  | none => return #[]
  | some dyn =>
    let count := dyn.filesz / 16
    let mut raw : Array (Int × Nat) := #[]
    for i in [0:count] do
      let off := dyn.offset + i * 16
      let tagU := rd64 e.data off
      let tag : Int := if tagU >= 9223372036854775808
        then (tagU : Int) - 18446744073709551616 else (tagU : Int)
      raw := raw.push (tag, rd64 e.data (off + 8))
    -- DT_STRTAB (5) 虛擬位址 → 檔案 offset（經 PT_LOAD 換算）
    let strtabOff : Option Nat := do
      let (_, vaddr) ← raw.find? (·.1 == 5)
      let seg ← e.phdrs.find? fun p =>
        p.pType == 1 && vaddr >= p.vaddr && vaddr < p.vaddr + p.filesz
      return seg.offset + (vaddr - seg.vaddr)
    return raw.map fun (tag, val) =>
      let str := if [1, 14, 15, 29].contains tag then
          match strtabOff with
          | some o => cstrAt e.data (o + val)
          | none => ""
        else ""
      { tag := tag, val := val, str := str }

def neededLibs (e : ElfFile) : Array String :=
  (e.dynamic.filter (·.tag == 1)).map (·.str)

def interpreter (e : ElfFile) : Option String :=
  match e.phdrs.find? (·.pType == 3) with
  | some p => some (cstrAt e.data p.offset)
  | none => none

end ElfFile

/-- 解析 ELF64 little-endian。錯誤以 Except 回報，不 panic。 -/
def parseElf (data : ByteArray) : Except String ElfFile := do
  if data.size < 64 then throw "檔案太小，不是 ELF"
  unless rd8 data 0 == 0x7f && rd8 data 1 == 0x45 && rd8 data 2 == 0x4c
      && rd8 data 3 == 0x46 do
    throw "bad magic，不是 ELF"
  let elfClass := rd8 data 4
  unless elfClass == 2 do throw s!"只支援 ELF64（class={elfClass}）"
  let dataEnc := rd8 data 5
  unless dataEnc == 1 do throw s!"只支援 little-endian（data={dataEnc}）"
  let header : ElfHeader := {
    elfClass, dataEnc, osabi := rd8 data 7,
    elfType := rd16 data 16, machine := rd16 data 18,
    entry := rd64 data 24, phoff := rd64 data 32, shoff := rd64 data 40,
    flags := rd32 data 48, ehsize := rd16 data 52,
    phentsize := rd16 data 54, phnum := rd16 data 56,
    shentsize := rd16 data 58, shnum := rd16 data 60,
    shstrndx := rd16 data 62 }
  let phdrs : Array Phdr := Id.run do
    let mut out : Array Phdr := #[]
    for i in [0:header.phnum] do
      let off := header.phoff + i * header.phentsize
      out := out.push {
        pType := rd32 data off, flags := rd32 data (off + 4),
        offset := rd64 data (off + 8), vaddr := rd64 data (off + 16),
        paddr := rd64 data (off + 24), filesz := rd64 data (off + 32),
        memsz := rd64 data (off + 40), align := rd64 data (off + 48) }
    return out
  let rawShdrs : Array Shdr := Id.run do
    let mut out : Array Shdr := #[]
    for i in [0:header.shnum] do
      let off := header.shoff + i * header.shentsize
      out := out.push {
        nameOff := rd32 data off, shType := rd32 data (off + 4),
        flags := rd64 data (off + 8), addr := rd64 data (off + 16),
        offset := rd64 data (off + 24), size := rd64 data (off + 32),
        link := rd32 data (off + 40), info := rd32 data (off + 44),
        addralign := rd64 data (off + 48), entsize := rd64 data (off + 56) }
    return out
  let shdrs : Array Shdr := match rawShdrs[header.shstrndx]? with
    | some strSec => rawShdrs.map fun s =>
        { s with name := cstrAt data (strSec.offset + s.nameOff) }
    | none => rawShdrs
  return { header := header, phdrs := phdrs, shdrs := shdrs, data := data }

def readElfFile (path : String) : IO (Except String ElfFile) := do
  let data ← IO.FS.readBinFile path
  return parseElf data

/-! ## DWARF 子集 -/

/-- ULEB128：回 (值, 下一個 offset)。 -/
def uleb (b : ByteArray) (off : Nat) : Nat × Nat := Id.run do
  let mut result := 0
  let mut shift := 0
  let mut i := off
  while i < b.size do
    let byte := rd8 b i
    result := result + (byte % 128) * (2 ^ shift)
    i := i + 1
    if byte < 128 then break
    shift := shift + 7
  return (result, i)

/-- SLEB128：回 (值, 下一個 offset)。 -/
def sleb (b : ByteArray) (off : Nat) : Int × Nat := Id.run do
  let mut result : Int := 0
  let mut shift := 0
  let mut i := off
  let mut last := 0
  while i < b.size do
    let byte := rd8 b i
    last := byte
    result := result + ((byte % 128 : Nat) : Int) * (2 ^ shift)
    i := i + 1
    shift := shift + 7
    if byte < 128 then break
  if last % 128 >= 64 then result := result - (2 ^ shift)
  return (result, i)

structure LineRow where
  address : Nat
  file : String
  line : Nat
  column : Nat
deriving Repr, Inhabited

structure LineProgram where
  version : Nat
  dirs : Array String
  files : Array String   -- 完整路徑（dir + "/" + name，index 0 保留空）
  rows : Array LineRow
deriving Repr, Inhabited

/-- 解析 .debug_line 第一個 unit（DWARF32, v2–v4）並執行 line program。
    v5/DWARF64 回錯誤（誠實範圍）。 -/
def parseDebugLine (b : ByteArray) : Except String LineProgram := do
  if b.size < 10 then throw ".debug_line 太小"
  let unitLen := rd32 b 0
  if unitLen == 0xffffffff then throw "DWARF64 不支援"
  let version := rd16 b 4
  unless version >= 2 && version <= 4 do
    throw s!"只支援 .debug_line v2–v4（version={version}）"
  let headerLen := rd32 b 6
  let progStart := 10 + headerLen
  let unitEnd := min b.size (4 + unitLen)
  let minInstLen := rd8 b 10
  -- v4 有 maximum_operations_per_instruction（offset 11），v2/v3 無
  let (maxOps, p0) := if version >= 4 then (max 1 (rd8 b 11), 12) else (1, 11)
  let _ := maxOps
  let defaultIsStmt := rd8 b p0
  let _ := defaultIsStmt
  let lineBaseByte := rd8 b (p0 + 1)
  let lineBase : Int := if lineBaseByte >= 128
    then (lineBaseByte : Int) - 256 else (lineBaseByte : Int)
  let lineRange := rd8 b (p0 + 2)
  let opcodeBase := rd8 b (p0 + 3)
  let mut p := p0 + 4 + (opcodeBase - 1)  -- standard_opcode_lengths
  -- include directories：null 結尾字串列，空字串結束
  let mut dirs : Array String := #[""]
  while p < progStart && rd8 b p != 0 do
    let d := cstrAt b p
    dirs := dirs.push d
    p := p + d.length + 1
  p := p + 1
  -- file entries：name, dirIdx uleb, mtime uleb, size uleb；空名結束
  let mut files : Array String := #[""]
  while p < progStart && rd8 b p != 0 do
    let name := cstrAt b p
    p := p + name.length + 1
    let (dirIdx, p1) := uleb b p; p := p1
    let (_, p2) := uleb b p; p := p2
    let (_, p3) := uleb b p; p := p3
    let dir := dirs[dirIdx]?.getD ""
    files := files.push (if dir.isEmpty then name else dir ++ "/" ++ name)
  -- 執行 line program 狀態機
  let mut rows : Array LineRow := #[]
  let mut address := 0
  let mut fileIdx := 1
  let mut line : Int := 1
  let mut column := 0
  let mut pc := progStart
  let emit := fun (rows : Array LineRow) (address fileIdx : Nat)
      (line : Int) (column : Nat) =>
    rows.push { address := address, file := files[fileIdx]?.getD "?", line := line.toNat, column := column }
  while pc < unitEnd do
    let op := rd8 b pc
    pc := pc + 1
    if op == 0 then
      -- extended opcode：length uleb, sub-opcode, operands
      let (len, p1) := uleb b pc
      let sub := rd8 b p1
      if sub == 1 then        -- DW_LNE_end_sequence
        rows := emit rows address fileIdx line column
        address := 0; fileIdx := 1; line := 1; column := 0
      else if sub == 2 then   -- DW_LNE_set_address
        address := rd64 b (p1 + 1)
      -- DW_LNE_define_file(3) 等其餘忽略
      pc := p1 + len
    else if op < opcodeBase then
      match op with
      | 1 => rows := emit rows address fileIdx line column  -- copy
      | 2 => let (v, p1) := uleb b pc; pc := p1; address := address + v * minInstLen
      | 3 => let (v, p1) := sleb b pc; pc := p1; line := line + v
      | 4 => let (v, p1) := uleb b pc; pc := p1; fileIdx := v
      | 5 => let (v, p1) := uleb b pc; pc := p1; column := v
      | 8 =>  -- const_add_pc
        let adj := 255 - opcodeBase
        address := address + (adj / lineRange) * minInstLen
      | 9 => address := address + rd16 b pc; pc := pc + 2  -- fixed_advance_pc
      | _ => pure ()  -- negate_stmt/set_basic_block/prologue/epilogue/set_isa…
        -- set_isa(12) 有一個 uleb operand
        if op == 12 then
          let (_, p1) := uleb b pc; pc := p1
    else
      -- special opcode
      let adj := op - opcodeBase
      address := address + (adj / lineRange) * minInstLen
      line := line + lineBase + ((adj % lineRange : Nat) : Int)
      rows := emit rows address fileIdx line column
  return { version := version, dirs := dirs, files := files, rows := rows }

structure Abbrev where
  code : Nat
  tag : Nat
  hasChildren : Bool
  attrs : Array (Nat × Nat)   -- (attribute, form)
deriving Repr, Inhabited

/-- 解析 .debug_abbrev 全表（code=0 為表結束，可有多表串接）。 -/
def parseDebugAbbrev (b : ByteArray) : Array Abbrev := Id.run do
  let mut out : Array Abbrev := #[]
  let mut p := 0
  while p < b.size do
    let (code, p1) := uleb b p; p := p1
    if code == 0 then continue
    let (tag, p2) := uleb b p; p := p2
    let hasChildren := rd8 b p != 0; p := p + 1
    let mut attrs : Array (Nat × Nat) := #[]
    let mut done := false
    while !done && p < b.size do
      let (attr, pa) := uleb b p; p := pa
      let (form, pf) := uleb b p; p := pf
      if attr == 0 && form == 0 then done := true
      else attrs := attrs.push (attr, form)
    out := out.push { code := code, tag := tag, hasChildren := hasChildren, attrs := attrs }
  return out

structure InfoHeader where
  unitLength : Nat
  version : Nat
  abbrevOffset : Nat
  addressSize : Nat
deriving Repr, Inhabited

/-- .debug_info 第一個 CU header 骨架（不走 DIE 樹）。 -/
def parseDebugInfoHeader (b : ByteArray) : Except String InfoHeader := do
  if b.size < 11 then throw ".debug_info 太小"
  let unitLength := rd32 b 0
  if unitLength == 0xffffffff then throw "DWARF64 不支援"
  return { unitLength := unitLength, version := rd16 b 4, abbrevOffset := rd32 b 6, addressSize := rd8 b 10 }

/-! ## 定理（樣本/結構） -/

theorem rd16_sample : rd16 ⟨#[0x34, 0x12]⟩ 0 = 0x1234 := by native_decide
theorem rd32_sample : rd32 ⟨#[0x78, 0x56, 0x34, 0x12]⟩ 0 = 0x12345678 := by
  native_decide
theorem uleb_sample : uleb ⟨#[0xe5, 0x8e, 0x26]⟩ 0 = (624485, 3) := by native_decide
theorem sleb_sample : sleb ⟨#[0xc0, 0xbb, 0x78]⟩ 0 = (-123456, 3) := by native_decide
theorem parseElf_bad_magic :
    (parseElf (ByteArray.mk (Array.replicate 64 0))).isOk = false := by
  native_decide
theorem symbol_bind_type :
    (Symbol.bind ⟨"f", 0x12, 0, 1, 0, 0⟩, Symbol.symType ⟨"f", 0x12, 0, 1, 0, 0⟩)
      = (1, 2) := by native_decide

end Kern
