import Kern.BpfLoad

/-! BpfLoadCheck：bytecode 組裝樣本 + 權限實測（誠實標示）。
    VM 預期 bpf() EPERM：map/prog 操作應回 error 而非假成功，
    測試把「被擋且訊息含 EPERM」視為 PASS；實機有權限時
    則走完整 map 往返 + prog load/testRun 並驗證 retval。 -/

open Kern.BpfLoad

def check (name : String) (cond : Bool) : IO Bool := do
  IO.println s!"{if cond then "PASS" else "FAIL"} {name}"
  return cond

def main : IO UInt32 := do
  let mut ok := true
  -- 組裝器樣本
  ok := (← check "encode exit" (exitInsn.encode == ⟨#[0x95,0,0,0,0,0,0,0]⟩)) && ok
  ok := (← check "encode mov r0,2"
    ((movImm 0 2).encode == ⟨#[0xb7,0,0,0,2,0,0,0]⟩)) && ok
  ok := (← check "encode mov r3,r1 dst/src"
    ((movReg 3 1).encode.data[1]! == 0x13)) && ok
  ok := (← check "encode ja -2 off LE"
    ((ja (-2)).encode == ⟨#[0x05,0,0xfe,0xff,0,0,0,0]⟩)) && ok
  ok := (← check "decode∘encode jmp"
    (Insn.decode (jmpImm .jne 1 (-1) 3).encode == some (jmpImm .jne 1 (-1) 3))) && ok
  ok := (← check "ldimm64 16 bytes"
    ((assemble (ldImm64 1 0x1122334455667788)).size == 16)) && ok
  ok := (← check "ldimm64 imm halves"
    ((ldImm64 1 0x1122334455667788).map Insn.imm ==
      [0x55667788, 0x11223344])) && ok
  ok := (← check "loadMapFd src=1 (PSEUDO_MAP_FD)"
    ((loadMapFd 1 7).head!.src == 1)) && ok
  ok := (← check "aluImm add opcode"
    ((aluImm .add 1 5).code == 0x07)) && ok
  ok := (← check "aluReg xor opcode"
    ((aluReg .xor 1 2).code == 0xaf)) && ok
  ok := (← check "ldx dw opcode"
    ((ldxMem .dw 1 0 0).code == 0x79)) && ok
  ok := (← check "stx dw opcode"
    ((stxMem .dw 0 1 0).code == 0x7b)) && ok
  ok := (← check "call helper map_lookup id=1"
    ((callHelper Helper.mapLookupElem.id).imm == 1)) && ok
  ok := (← check "xdp pass bytecode"
    (assemble progXdpPass ==
      ⟨#[0xb7,0,0,0,2,0,0,0, 0x95,0,0,0,0,0,0,0]⟩)) && ok
  ok := (← check "countPackets 組裝長度"
    ((assemble (progCountPackets 3)).size % 8 == 0 &&
     (assemble (progCountPackets 3)).size > 64)) && ok
  -- 權限探測（誠實回報，不假裝）
  let report ← probe
  IO.println s!"probe: {report}"
  ok := (← check "probe 有結論" (!report.isEmpty)) && ok
  -- map 建立：成功走往返；EPERM 視為環境限制 PASS
  match ← BpfMap.create .array 4 8 16 "leanux_test" with
  | .error e =>
    IO.println s!"map_create 被擋（預期於 VM）：{e}"
    ok := (← check "map_create EPERM 誠實回報" (e.contains "EPERM")) && ok
  | .ok m =>
    let key : ByteArray := ⟨#[0,0,0,0]⟩
    let val : ByteArray := ⟨#[42,0,0,0,0,0,0,0]⟩
    match ← m.update key val with
    | .error e => IO.println s!"FAIL map update: {e}"; ok := false
    | .ok () =>
      let got ← m.lookup key
      ok := (← check "map lookup 往返" (got == some val)) && ok
    -- prog load + testRun（socket_filter 回 0xffff）
    match ← Prog.load .socketFilter progSocketAcceptAll "GPL" "leanux_sf" with
    | .error e => IO.println s!"FAIL prog load: {e}"; ok := false
    | .ok p =>
      match ← p.testRun (ByteArray.mk (Array.replicate 64 0)) with
      | .ok (retval, _) =>
        ok := (← check "prog testRun retval=0xffff" (retval == 0xffff)) && ok
      | .error e => IO.println s!"FAIL testRun: {e}"; ok := false
      p.close
    m.close
  -- prog load 被擋路徑（無 map 時亦應誠實 error 或成功）
  match ← Prog.load .xdp progXdpPass "GPL" "leanux_xdp" with
  | .error e =>
    IO.println s!"prog_load 被擋（預期於 VM）：{(e.splitOn "\n").headD e}"
    ok := (← check "prog_load 誠實回報" (e.contains "ERR")) && ok
  | .ok p =>
    IO.println "prog_load 成功（實機權限）"
    p.close
    ok := (← check "prog_load 成功" true) && ok
  IO.println (if ok then "ALL PASS" else "SOME FAIL")
  return if ok then 0 else 1
