# 12 網路協定：DHCP / DNS / MQTT / BGP / OSPF

v1.4 的 `proto/` 層是純 Lean 協定編解碼 + server 群，建在
Net socket 之上。協定邏輯（`handle`/`answerQuery`/`fsmStep`）
都是純函數，server 只是收送迴圈。

## 服務型協定

| 模組 | 內容 | 入口 |
|---|---|---|
| `Proto.Dhcp` | DISCOVER/OFFER/REQUEST/ACK/NAK/RELEASE、租約表 | `Dhcp.serveUdp cfg host port` |
| `Proto.Dns` | 權威 A/AAAA/CNAME/MX/TXT、NXDOMAIN/NODATA、轉發 | `Dns.serveUdp zone host port` |
| `Proto.Ntp` | NTP server/client（stratum 2） | `Ntp.serveUdp host port` |
| `Proto.Tftp` | RRQ/WRQ、512-byte block/ack、穿越防護 | `Tftp.serveUdp root host port` |
| `Proto.Syslog` | RFC3164/5424 解析、落地檔案 | `Syslog.serveUdp host port file` |
| `Proto.Mqtt` | MQTT 3.1.1 broker：QoS0-1、+/# 萬用、retained | `Mqtt.serve host port` |

```lean
import Proto.Dhcp
import Proto.Dns
open Proto

-- DHCP：位址池設定（預設 192.168.1.100–199）
def dhcpMain : IO Unit := do
  let leases ← Dhcp.serveUdp {} "0.0.0.0" 67   -- 綁 67 需權限
  IO.println (repr leases)

-- DNS：靜態 zone
def zone : Dns.Zone := [
  { name := "www.example.com", rtype := Dns.TYPE_A,
    rdata := Dns.aData "93.184.216.34" },
  { name := "alias.example.com", rtype := Dns.TYPE_CNAME,
    rdata := Dns.nameData "www.example.com" },
  { name := "example.com", rtype := Dns.TYPE_TXT,
    rdata := Dns.txtData "hello-leanux" } ]

def dnsMain : IO Unit :=
  Dns.serveUdp zone "127.0.0.1" 5353
  -- zone 查無時可給 upstream := some ("8.8.8.8", 53) 轉發
```

純函數核心可直接測：`Dhcp.handle cfg leases msg` 回
（新租約表, 回覆?）；`Dns.answerQuery zone query` 處理 CNAME
追蹤、NXDOMAIN、NODATA。

**UDP 限制**：VM sandbox 擋 `sendto`，回覆採「SO_REUSEADDR
重綁同 port + connect + send」技巧（`Dhcp.udpReply`），來源
port 維持 server port；TFTP 因此 TID = 主 port（多數 client
相容）。一般 Linux 可改回標準路徑。
測試 `sh proto/tests/run.sh`：純函數 11/11 + python client 冒煙
+ dig 對照 + mosquitto 互通。
限制：DHCP 單池無 relay/租約不持久化；DNS 無 DNSSEC/EDNS/TCP；
MQTT 無 QoS2/認證/遺囑、session 不持久化。

## 路由協定學習版：BGP / OSPF

```lean
import Proto.Bgp
import Proto.Ospf
open Proto

-- BGP FSM 純函數：Idle→Connect→OpenSent→OpenConfirm→Established
#check Bgp.fsmStep
-- Best path：LOCAL_PREF > AS_PATH 長度 > ORIGIN > MED > peer
#check Bgp.bestPath
-- 接受一個 peer 完成 OPEN/KEEPALIVE/UPDATE 交換（冒煙用）
#check Bgp.serveOnce
-- OSPF 鄰居狀態機 + SPF Dijkstra
#check Ospf.nbrStep
#check Ospf.spf
```

- BGP-4：OPEN/UPDATE/KEEPALIVE/NOTIFICATION 編解碼、path
  attributes（ORIGIN/AS_PATH/NEXT_HOP/MED/LOCAL_PREF，未知保留
  raw）、`encodeRouteInstall` 產生 rtnetlink RTM_NEWROUTE 位元組
- OSPFv2：Hello/DBD/LSR/LSU/LSAck、IP checksum + LSA Fletcher、
  router/network/summary LSA、`graphOf` 建圖 + `spf` 最短路徑

測試 `sh proto/tests/run-route.sh`：18/18 + python 假 BGP peer
雙向宣告。**誠實標示**：未與 bird2/frr 對照（VM 無
CAP_NET_ADMIN/raw socket）；`installRoute` 因權限回 error
未送出；OSPF 不接 IP proto 89、無 DR/BDR 完整選舉與
LSA aging/flooding——這是學習版，不是完整 daemon。

## Net2：nftables / WireGuard / WiFi / CAN / Bluetooth

權限實測優先，解析層純 Lean + 定理：`Proto.Nft`
（`nft -j` JSON 名稱層級）、`Proto.WireGuard`（`wg show dump`
TSV、genl TLV）、`Proto.Wifi`（nl80211、`iw dev/scan` 解析）、
`Proto.Can`（can_frame 編解碼、candump 解析）、
`Proto.Bluetooth`（BlueZ dbus、MAC/UUID、bluetoothctl 解析）。
VM 實測多數被擋（nft EPERM、WG family 不存在、CAN/BT
EAFNOSUPPORT、nl80211 family 已註冊但無裝置），全部唯讀/探測，
不寫規則、不建裝置、不配對。測試 `sh proto/tests/run-net2.sh`
（8/8 + 探測輸出）。

---

上一章 [11 核心介面](11-kern.md)；下一章
[13 系統管理](13-admin.md)；細節見 `proto/README*.md`。
