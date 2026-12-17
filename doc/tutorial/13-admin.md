# 13 系統管理：storage / coredump / initramfs / SAT / 桌面服務

v1.6 的 `admin/` 層 + `Svc.Desktop`：系統管理工具的解析與
產生、套件相依求解、桌面系統服務（視窗介面排除、系統服務保留）。

## Storage：btrfs / LVM / RAID 解析

只解析工具輸出、不下 ioctl、不做寫入操作：

```lean
import Admin.Storage

def main : IO Unit := do
  match ← Admin.probeBtrfsSubvolumes "/" with
  | .ok subs => for s in subs do IO.println s.path
  | .error e => IO.println e     -- 非 btrfs 誠實回 error
  match ← Admin.probePvs with
  | .ok pvs => IO.println s!"{pvs.length} PV"
  | .error e => IO.println e
  IO.println (← Admin.probeMdstat)
```

`parseBtrfsSubvolumes`/`parseBtrfsShow`、`parsePvs`/`parseVgs`/
`parseLvs`、`parseMdadmDetail`/`parseMdstat` 都是純函數，
可餵固定樣本測試；`probe*` 跑真實工具。VM 根目錄 overlay
非 btrfs、無 LVM/RAID 裝置，探測誠實回報。

## Coredump：ELF core 解析

```lean
import Admin.Coredump

def main : IO Unit := do
  let data ← IO.FS.readBinFile "core"
  match Admin.parseCore data with
  | .ok core =>
    for t in core.threads do
      IO.println s!"rip={t.rip} rsp={t.rsp}"
      for (addr, sym) in Admin.backtrace core t do
        IO.println s!"  {addr} {sym}"
  | .error e => IO.println e
```

NT_PRSTATUS（x86_64 暫存器）/NT_PRPSINFO/NT_FILE/NT_AUXV、
frame-pointer backtrace + 符號命名（`Admin.symbolize`）、
`parseCoredumpctlInfo`/`parseCoredumpctlList`。
限制：x86_64 prstatus 佈局；backtrace 為 frame 鏈 + stack
掃描啟發式，無 DWARF CFI unwind，可能含殘值。VM core size
limit 為 0，解析以合成 ELF core 驗證。

## Initramfs：cpio newc 純 Lean

```lean
import Admin.Initramfs

def main : IO Unit := do
  let busybox ← IO.FS.readBinFile "/bin/busybox"
  let img := Admin.buildInitramfsGz busybox   -- busybox + /init
  IO.FS.writeBinFile "initramfs.cpio.gz" img
  match Admin.parseInitramfs img with
  | .ok entries => for e in entries do IO.println e.name
  | .error e => IO.println e
```

`cpioCreate`/`parseInitramfs` 與 GNU cpio 互通（測試對照
讀取/解包）；`minimalInitramfs` 組裝 busybox + /init。
限制：gzip 為 stored block（合法不縮小）；真機開機需靜態
連結 busybox。

## UnitGen：型別化 systemd unit 產生器

`Admin.ServiceUnit`/`TimerUnit`/`SocketUnit` 結構 +
`renderService`/`renderTimer`/`renderSocket`
（回 `Except String String`，必填驗證、enum 型別化），
產出經 `Svc.parseUnit` 往返驗證（定理：service 往返樣本、
timer 必填觸發）。只涵蓋常用欄位，不驗證 ExecStart 路徑存在。

## SAT 求解與套件相依

```lean
import Admin.Sat
import Admin.PkgSolve

-- CNF：文字為非零 Int，子句為 List Int
#eval Admin.Sat.solve [[1, 2], [-1, 3], [-3]]   -- some 賦值
#eval Admin.Sat.solve [[1], [-1]]               -- none（unsat）
```

DPLL：unit propagation、pure literal、最高頻變數分支。
**Soundness 已證**（`solve_sound`：回傳賦值必滿足公式）；
completeness 未證，隨機公式與暴力枚舉對照 20 組。
`Admin.PkgSolve` 把 dpkg/apt 資料轉 CNF（Depends 替代、
Conflicts、Provides、已安裝固定、貪婪最小化）：
求解 `hello` 與 `apt-get -s install hello` 結果一致。
限制：名稱層級（版本關係未編碼）、無 Recommends/Essential。

## Security：SELinux / AppArmor / PAM / NSS 解析

只讀解析：`Admin.Security.parseSeContext`/`parseSeRule`、
`parseAaProfiles`、`parsePamLine`（含 `[value=action]` control）、
nsswitch、passwd/group/shadow 格式——shadow 只標示密碼種類
（locked/empty/hash/disabled），不保留雜湊、不做驗證。
`probeSelinux`/`probeAppArmor` 實機探測誠實回報。

## 桌面系統服務：Svc.Desktop

複用 v0.6 `Svc.Dbus` 純 Lean 編解碼：

```lean
import Svc.Desktop
open Svc.Desktop

def main : IO Unit := do
  let addr ← IO.getEnv "DBUS_SESSION_BUS_ADDRESS"
  let c ← Svc.Dbus.connect addr.get!
  if ← probeName c Notify.dest then
    let id ← Notify.notify c
      { summary := "Hello from Lean", body := "leanux 通知",
        hints := [("urgency", .byte 1)] }
    IO.println s!"notification id={id}"
```

- **通知** `Notify`：notify/closeNotification/getCapabilities/
  getServerInformation
- **Secret Service** `Secrets`：openSession（plain）/searchItems/
  readAlias（CreateItem/GetSecrets 需 session 加密，未做）
- **Avahi / NetworkManager**：system bus 骨架
  （getVersionString/getHostName、getState/getDevices）
- **mDNS/DNS-SD 純 Lean** `Mdns`：`buildQuery`/`parsePacket`
  （名稱壓縮、A/AAAA/PTR/SRV/TXT）；多播傳輸未接（sandbox 擋 sendto）
- **CUPS IPP** `Ipp`：`buildRequest`/`parseMessage`；
  HTTP :631 傳輸未接

測試 `sh svc/tests/run-desktop.sh`：25/25（自起 session bus +
python-dbus 假服務 + notify-send 對照）。VM 無 system bus 與
桌面 session，真實 Avahi/NM/通知 daemon 未驗證。

測試總覽：`sh admin/tests/run.sh`（23/23 + GNU cpio +
systemd-analyze 對照）、`sh admin/tests/run-sat.sh`（31 項）。

---

上一章 [12 網路協定](12-proto.md)；回到
[00 導覽](00-overview.md)；細節見 `admin/README*.md`、
`svc/README-desktop.md`，後續規劃見 [roadmap](../roadmap.md)。
