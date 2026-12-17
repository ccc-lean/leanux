# kern/ Perf — perf_event / fanotify / audit / uevent / KVM 探測（v1.3）

檔案：`Kern/Perf.lean`、`Kern/Uevent.lean`、`c/leanux_perf_shim.c`
（符號 `leanux_perf_` 前綴）、`build-perf.sh`、`tests/PerfCheck.lean`、
`tests/run-perf.sh`。

## API

```lean
import Kern.Perf
import Kern.Uevent
open Kern

-- 探測（被權限擋時回 Except.error，不給假數字）
Perf.probe            -- Except String Unit
← Perf.paranoid       -- IO (Option Int)，讀 /proc/sys/kernel/perf_event_paranoid

-- 量測一段 IO（self cycles/instructions/cache-misses）
match ← Perf.measure (IO.println "work") with
| .ok (counts, _) => IO.println counts.format  -- cycles=.. instructions=.. ipc=..
| .error e => IO.println e

-- 量測外部命令（fork + inherit 計數）
← Perf.measureCmd ["ls", "-la"]   -- Except String (Counts × exitCode)

-- 單一計數器
match Perf.openHw .cycles with
| .ok c => c.enable; ...; c.read; c.close
| .error e => ...

-- fanotify（需 CAP_SYS_ADMIN）
match Perf.fanotifyInit with
| .ok f => f.mark "/tmp" (Perf.FAN_OPEN ||| Perf.FAN_ACCESS); ← f.readEvents 1000
| .error e => ...

Perf.auditProbe       -- audit netlink 唯讀探測
← Uevent.listenOnce 1000          -- uevent 監聽，逾時 ok none
← Uevent.sysDevices "net"         -- /sys/class/net 裝置名
← Uevent.sysSummary               -- block/net/tty/input/mem/misc 計數
Uevent.kvmProbe                   -- KVM 探測（骨架，未驗證）
```

## VM 實測（2026-12-17，Ubuntu 24.04、kernel 7.0.0-57-generic）

`sh kern/tests/run-perf.sh`：**PerfCheck 20/20 passed**。

| 介面 | 結果 |
|---|---|
| perf_event_open | **被擋**：EPERM。`perf_event_paranoid=4`（禁止無特權 perf）+ sandbox seccomp（Seccomp:2，5 filters）；即使 uid=0 且有 CAP_PERFMON 仍被擋，self/子行程/軟體事件皆然 |
| `perf stat` 對照 | 不可用：已 apt 裝 linux-tools-common，但無 kernel 7.0.0-57 對應 linux-tools 套件（`perf not found for kernel`） |
| fanotify_init | **被擋**：EPERM（需 CAP_SYS_ADMIN，VM 未給） |
| audit netlink | socket 綁定可，但 AUDIT_GET 回 ECONNREFUSED（kernel audit 未啟用/無 auditd） |
| uevent netlink | 綁定成功，300ms 逾時無事件（正常；無裝置插拔） |
| /sys 列舉 | net=[host0, lo]、block 19、tty 100、input 3、mem 8、misc 20 |
| KVM | `/dev/kvm` 不存在，探測回 ENOENT，**未驗證** |

測試採「誠實回報」判準：介面可用時計數必須 >0、事件必須收到；
被擋時必須回明確 errno 說明，兩種情況皆不接受假數字。
純函數另有定理：`formatCount` 樣本、`parseUevent` 樣本/壞輸入（native_decide）。

## 實機驗證步驟（一般 Linux）

1. perf：確認 `cat /proc/sys/kernel/perf_event_paranoid` ≤ 2
   （或 `sudo sysctl kernel.perf_event_paranoid=1`），跑
   `sh kern/tests/run-perf.sh`，應看到 cycles/instructions > 0
   且與 `perf stat -e cycles,instructions,cache-misses <cmd>` 量級一致。
2. fanotify：以 root 或 CAP_SYS_ADMIN 執行，mark 後開檔應收到事件。
3. audit：`sudo auditctl -s` 確認 enabled，探測應回 `OK enabled=1 pid=..`。
4. uevent：監聽期間插拔 USB 或 `udevadm trigger`，應收到 add/change 事件。
5. KVM：確認 `/dev/kvm` 存在且使用者在 kvm 群組，探測應回
   `available api=12`；之後才實作 KVM_CREATE_VM/VCPU 與 guest 執行
   （目前 `kvmCreateVm` 明示未實作）。

## 限制

- perf 只做計數（counting），無 sampling/profile、無 callchain、
  無 group read（read_format 單值）、exclude_kernel/hv 固定 0。
- fanotify 只回 mask+pid，不回路徑（需 FAN_REPORT_FID/DFID_NAME，
  未實作）；事件 fd 在 shim 內關閉。
- audit 只唯讀探測，不設定規則、不收 audit 記錄串流。
- uevent 每次 listenOnce 重新綁 socket（無長連線訂閱物件）。
- KVM 僅探測 + 型別骨架，建立 VM/VCPU/執行 guest 皆未實作、未驗證。

## 父層整合需求

- lakefile：加 perf shim target（比照 sandboxShimO，跑
  `sh kern/build-perf.sh`，產物 `kern/build/leanux_perf_shim.o`），
  加入 leanux exe `moreLinkObjs`。
- `kern/Kern.lean`（總入口，平行工作者檔案）加
  `import Kern.Perf` / `import Kern.Uevent`。
- `.gitignore` 加 `kern/build/`。
