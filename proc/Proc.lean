import Proc.Parse
import Proc.Stat
import Proc.Meminfo
import Proc.Process
import Proc.NetDev
import Proc.System
import Proc.Proofs

/-!
# Proc — /proc 純 Lean 解析層（leanux v0.1）

- `Proc.Parse`：欄位切分、Nat/Int/小數解析、key: value 行。
- `Proc.Stat`：/proc/stat（CPU 時間、ctxt、btime、processes）。
- `Proc.Meminfo`：/proc/meminfo（kB → bytes）。
- `Proc.Process`：/proc/<pid>/stat、status、cmdline 與 pid 列舉。
- `Proc.NetDev`：/proc/net/dev 介面統計。
- `Proc.System`：uptime、loadavg、version、cpuinfo。
- `Proc.Proofs`：解析性質定理。

每個模組提供 `parse* : String → Except String α`（純函數，可測）
與 `read* : IO α`（讀真實 /proc）。
-/
