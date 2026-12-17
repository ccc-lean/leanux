import Kern.Elf
import Kern.StructDecode
import Kern.Ptrace
import Kern.Fuse
import Kern.Perf
import Kern.Uevent
import Kern.BpfLoad

/-! # Kern — 核心介面層（leanux v1.3）

- `Kern.Elf`：ELF64 純 Lean 解析（header/phdr/shdr/symbol/dynamic）
  + DWARF 子集（.debug_line v2–v4 狀態機、.debug_abbrev、.debug_info 骨架）。
- `Kern.Ptrace`：strace 子集（TRACEME/ATTACH、syscall 進出、
  字串參數、-f 跟隨 fork、-e 過濾、-c 統計），x86_64。
- `Kern.StructDecode`：struct 參數解碼（sockaddr_in/in6/un、
  stat/statx、timespec/timeval、pollfd、iovec），enter/exit 停點。

底層 C shim：kern/c/leanux_kern_shim.c，建置 `sh kern/build.sh`。
-/
