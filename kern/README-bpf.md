# Kern.BpfLoad — eBPF 載入子集（v1.7）

純 Lean eBPF bytecode 組裝器 + 直接 `bpf(2)` syscall 薄 shim
（`kern/c/leanux_bpf_shim.c`，不依賴 libbpf；libbpf-dev 未裝亦可建置）。

## API

```lean
import Kern.BpfLoad
open Kern.BpfLoad

-- 組裝：r0 = 2 (XDP_PASS); exit
let insns := [movImm 0 2, exitInsn]
let bytes := assemble insns          -- 16 bytes bytecode

-- 載入（需權限，見下）
match ← Prog.load .xdp insns "GPL" "leanux_xdp_pass" with
| .ok p => p.close
| .error e => IO.eprintln e          -- 含 errno + verifier log

-- Map
match ← BpfMap.create .array 4 8 1024 "counter" with
| .ok m =>
  let _ ← m.update ⟨#[0,0,0,0]⟩ ⟨#[1,0,0,0,0,0,0,0]⟩
  let v ← m.lookup ⟨#[0,0,0,0]⟩
  m.close
| .error e => IO.eprintln e
```

組裝助手：`movImm/movReg/mov32Imm`、`aluImm/aluReg`（add/sub/mul/div/
or/and/lsh/rsh/neg/mod/xor/arsh）、`ldImm64`、`loadMapFd`（PSEUDO_MAP_FD）、
`callHelper`（map_lookup_elem 等）、`jmpImm/jmpReg`、`ldxMem/stxMem/stMem`、
`ja`、`exitInsn`。範例程式：`progXdpPass`、`progXdpDrop`、
`progSocketAcceptAll`、`progCountPackets mapFd`（map[0] 計數骨架）。

Prog 型別：socketFilter/kprobe/schedCls/schedAct/tracepoint/xdp/
perfEvent/cgroupSkb。Map 型別：hash/array/progArray/perfEventArray/
percpuHash/percpuArray/lruHash/lruPercpuHash。
`Prog.testRun` 走 BPF_PROG_TEST_RUN（socket_filter/xdp）。

CLI：`leanux bpf list|probe|load-test`。

## 權限實測（2026-12-17，VM）

- `bpf()` 一律 **EPERM (errno=1)**：map_create 與 prog_load 皆然。
- 原因：VM 無 CAP_BPF 有效集（bounding set 有但未授予）、
  `kernel.unprivileged_bpf_disabled=2`、sandbox seccomp 可能亦擋。
- 組裝器與編碼定理（8 條）完整驗證；`sh kern/tests/run-bpf.sh`
  19 項全 PASS，其中載入路徑以「誠實回報 EPERM」為通過條件。

## 實機驗證步驟（一般 Linux）

```sh
# 1. 確認權限：root，或授予 CAP_BPF+CAP_PERFMON
sudo sysctl kernel.unprivileged_bpf_disabled   # 2 = 僅特權可載入
# 2. 建置與測試（有權限時自動走完整 map 往返 + prog load/testRun）
sh kern/tests/run-bpf.sh        # 或 sudo sh kern/tests/run-bpf.sh
# 3. CLI 嘗試
sudo ./leanux bpf probe         # 預期「bpf 可用」
sudo ./leanux bpf load-test     # 預期 XDP pass 載入成功
sudo bpftool prog list          # 載入後（fd 未關閉前）可見
```

注意：程式 fd 關閉且未 pin/attach 時即被卸載；本子集不做
attach（kprobe/tc/xdp link）與 pin，載入後僅 testRun/關閉。

## 限制

- 無 BTF/CO-RE、無 libbpf skeleton、無 attach/link/pin API
- helper 僅常用 8 個 id；指令集為子集（無 atomic、無 tail call 助手，
  但可用原始 Insn 自行組裝）
- verifier log 上限 64KB；map value/key 以 ByteArray 原始傳遞
- `Prog.load` license 預設 "GPL"（GPL-only helper 需要）
