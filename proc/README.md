# proc — /proc 純 Lean 解析層

leanux v0.1。純 Lean、無 FFI；每個模組提供純函數
`parse* : String → Except String α` 與 `read* : IO α`（讀真實 /proc）。

| 模組 | 內容 |
|---|---|
| `Proc.Parse` | 欄位切分、Nat/Int/小數解析、`key: value` 行 |
| `Proc.Stat` | /proc/stat：CPU 時間（總/各核）、ctxt、btime、processes；`CpuTimes.usageBetween` 算使用率 |
| `Proc.Meminfo` | /proc/meminfo：kB → bytes，`get?` 查任意欄位，`used`/`usageRatio` |
| `Proc.Process` | /proc/\<pid\>/stat（comm 含括號/空白正確切分）、status、cmdline、pid 列舉、`readProcess`/`readAllProcesses` |
| `Proc.NetDev` | /proc/net/dev：介面 rx/tx bytes/packets/errs/drop |
| `Proc.System` | uptime、loadavg、version、cpuinfo（model name、核數） |
| `Proc.Proofs` | 性質定理（parseNatList 長度、lookupEntry、busy ≤ total 等） |

## 使用

```lean
import Proc
open Proc

#eval do
  let mem ← readMeminfo
  IO.println s!"used {mem.used / 1024 / 1024} MiB"
  let procs ← readAllProcesses
  for p in procs do IO.println s!"{p.pid} {p.command}"
```

## 測試

```sh
lake build Proc
lake env lean --run proc/tests/ProcCheck.lean   # 固定樣本 + 真實 /proc 冒煙
```

## 限制

- 只解析常用欄位；未列欄位可由 `Meminfo.entries` / 原始內容取得。
- `ProcStat` 時間單位為 tick（USER_HZ，通常 100/s），未換算秒。
- cpuinfo 的 `model name` 為 x86 欄位；ARM 等架構可能為空字串。
- process 讀取有競態：列舉後消失的 pid 由 `readProcess` 回 `none` 略過。
