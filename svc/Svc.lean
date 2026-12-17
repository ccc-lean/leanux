import Svc.Unit
import Svc.Journal
import Svc.Cgroup
import Svc.Namespace
import Svc.Dbus
import Svc.Sandbox
import Svc.Sched
import Svc.Desktop
import Svc.Alert

/-!
# Svc — systemd / cgroup / namespace 層（leanux v0.3）

- `Svc.Unit`：systemd unit 檔純 Lean 解析/產生（多值 key、註解、續行）。
- `Svc.Journal`：journalctl -o json 解析（純 Lean JSON 子集）+ 查詢封裝。
- `Svc.Cgroup`：cgroup v2 讀取（cpu.max/memory.max/cpu.stat、本 process 路徑）。
- `Svc.Namespace`：/proc/<pid>/ns 列舉與 inode 比對、status NSpid 等。
- `Svc.Alert`：告警規則解析/評估狀態機（pending/firing/resolved、
  hysteresis、silence/inhibit）+ log/webhook/exec 通知 sinks（v1.9）。

dbus client 未實作：VM 無 system bus socket（/run/dbus 下無
system_bus_socket，busctl 連不上），且完整 dbus 協定超出 v0.3 範圍；
見 svc/README.md。
-/
