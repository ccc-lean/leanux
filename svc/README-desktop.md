# Svc.Desktop — 桌面系統服務 dbus client 群（v1.6）

視窗介面排除、系統服務保留。複用 `Svc.Dbus`（v0.6 純 Lean 編解碼）。

## 內容

- **桌面通知** `Svc.Desktop.Notify`：`notify`（`Notification` 結構，
  hints 為 `a{sv}`）、`closeNotification`、`getCapabilities`、
  `getServerInformation`（org.freedesktop.Notifications）。
- **Secret Service** `Svc.Desktop.Secrets`：`openSession`（plain）、
  `searchItems`（attributes `a{ss}` → unlocked/locked `ao`）、`readAlias`
  （org.freedesktop.secrets）。未做：CreateItem/GetSecrets（需 session
  加密 dh-ietf1024-sha256-aes128-cbc-pkcs7）、Prompt 流程、collection 操作。
- **Avahi** `Svc.Desktop.Avahi`：dbus 骨架 `getVersionString` /
  `getHostName` / `getDomainName` / `resolveHostName`
  （org.freedesktop.Avahi.Server，system bus）。
- **mDNS/DNS-SD 純 Lean** `Svc.Desktop.Mdns`：`buildQuery`
  （如 `_http._tcp.local` PTR 瀏覽）、`parsePacket`（名稱壓縮指標、
  cache-flush bit、A/AAAA/PTR/SRV/TXT rdata 解析）。傳輸未接：
  VM sandbox 擋 sendto，多播 224.0.0.251:5353 無法實測；一般 Linux
  以 Net.UdpSocket 送 `buildQuery` 結果即可。
- **NetworkManager** `Svc.Desktop.NetworkManager`：`getState`
  （+ `stateName`）、`getVersion`、`getDevices` 骨架（system bus）。
- **CUPS IPP** `Svc.Desktop.Ipp`：`buildRequest`（IPP 2.0，
  CUPS-Get-Printers 等 operation）、`parseMessage`（屬性群組、
  integer/enum/boolean/文字值、多值屬性）、`Message.lookup`。
  CUPS 走 HTTP POST :631，非 dbus；HTTP 傳輸未接。
- `probeName`：NameHasOwner 探測服務是否存在。

定理 3 條（樣本 native_decide）：mDNS query 組裝/解析、IPP 組裝/解析、
NM stateName。

## 測試

`sh svc/tests/run-desktop.sh`：編譯連結 + 自起 session bus +
python-dbus 假服務（Notifications/Secrets/Avahi/NetworkManager 四個
well-known name）冒煙，另以 `notify-send` 對照打同一假服務。
**25/25 passed**（mDNS 解析 6、IPP 4、NM 1、dbus 假服務 14）。

## 環境限制（誠實標示）

- VM **無 system bus**（`/run/dbus/system_bus_socket` 不存在）：
  Avahi/NetworkManager 真實服務未驗證，只驗假服務骨架；
  `nmcli` 實測亦連不上。
- 無桌面 session：真實通知 daemon、gnome-keyring（已裝，
  `org.freedesktop.secrets.service` 存在）未實測；Secret Service
  只驗假服務 plain session。
- CUPS：`cups` 套件相依損壞裝不起來（libcupsfilters2t64 不可裝），
  只裝到 `cups-client`，`lpstat` 回 scheduler not running；
  IPP 只驗合成封包解析。
- mDNS 多播傳輸未實測（sendto 被 sandbox 擋）。

## 父層整合需求

- `svc/Svc.lean` 加 `import Svc.Desktop`（無新 shim，連結沿用
  sandbox/net/sys shim）。
