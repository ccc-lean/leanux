# Proto — 網路服務 server 群（leanux v1.4）

純 Lean 協定編解碼 + server，建在 Net socket 之上。

| 模組 | 內容 |
|---|---|
| `Proto.Dhcp` | DHCP server 子集：DISCOVER/OFFER/REQUEST/ACK/NAK/RELEASE、租約表、選項 |
| `Proto.Dns` | DNS 權威 server：A/AAAA/CNAME（追蹤）/MX/TXT 靜態 zone、NXDOMAIN/NODATA、壓縮指標解析、遞迴轉發子集 |
| `Proto.Ntp` | NTP server/client 子集（stratum 2、1900 epoch 時間戳） |
| `Proto.Tftp` | TFTP server：RRQ/WRQ、512-byte block/ack、路徑穿越防護 |
| `Proto.Syslog` | syslog server：RFC3164/5424 子集解析、落地檔案 |
| `Proto.Mqtt` | MQTT 3.1.1 broker 子集：CONNECT/PUBLISH QoS0-1/SUBSCRIBE/PING、topic +/# 萬用、retained |

## UDP 限制（VM sandbox）

sandbox 擋 `sendto` syscall（EPERM，實測）。UDP server 回覆採
「SO_REUSEADDR 重綁同 port + connect 對端 + send」技巧（`Dhcp.udpReply`），
來源 port 維持 server port，connected client 可正常收到。
TFTP 因此由主 port 回覆（TID = 主 port，非標準換 TID；多數 client 相容）。
一般 Linux 上 sendto 可用時可改回標準路徑。

## 測試

`sh proto/tests/run.sh`：純函數 11/11 + python client 冒煙
（DHCP OFFER/ACK、NTP、syslog 落地、TFTP RRQ 1600B/WRQ 700B、
MQTT QoS1 轉發/PING）+ dig 對照（A/CNAME/TXT）+
mosquitto_pub/sub 互通（若有安裝）。

## 限制

- DHCP：單池、無 relay/option 82、租約不持久化、廣播需自行綁 0.0.0.0:67（需權限）
- DNS：zone 靜態、無 DNSSEC/EDNS/TCP、轉發無快取、編碼僅 question 名稱壓縮
- NTP：時間來源 `date` 指令、無認證/閏秒處理、stratum 固定 2
- TFTP：octet 模式、無 blksize 選項協商、無逾時重送、TID = 主 port
- Syslog：3164/5424 子集、無 TLS/TCP、structured data 略過
- MQTT：QoS2 未支援、轉發降 QoS0、無認證/ACL/遺囑、session 不持久化、
  keepalive 未強制斷線
