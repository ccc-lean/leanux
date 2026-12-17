/-! # Kern.BpfLoad — eBPF 載入子集（leanux v1.7）

純 Lean eBPF bytecode 組裝器 + 直接 `bpf(2)` syscall 薄 shim
（`kern/c/leanux_bpf_shim.c`，不依賴 libbpf）：

- 指令編碼：struct bpf_insn 8 bytes（code, dst:4|src:4, off i16 LE, imm i32 LE）
- 組裝助手：mov/alu（imm+reg）、ldimm64、load map fd、call helper、
  條件跳躍、ldx/stx/st 記憶體存取、exit
- Map API：create / lookup / update / delete / getNextKey
- Prog API：load（附 verifier log）/ testRun（socket_filter、xdp）

```lean
import Kern.BpfLoad
open Kern.BpfLoad
-- XDP pass 程式：r0 = 2 (XDP_PASS); exit
let prog := assemble [movImm 0 2, exitInsn]
let r ← Prog.load .xdp prog "GPL" "leanux_xdp_pass"
```

誠實標示（2026-12-17 VM 實測）：`bpf()` syscall 回 EPERM——
VM 無 CAP_BPF 有效集、kernel.unprivileged_bpf_disabled=2、
sandbox seccomp 亦可能擋。組裝器與編碼定理可完整驗證；
實際載入需實機（步驟見 kern/README-bpf.md），API 在被擋時
回 `Except.error` 含 errno 與 verifier log，不假裝成功。
-/

namespace Kern.BpfLoad

/-! ## 指令編碼（純函數） -/

/-- 一條 eBPF 指令（struct bpf_insn 的欄位版）。 -/
structure Insn where
  code : UInt8
  dst : UInt8 := 0    -- 0..10（r0..r10，r10 為 frame pointer 唯讀）
  src : UInt8 := 0
  off : Int := 0      -- i16 跳躍/記憶體位移
  imm : Int := 0      -- i32 立即值
deriving Repr, DecidableEq, Inhabited

/-- 編碼為 8 bytes little-endian。 -/
def Insn.encode (i : Insn) : ByteArray :=
  let offU := (i.off % 65536).toNat
  let immU := (i.imm % 4294967296).toNat
  ⟨#[i.code,
     (i.dst % 16) ||| ((i.src % 16) <<< 4),
     (offU % 256).toUInt8, ((offU / 256) % 256).toUInt8,
     (immU % 256).toUInt8, ((immU / 256) % 256).toUInt8,
     ((immU / 65536) % 256).toUInt8, ((immU / 16777216) % 256).toUInt8]⟩

/-- 從 8 bytes 解碼（encode 的逆，off/imm 以有號還原）。 -/
def Insn.decode (b : ByteArray) : Option Insn :=
  if b.size < 8 then none
  else
    let u8 := fun i => (b.get! i).toNat
    let offU := u8 2 + u8 3 * 256
    let immU := u8 4 + u8 5 * 256 + u8 6 * 65536 + u8 7 * 16777216
    some { code := b.get! 0
           dst := (b.get! 1) &&& 0x0f
           src := (b.get! 1) >>> 4
           off := if offU >= 32768 then (offU : Int) - 65536 else offU
           imm := if immU >= 2147483648 then (immU : Int) - 4294967296
                  else immU }

/-- 組裝指令串為 bytecode。 -/
def assemble (insns : List Insn) : ByteArray :=
  insns.foldl (fun acc i => acc ++ i.encode) ByteArray.empty

/-! ### opcode 常數（linux/bpf_common.h + bpf.h） -/

/-- BPF_EXIT -/
def exitInsn : Insn := { code := 0x95 }
/-- BPF_JA off -/
def ja (off : Int) : Insn := { code := 0x05, off }
/-- r[dst] = imm（64-bit，BPF_MOV|BPF_K|BPF_ALU64） -/
def movImm (dst : UInt8) (imm : Int) : Insn := { code := 0xb7, dst, imm }
/-- r[dst] = r[src]（64-bit） -/
def movReg (dst src : UInt8) : Insn := { code := 0xbf, dst, src }
/-- r[dst] = imm（32-bit，零擴展） -/
def mov32Imm (dst : UInt8) (imm : Int) : Insn := { code := 0xb4, dst, imm }

/-- ALU64 立即值運算 opcode 表。 -/
inductive AluOp where
  | add | sub | mul | div | or | and | lsh | rsh | neg | mod | xor | arsh
deriving Repr, DecidableEq

def AluOp.codeImm : AluOp → UInt8
  | .add => 0x07 | .sub => 0x17 | .mul => 0x27 | .div => 0x37
  | .or => 0x47 | .and => 0x57 | .lsh => 0x67 | .rsh => 0x77
  | .neg => 0x87 | .mod => 0x97 | .xor => 0xa7 | .arsh => 0xc7

/-- r[dst] op= imm（64-bit） -/
def aluImm (op : AluOp) (dst : UInt8) (imm : Int) : Insn :=
  { code := op.codeImm, dst, imm }
/-- r[dst] op= r[src]（64-bit） -/
def aluReg (op : AluOp) (dst src : UInt8) : Insn :=
  { code := op.codeImm ||| 0x08, dst, src }

/-- ldimm64：r[dst] = imm64（兩條指令，srcReg=0 一般值、1=map fd）。 -/
def ldImm64 (dst : UInt8) (imm : UInt64) (srcReg : UInt8 := 0) : List Insn :=
  [{ code := 0x18, dst, src := srcReg,
     imm := (imm.toNat % 4294967296 : Int) },
   { code := 0x00, imm := ((imm.toNat / 4294967296) % 4294967296 : Int) }]

/-- r[dst] = map fd（BPF_PSEUDO_MAP_FD，verifier 換成 map 指標）。 -/
def loadMapFd (dst : UInt8) (mapFd : Int64) : List Insn :=
  ldImm64 dst mapFd.toUInt64 1

/-- call helper（imm = helper id，見 Helper）。 -/
def callHelper (id : Nat) : Insn := { code := 0x85, imm := id }

/-- 條件跳躍 opcode（imm 版；reg 版 = code ||| 0x08）。 -/
inductive JmpOp where
  | jeq | jgt | jge | jset | jne | jsgt | jsge | jlt | jle | jslt | jsle
deriving Repr, DecidableEq

def JmpOp.codeImm : JmpOp → UInt8
  | .jeq => 0x15 | .jgt => 0x25 | .jge => 0x35 | .jset => 0x45
  | .jne => 0x55 | .jsgt => 0x65 | .jsge => 0x75 | .jlt => 0xa5
  | .jle => 0xb5 | .jslt => 0xc5 | .jsle => 0xd5

/-- if r[dst] op imm goto +off -/
def jmpImm (op : JmpOp) (dst : UInt8) (imm off : Int) : Insn :=
  { code := op.codeImm, dst, off, imm }
/-- if r[dst] op r[src] goto +off -/
def jmpReg (op : JmpOp) (dst src : UInt8) (off : Int) : Insn :=
  { code := op.codeImm ||| 0x08, dst, src, off }

/-- 記憶體寬度。 -/
inductive MemSize where | b | h | w | dw
deriving Repr, DecidableEq

def MemSize.bits : MemSize → UInt8
  | .b => 0x10 | .h => 0x08 | .w => 0x00 | .dw => 0x18

/-- r[dst] = *(size *)(r[src] + off)（BPF_LDX|MEM） -/
def ldxMem (size : MemSize) (dst src : UInt8) (off : Int) : Insn :=
  { code := 0x61 ||| size.bits, dst, src, off }
/-- *(size *)(r[dst] + off) = r[src]（BPF_STX|MEM） -/
def stxMem (size : MemSize) (dst src : UInt8) (off : Int) : Insn :=
  { code := 0x63 ||| size.bits, dst, src, off }
/-- *(size *)(r[dst] + off) = imm（BPF_ST|MEM） -/
def stMem (size : MemSize) (dst : UInt8) (off imm : Int) : Insn :=
  { code := 0x62 ||| size.bits, dst, off, imm }

/-- 常用 helper id（enum bpf_func_id 子集）。 -/
inductive Helper where
  | mapLookupElem | mapUpdateElem | mapDeleteElem | ktimeGetNs
  | tracePrintk | getSmpProcessorId | getCurrentPidTgid | getCurrentUidGid
deriving Repr, DecidableEq

def Helper.id : Helper → Nat
  | .mapLookupElem => 1 | .mapUpdateElem => 2 | .mapDeleteElem => 3
  | .ktimeGetNs => 5 | .tracePrintk => 6 | .getSmpProcessorId => 8
  | .getCurrentPidTgid => 14 | .getCurrentUidGid => 15

/-! ### 範例程式（純組裝） -/

/-- 回傳常數的最小程式（socket_filter 回傳值 = 收下 byte 數上限）。 -/
def progReturnConst (n : Int) : List Insn := [movImm 0 n, exitInsn]
/-- XDP_PASS = 2 -/
def progXdpPass : List Insn := progReturnConst 2
/-- XDP_DROP = 1 -/
def progXdpDrop : List Insn := progReturnConst 1
/-- socket filter 全收（回 0xffff） -/
def progSocketAcceptAll : List Insn := progReturnConst 0xffff

/-- 計數程式骨架：map[0] += 1 後回傳 2（XDP_PASS）。
    r1=map, r2=&key（stack -4）, call map_lookup_elem；
    r0 非 null 時 *(u64*)r0 += 1。需先建 array map（key 4B/value 8B）。 -/
def progCountPackets (mapFd : Int64) : List Insn :=
  loadMapFd 1 mapFd ++
  [stMem .w 10 (-4) 0,                 -- key = 0 寫入 stack
   movReg 2 10, aluImm .add 2 (-4),    -- r2 = r10 - 4
   callHelper Helper.mapLookupElem.id,
   jmpImm .jeq 0 0 2,                  -- if r0 == NULL goto exit 段
   ldxMem .dw 1 0 0,                   -- r1 = *r0
   aluImm .add 1 1,
   stxMem .dw 0 1 0] ++                -- *r0 = r1
  progXdpPass

/-! ## 定理（編碼正確性樣本） -/

theorem encode_exit : exitInsn.encode = ⟨#[0x95, 0, 0, 0, 0, 0, 0, 0]⟩ := by
  native_decide
theorem encode_mov_imm :
    (movImm 0 2).encode = ⟨#[0xb7, 0x00, 0, 0, 2, 0, 0, 0]⟩ := by native_decide
theorem encode_dst_src :
    (movReg 3 1).encode.data[1]! = 0x13 := by native_decide
theorem encode_off_negative :
    (ja (-2)).encode = ⟨#[0x05, 0, 0xfe, 0xff, 0, 0, 0, 0]⟩ := by native_decide
theorem decode_encode_sample :
    Insn.decode (jmpImm .jne 1 (-1) 3).encode = some (jmpImm .jne 1 (-1) 3) := by
  native_decide
theorem assemble_size (l : List Insn) :
    (assemble l).size = l.length * 8 := by
  have aux : ∀ (l : List Insn) (acc : ByteArray),
      (l.foldl (fun a i => a ++ i.encode) acc).size =
        acc.size + l.length * 8 := by
    intro l
    induction l with
    | nil => intro acc; simp
    | cons i t ih =>
      intro acc
      simp only [List.foldl_cons, List.length_cons]
      rw [ih]
      have h8 : i.encode.size = 8 := rfl
      simp [ByteArray.size_append, h8]
      omega
  simpa [assemble] using aux l ByteArray.empty
theorem ldimm64_size : (assemble (ldImm64 1 0x1122334455667788)).size = 16 := by
  native_decide
theorem xdp_pass_bytes :
    assemble progXdpPass =
      ⟨#[0xb7, 0, 0, 0, 2, 0, 0, 0, 0x95, 0, 0, 0, 0, 0, 0, 0]⟩ := by
  native_decide

/-! ## 型別與 FFI -/

/-- enum bpf_prog_type 子集。 -/
inductive ProgType where
  | socketFilter | kprobe | schedCls | schedAct | tracepoint | xdp
  | perfEvent | cgroupSkb
deriving Repr, DecidableEq

def ProgType.code : ProgType → UInt32
  | .socketFilter => 1 | .kprobe => 2 | .schedCls => 3 | .schedAct => 4
  | .tracepoint => 5 | .xdp => 6 | .perfEvent => 7 | .cgroupSkb => 8

/-- enum bpf_map_type 子集。 -/
inductive MapType where
  | hash | array | progArray | perfEventArray | percpuHash | percpuArray
  | lruHash | lruPercpuHash
deriving Repr, DecidableEq

def MapType.code : MapType → UInt32
  | .hash => 1 | .array => 2 | .progArray => 3 | .perfEventArray => 4
  | .percpuHash => 5 | .percpuArray => 6 | .lruHash => 9
  | .lruPercpuHash => 10

@[extern "leanux_bpf_last_error"]
private opaque lastErrorFF : IO String
@[extern "leanux_bpf_map_create"]
private opaque mapCreateFF (t : UInt32) (ks vs maxE : UInt32)
    (name : @& String) : IO Int64
@[extern "leanux_bpf_map_lookup"]
private opaque mapLookupFF (fd : Int64) (key : @& ByteArray)
    (vs : UInt32) : IO ByteArray
@[extern "leanux_bpf_map_update"]
private opaque mapUpdateFF (fd : Int64) (key value : @& ByteArray)
    (flags : UInt64) : IO Int64
@[extern "leanux_bpf_map_delete"]
private opaque mapDeleteFF (fd : Int64) (key : @& ByteArray) : IO Int64
@[extern "leanux_bpf_map_next_key"]
private opaque mapNextKeyFF (fd : Int64) (key : @& ByteArray)
    (ks : UInt32) : IO ByteArray
@[extern "leanux_bpf_prog_load"]
private opaque progLoadFF (t : UInt32) (insns : @& ByteArray)
    (license name : @& String) : IO String
@[extern "leanux_bpf_prog_test_run"]
private opaque progTestRunFF (fd : Int64) (data : @& ByteArray)
    (repeatN : UInt32) : IO String
@[extern "leanux_bpf_close"]
private opaque closeFF (fd : Int64) : IO Int64
@[extern "leanux_bpf_probe"]
private opaque probeFF : IO String

/-- errno → 名稱（常見者）。 -/
def errnoName (e : Int) : String :=
  match e with
  | 1 => "EPERM" | 2 => "ENOENT" | 13 => "EACCES" | 22 => "EINVAL"
  | 38 => "ENOSYS" | 95 => "EOPNOTSUPP" | _ => s!"errno {e}"

/-- 一個已建立的 BPF map（fd 由 shim 回傳，close 釋放）。 -/
structure BpfMap where
  fd : Int64
  keySize : Nat
  valueSize : Nat
deriving Repr

/-- 建立 map。權限不足回 error（含 errno 名稱）。 -/
def BpfMap.create (t : MapType) (keySize valueSize maxEntries : Nat)
    (name : String := "") : IO (Except String BpfMap) := do
  let fd ← mapCreateFF t.code keySize.toUInt32 valueSize.toUInt32
    maxEntries.toUInt32 name
  if fd < 0 then
    return .error s!"BPF_MAP_CREATE {errnoName (-fd).toInt}: {← lastErrorFF}"
  return .ok ⟨fd, keySize, valueSize⟩

/-- 查 key；不存在/錯誤回 none（錯誤細節見 lastError）。 -/
def BpfMap.lookup (m : BpfMap) (key : ByteArray) :
    IO (Option ByteArray) := do
  let v ← mapLookupFF m.fd key m.valueSize.toUInt32
  return if v.isEmpty then none else some v

/-- BPF_ANY=0 / BPF_NOEXIST=1 / BPF_EXIST=2 -/
def BpfMap.update (m : BpfMap) (key value : ByteArray)
    (flags : UInt64 := 0) : IO (Except String Unit) := do
  let rc ← mapUpdateFF m.fd key value flags
  if rc < 0 then
    return .error s!"BPF_MAP_UPDATE_ELEM {errnoName (-rc).toInt}: {← lastErrorFF}"
  return .ok ()

def BpfMap.delete (m : BpfMap) (key : ByteArray) :
    IO (Except String Unit) := do
  let rc ← mapDeleteFF m.fd key
  if rc < 0 then
    return .error s!"BPF_MAP_DELETE_ELEM {errnoName (-rc).toInt}: {← lastErrorFF}"
  return .ok ()

/-- 下一個 key；none = 已到尾或錯誤。 -/
def BpfMap.nextKey (m : BpfMap) (key : Option ByteArray := none) :
    IO (Option ByteArray) := do
  let k ← mapNextKeyFF m.fd (key.getD ByteArray.empty) m.keySize.toUInt32
  return if k.isEmpty then none else some k

def BpfMap.close (m : BpfMap) : IO Unit := do
  let _ ← closeFF m.fd

/-- 一個已載入的 BPF 程式。 -/
structure Prog where
  fd : Int64
  progType : ProgType
deriving Repr

/-- 載入程式。失敗回 error 含 errno 與 verifier log（若有）。 -/
def Prog.load (t : ProgType) (insns : List Insn)
    (license : String := "GPL") (name : String := "") :
    IO (Except String Prog) := do
  let out ← progLoadFF t.code (assemble insns) license name
  if out.startsWith "OK " then
    let fd := (((out.drop 3).toString).splitOn "\n").head?.bind String.toInt?
    match fd with
    | some n => return .ok ⟨n.toInt64, t⟩
    | none => return .error s!"BPF_PROG_LOAD 回傳無法解析：{out}"
  else
    return .error s!"BPF_PROG_LOAD {out}"

/-- BPF_PROG_TEST_RUN（socket_filter/xdp）：回 (retval, durationNs)。 -/
def Prog.testRun (p : Prog) (data : ByteArray) (repeatN : Nat := 1) :
    IO (Except String (Nat × Nat)) := do
  let out ← progTestRunFF p.fd data repeatN.toUInt32
  if out.startsWith "OK " then
    -- "OK retval=<n> duration_ns=<n>"
    let parts := ((out.drop 3).toString).splitOn " "
    let get := fun (pfx : String) =>
      (parts.find? (·.startsWith pfx)).bind
        (fun s => ((s.drop pfx.length).toString).toNat?)
    match get "retval=", get "duration_ns=" with
    | some r, some d => return .ok (r, d)
    | _, _ => return .error s!"PROG_TEST_RUN 回傳無法解析：{out}"
  else
    return .error s!"BPF_PROG_TEST_RUN {out}"

def Prog.close (p : Prog) : IO Unit := do
  let _ ← closeFF p.fd

/-- 權限探測報告：試建 map + unprivileged_bpf_disabled sysctl。 -/
def probe : IO String := do
  let r ← probeFF
  let sysctl ← try
      let s ← IO.FS.readFile "/proc/sys/kernel/unprivileged_bpf_disabled"
      pure s.trimAscii.toString
    catch _ => pure "?"
  if r == "OK" then
    return s!"bpf 可用（map_create 成功）；unprivileged_bpf_disabled={sysctl}"
  else
    return s!"bpf 不可用：{r}；unprivileged_bpf_disabled={sysctl}；" ++
      "需 CAP_BPF+CAP_PERFMON 或 root 且無 seccomp 擋 bpf syscall" ++
      "（實機步驟見 kern/README-bpf.md）"

end Kern.BpfLoad
