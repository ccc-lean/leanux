# Kern.Elf / Kern.Ptrace — ELF/DWARF 解析 + strace 子集（v1.3）

## ELF/DWARF（`Kern/Elf.lean`，純 Lean）

```lean
match ← Kern.readElfFile "/bin/true" with
| .ok elf =>
  elf.typeName        -- "DYN"
  elf.machineName     -- "x86_64"
  elf.neededLibs      -- #["libc.so.6"]
  elf.interpreter     -- some "/lib64/ld-linux-x86-64.so.2"
  elf.dynSymbols      -- Array Symbol（name/info/value/size…）
  elf.sectionByName ".text"
| .error e => ...
```

- ELF64 little-endian：header、program headers、section headers（名稱解析）、
  .symtab/.dynsym、PT_DYNAMIC（NEEDED/SONAME/RPATH/RUNPATH 字串解析）、PT_INTERP。
- DWARF 子集：`.debug_line` DWARF32 v2–v4（header + 狀態機執行 →
  address/file/line/column rows）、`.debug_abbrev` 全表、
  `.debug_info` CU header 骨架。
- 限制：ELF32/大端/DWARF64/.debug_line v5 不支援（明確回錯誤）；
  不走 DIE 樹、不解 .debug_str 間接字串、split DWARF 不支援。

## strace 子集（`Kern/Ptrace.lean` + `c/leanux_kern_shim.c`）

```lean
let r ← Kern.traceCommand ["/bin/echo", "hello"] { followFork := true }
r.exitCode; r.events; r.stats
let r2 ← Kern.traceAttach pid { filter := ["write"] }
```

獨立執行檔範例 `examples/Strace.lean`：

```
lean-strace [-f] [-c] [-e trace=execve,write] -- cmd [args...]
lean-strace -p PID
```

- x86_64 syscall 全表（373 個）、pathname 字串參數、write buf 預覽、
  -f 跟隨 fork/vfork/clone、-e 過濾、-c 統計、attach/detach。
- struct 參數解碼（v1.8，`Kern/StructDecode.lean` 純 Lean +
  shim `peek_raw`）：sockaddr_in/in6/un/netlink、stat/statx、
  timespec/timeval/itimerspec、pollfd 陣列（events/revents）、
  iovec buf 預覽。input struct 在 enter 停點解、output struct
  （stat buf、accept/getsockname sockaddr、poll revents、read buf）
  在 exit 停點重解，格式比照系統 strace。
- 限制：x86_64 only（struct 佈局）；sockaddr_in6 不做 :: 壓縮；
  pollfd/iovec 陣列上限 16/8；32 位元相容 syscall 未區分；
  訊號以編號呈現。

## 測試

`sh kern/tests/run.sh`：KernCheck 56/56（ELF /bin/true + leanux 執行檔、
DWARF -gdwarf-4 樣本、strace echo/-f/attach/openat 錯誤路徑、
struct 解碼樣本 `tests/struct_sample.c`）
+ readelf 對照 + 系統 strace 對照（syscall 序列與 struct 關鍵欄位
st_mode/sin_port/sin6_port/sun_path/revents/tv_nsec/iov_len 兩邊一致）。

## 父層整合需求

1. lakefile 加 `kernShimO` target（比照 ipcShimO，跑 `sh kern/build.sh`，
   產物 `kern/build/leanux_kern_shim.o`），leanux exe `moreLinkObjs` 加入。
2. `leanux strace` 子命令：tools/Main.lean 呼叫 `Kern.traceCommand` /
   `Kern.traceAttach`（旗標解析見 examples/Strace.lean），或
   `lean_exe «lean-strace»`（examples 需另設 srcDir/root）。
3. `.gitignore` 加 `kern/build/`。
4. 注意 kern/ 有平行工作（Fuse/Perf/Uevent）；`Kern.lean` 目前只 import
   Elf/Ptrace，整合時一併加入其他模組。
