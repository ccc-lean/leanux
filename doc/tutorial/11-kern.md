# 11 核心介面：strace / ELF / FUSE / perf

v1.3 的 `kern/` 層碰 Linux 核心介面：ptrace 追蹤、ELF/DWARF
解析、FUSE 檔案系統、perf_event 與裝置事件。原則不變：
解析純 Lean、syscall 薄 shim、權限被擋就誠實回報。

## ELF/DWARF 解析（純 Lean）

```lean
import Kern.Elf

def main : IO Unit := do
  match ← Kern.readElfFile "/bin/true" with
  | .ok elf =>
    IO.println elf.typeName        -- "DYN"
    IO.println elf.machineName     -- "x86_64"
    IO.println elf.neededLibs      -- #["libc.so.6"]
    IO.println elf.interpreter     -- some "/lib64/ld-linux-x86-64.so.2"
    let _ := elf.dynSymbols        -- Array Symbol
    let _ := elf.sectionByName ".text"
    pure ()
  | .error e => IO.eprintln e
```

ELF64 little-endian：header、program/section headers（名稱解析）、
`.symtab`/`.dynsym`、PT_DYNAMIC（NEEDED/SONAME/RPATH/RUNPATH）、
PT_INTERP。DWARF 子集：`.debug_line` v2–v4 狀態機
（address/file/line/column rows）、`.debug_abbrev` 全表、
`.debug_info` CU header 骨架。
限制：ELF32/大端/DWARF64/`.debug_line` v5 明確回錯誤；
不走 DIE 樹、不解 `.debug_str` 間接字串。

## strace 子集：ptrace 追蹤

```lean
import Kern.Ptrace

def main : IO Unit := do
  let r ← Kern.traceCommand ["/bin/echo", "hello"] { followFork := true }
  IO.println s!"exit={r.exitCode}"
  for e in r.events do
    IO.println s!"[{e.pid}] {e.name}({e.argsText}) = {e.ret}"
  IO.println (repr r.stats)  -- (名稱, 次數, 錯誤數)
  let r2 ← Kern.traceAttach 1234 { filter := ["write"] }
  pure ()
```

獨立範例 `kern/examples/Strace.lean`：

```sh
lean-strace [-f] [-c] [-e trace=execve,write] -- cmd [args...]
lean-strace -p PID
```

x86_64 syscall 全表（373 個）、pathname 字串參數、write buf
預覽、-f 跟隨 fork/vfork/clone、-e 過濾、-c 統計、attach/detach。
限制：x86_64 only；struct 參數印位址不解碼；read buf 不預覽；
訊號以編號呈現。測試 `sh kern/tests/run.sh`（39/39，含 readelf
與系統 strace 序列對照）。

## FUSE：用 Lean 邏輯寫檔案系統

邏輯層 `MemFS` 是純函數檔案系統（目錄樹/檔案內容，
create/mkdir/unlink/rmdir/rename/truncate/read/write/readdir/getattr，
錯誤以 `FsError`→errno 表示，附定理）；libfuse3 high-level API
只是傳輸，callback 轉呼叫 Lean `@[export]` 函數，掛載單執行緒。

```lean
import Kern.Fuse
open Kern.Fuse

def main : IO UInt32 := do
  let fs : MemFS := { root := .dir [("hello.txt", .file "hi\n".toUTF8)] }
  let rc ← mount fs "/mnt/myfs" [("/uptime", "/proc/uptime")]
  return rc.toUInt32
```

proc 映射（虛擬路徑→真實檔案）在 getattr/read 時即時重讀，
做出 live procfs；寫入被拒（EPERM）。範例
`kern/examples/FuseProc.lean`。
**誠實標示：VM 無 `/dev/fuse`，實際掛載未驗證**——邏輯層與
callback 協定 24/24 全測，實機步驟見 `kern/README-fuse.md`。
限制：無 symlink/hardlink/xattr/權限模型（固定 0644/0755）、
內容全在記憶體。

## perf / fanotify / audit / uevent / KVM 探測

```lean
import Kern.Perf
import Kern.Uevent
open Kern

def main : IO Unit := do
  IO.println (← Perf.paranoid)          -- Option Int
  match ← Perf.measure (IO.println "work") with
  | .ok (counts, _) => IO.println counts.format  -- cycles=.. ipc=..
  | .error e => IO.println e            -- 被擋時明確 errno，不給假數字
  let _ ← Perf.measureCmd ["ls", "-la"] -- fork + inherit 計數
  let _ ← Uevent.listenOnce 1000        -- uevent 監聽，逾時 ok none
  IO.println (← Uevent.sysDevices "net")
  IO.println Uevent.kvmProbe
```

VM 實測（PerfCheck 20/20，誠實回報判準）：perf_event_open 被擋
（`perf_event_paranoid=4` + sandbox seccomp）、fanotify 需
CAP_SYS_ADMIN 被擋、audit 未啟用、uevent 綁定成功無事件、
`/dev/kvm` 不存在。介面可用時計數必須 >0，被擋時必須回明確
errno，兩種情況都不接受假數字。實機驗證步驟見
`kern/README-perf.md`（paranoid ≤ 2 後與 `perf stat` 對照量級）。
限制：perf 只計數無 sampling/callchain；fanotify 只回 mask+pid；
KVM 僅探測骨架，建立 VM/VCPU/執行 guest 未實作。

---

上一章 [10 資料層](10-data.md)；下一章
[12 網路協定](12-proto.md)；細節見 `kern/README-*.md`。
