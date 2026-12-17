# 01 sys 與 proc：syscall 薄層 + /proc 解析

## sys：薄 C shim + Lean FFI

`sys/` 是最底層：C shim（符號前綴 `leanux_sys_`）只包 syscall，
Lean 端給型別化 API。建置由 lakefile 的 `sysShimO` target 處理，
測試 `sh sys/tests/run.sh`（15/15）。

```lean
import Sys

def main : IO Unit := do
  -- spawn：fork+execvp+wait，回 exit code（訊號 128+sig，找不到命令 127）
  let code ← Sys.Process.spawn #["ls", "-la", "/tmp"]
  IO.println s!"exit={code}"
  -- 擷取 stdout
  let (_, out) ← Sys.Process.spawnCaptureStr #["uname", "-a"]
  IO.print out
  IO.println s!"pid={← Sys.Process.getpid} uid={← Sys.Env.getuid}"
```

其他 API：

- `Sys.Signal.kill pid sig`（sig=0 只檢查存在）、訊號常數表
- `Sys.Fd`：`pipe`、`openFd`、`read`（EOF 回空）、`writeAll`、`dup2`、
  單 fd `poll`
- `Sys.Env`：`uname`、`sysconf`（CLK_TCK/PAGESIZE/核數）、
  `statvfs`（`leanux df` 的底層）；環境變數用內建 `IO.getEnv`

限制：spawn 無 stdin 餵入/cwd/env 覆寫/逾時；capture 全讀進記憶體；
錯誤訊息經 static 緩衝、非執行緒安全。

## proc：純 Lean 解析 /proc

`proc/` 無 FFI：每個模組提供純函數 `parse* : String → Except String α`
與 `read* : IO α`。純函數可用固定樣本測試並附定理
（`Proc.Proofs`：busy ≤ total 等）。

```lean
import Proc
open Proc

def main : IO Unit := do
  let mem ← readMeminfo
  IO.println s!"used {mem.used / 1024 / 1024} MiB"
  let procs ← readAllProcesses
  for p in procs do IO.println s!"{p.pid} {p.command}"
  let load ← readLoadAvg
  IO.println s!"load {load.one} {load.five} {load.fifteen}"
```

模組：`Proc.Stat`（CPU 時間、ctxt、btime；`CpuTimes.usageBetween`
算使用率）、`Proc.Meminfo`（kB→bytes、`get?`、`used`）、
`Proc.Process`（/proc/\<pid\>/stat——comm 含括號/空白正確切分）、
`Proc.NetDev`（介面流量）、`Proc.System`（uptime/loadavg/cpuinfo）。

```sh
lake build Proc
lake env lean --run proc/tests/ProcCheck.lean   # 53 項
```

限制：只解析常用欄位；stat 時間為 tick 未換算秒；
process 列舉有競態，消失的 pid 回 `none` 略過。
`leanux ps/free` 與 lean-top 都建在這一層上（第 02、09 章）。
