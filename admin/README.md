# admin/ — 系統管理（leanux v1.6）

| 模組 | 內容 |
|---|---|
| `Admin.Storage` | btrfs subvolume/snapshot 與 filesystem show、LVM pvs/vgs/lvs、mdadm --detail、/proc/mdstat 解析；`probe*` 實機探測 |
| `Admin.Coredump` | ELF core 解析：NT_PRSTATUS（x86_64 暫存器）/NT_PRPSINFO/NT_FILE/NT_AUXV、frame-pointer backtrace + 符號命名、coredumpctl info/list 解析 |
| `Admin.Initramfs` | cpio newc 產生/解析（純 Lean，與 GNU cpio 互通）、最小 initramfs 組裝（busybox + /init）、gzip 接 Tools.Archive |
| `Admin.UnitGen` | systemd Service/Timer/Socket 型別化產生器（必填驗證、enum），Svc.parseUnit 往返 |

## 驗證

`sh admin/tests/run.sh`：AdminCheck **23/23** + GNU cpio 讀取/解包對照 +
gzip+cpio 讀 initramfs 對照 + systemd-analyze verify。
定理：parseSize 樣本、hex8、pad4 對齊、cpio/initramfs 往返、
unit 往返、timer 必填觸發（native_decide 樣本為主）。

## 實機探測結果（VM，2026-12-17）

- 根目錄 overlay 非 btrfs：`probeBtrfsSubvolumes "/"` 誠實回 error
  （"not a btrfs filesystem"）；mount loop 映像被拒，無真 btrfs 可測。
- `probePvs` 回 0 PV、mdstat 0 arrays（無 LVM/RAID 裝置）。
- core size limit 為 0 且無法提高，無法產生真 core；解析以合成
  ELF core（手組 notes + frame chain）驗證。coredumpctl 未安裝，
  輸出解析以合成樣本驗證。

## 限制

- Storage 只解析工具輸出，不下 ioctl、不做寫入操作（建 snapshot 等）。
- Coredump 只支援 x86_64 prstatus 佈局；backtrace 為 frame-pointer
  鏈 + stack 掃描啟發式，無 DWARF CFI unwind，可能含殘值。
- initramfs gzip 為 stored block（合法不縮小，Tools.Archive 既有限制）；
  busybox 需靜態連結版才可在真機開機（VM 的 /bin/busybox 僅供組裝驗證）。
- UnitGen 只涵蓋常用欄位；不驗證 ExecStart 路徑存在性。
