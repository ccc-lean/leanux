# Svc — systemd / cgroup / namespace 層（leanux v0.3）

lean_lib 名 `Svc`，srcDir `svc`（由主線接入 lakefile）。
純 Lean 為主，import `Proc.Parse`（trimWs）；無 C shim。
外部指令封裝僅 `journalctl` 與 `readlink`（Lean std 無 readlink）。

## 模組

- `Svc.Unit`：systemd unit 檔解析/產生。支援 [Section]、key=value、
  多值 key（`getAll`/`get?`）、`#`/`;` 註解、行尾 `\` 續行；
  `renderUnit` 正規化產生，roundtrip 以測試覆蓋（一般性證明列後續）。
  不支援 `.include` 與 specifier（%n 等）展開，原樣保留。
- `Svc.Journal`：`journalctl -o json` 解析（純 Lean JSON 子集解析器，
  含跳脫與二進位 MESSAGE byte array）+ `queryJournal` 查詢封裝。
  不直接讀 journal 檔案格式。
- `Svc.Cgroup`：cgroup v2 讀取（cpu.max、memory.max/current、cpu.stat、
  cgroup.controllers、本 process 所屬路徑）。只讀不寫；缺檔回 `none`。
  cgroup v1 明確報錯不支援。
- `Svc.Namespace`：/proc/<pid>/ns 列舉（readlink）、inode 比對
  （`sameNamespace`）、status 的 NSpid/NSpgid/NSsid/Uid/Gid。
  注意 pid_for_children/time_for_children 的連結目標類型名仍是
  pid/time，清單中會出現同名兩項（inode 可能相同）。
  只列舉，不做 unshare/setns。

- `Svc.Alert`（v1.9 監控棧）：告警規則解析（區塊式 + 單行簡寫，
  `metric op threshold for duration`、severity、labels、hysteresis、
  repeat、sinks）、純函數狀態機 inactive→pending→firing→resolved
  （hysteresis 帶防抖、repeat reminder、樣本缺失維持狀態）、
  silence（時間窗+matcher）/inhibit（高 severity 壓制同 label 低
  severity）、通知 sinks：log JSON 行、webhook HTTP POST（僅
  `http://`，無 TLS）、exec（`ALERT_*` 環境變數）。6 條定理覆蓋
  狀態機與 silence 壓制性質。測試 `sh svc/tests/run-alert.sh`
  （AlertCheck 32 項）。

## 環境探查（VM，2026-12-17 實測）

- systemd 255 為 PID 1，`systemctl is-system-running` = running，
  /run/systemd/system 存在，journal 有真實資料 → journal 查詢可測且已測。
- cgroup v2 unified；本 process 在根 cgroup `/`，根層無
  memory.max/memory.current/cpu.max（回 `none`），cpu.stat 可讀。
  非根 cgroup 的限制值以固定樣本解析測試覆蓋，未在真實子 cgroup 驗證。
- **dbus 未實作**：/run/dbus 下無 system_bus_socket，
  `busctl --system` 連不上（無 system bus），session bus 亦不存在；
  且完整 dbus 協定（認證、訊息編碼、型別系統）超出 v0.3 範圍。
  待有 dbus 環境時再評估 client 子集。

## 測試

```
lake env lean --run svc/tests/SvcCheck.lean
```

25 項純解析測試（unit 樣本/續行/多值/roundtrip/錯誤、journal JSON/
跳脫/二進位、cgroup 格式、namespace 解析）+ 真實環境冒煙
（cgroup/namespaces/nsStatus/journal，讀不到印 SKIP 不計 FAIL）。
