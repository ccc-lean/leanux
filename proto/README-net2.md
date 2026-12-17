# proto Net2 — nftables / WireGuard / nl80211 / SocketCAN / Bluetooth（v1.4）

權限實測優先：VM（2026-12-17）多數介面被 sandbox/核心擋，解析層純 Lean
+ 定理，在有權限/硬體的機器上可直接接真實輸出。

## 環境探測實測（Net2Check 輸出）

| 介面 | 結果 | 說明 |
|---|---|---|
| nftables NFNL socket | errno=1 EPERM | sandbox 擋 NETLINK_NETFILTER；`nft list tables` 同樣失敗 |
| WireGuard genl family | -2 ENOENT | 核心未註冊 wireguard family；`wg show` 空輸出 |
| nl80211 genl family | **33** | family 已註冊，但無無線裝置（`iw dev` 空） |
| SocketCAN PF_CAN | errno=97 EAFNOSUPPORT | 核心未啟用 CAN；vcan 需 CAP_NET_ADMIN |
| Bluetooth HCI | errno=97 EAFNOSUPPORT | 無藍牙硬體，/sys/class/bluetooth 不存在 |
| BlueZ system dbus | 連不上 | /run/dbus 無 system_bus_socket |

## 模組

- `Proto.Nft`：NFNL 探測 + `nft -j list ruleset` JSON 解析子集
  （table/chain/rule 名稱層級，expr 不解析）。定理 1 條。
- `Proto.WireGuard`：genl family 解析、`wg show all dump` TSV 解析
  （private key 不保存）、WG_CMD_GET_DEVICE nlattr TLV 解析
  （合成樣本驗證）。定理 2 條。
- `Proto.Wifi`：nl80211 family 探測、`iw dev` / `iw scan` 輸出解析子集。
  定理 2 條。
- `Proto.Can`：PF_CAN 探測、struct can_frame 編解碼（標準/擴展/RTR）、
  candump 行解析。定理 3 條。
- `Proto.Bluetooth`：HCI 探測、BlueZ dbus 列舉嘗試（複用 Svc.Dbus）、
  MAC 解析/格式化、UUID 短碼展開、bluetoothctl show/devices 解析。
  定理 2 條。
- `proto/c/leanux_proto_shim.c`：socket 探測 + genetlink
  CTRL_CMD_GETFAMILY（`leanux_proto_` 前綴）。

## 測試

`sh proto/tests/run-net2.sh`：Net2Check **8/8 passed** + 上表探測輸出。
（手動編譯模組，因 Proto.lean 總入口由整合者維護；連結需 proto shim
+ sandbox/sys/net shim——Bluetooth 經 Svc.Dbus 依賴後三者。）

## 限制

- 全部唯讀/探測：不寫 nft 規則、不建 WG 裝置、不觸發掃描、不送 CAN 幀、
  不做 BT 配對。
- nft JSON 只解析名稱層級；WG peer attrs 未解析（只 device 層）；
  iw scan 只取 BSS/SSID/signal/freq。
- 真實裝置路徑（有 WG/WiFi/CAN/BT 硬體與權限時）未驗證。

## 父層整合需求

- `proto/Proto.lean` 加 import 五模組（或由整合者統一）。
- lakefile：proto shim target（`sh proto/build.sh` →
  `proto/build/leanux_proto_shim.o`）加入 leanux exe moreLinkObjs；
  Bluetooth 依賴 Svc.Dbus（sandbox/sys/net shim 已在連結清單）。
- `.gitignore` 加 `proto/build/`（若尚未）。
