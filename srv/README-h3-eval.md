# HTTP/3 / QUIC 可行性評估（leanux v0.9）

結論先行：**技術可行，但不建議現在做**。工程量約為 HTTP/2 子集的
3–5 倍，主要成本不在 HTTP/3 frame 層，而在 QUIC 傳輸層本身；
且 VM 環境有兩個實測障礙（見下）。建議排 v1.2 之後，待 io_uring
實機驗證與多 worker 成熟後，以 ngtcp2+nghttp3 shim 路線試作。

## HTTP/3 需要什麼

HTTP/3 = QUIC（RFC 9000，UDP 之上的加密傳輸：TLS 1.3 握手整合、
stream 多工、flow control、loss recovery、congestion control、
connection migration）+ QPACK（RFC 9204，HPACK 的亂序版）+
HTTP/3 frame 層（RFC 9114，本身不難，類似 H2 frame）。

三條路線：

| 路線 | 內容 | 工程量 | 風險 |
|---|---|---|---|
| A. 純 Lean QUIC | 自寫 QUIC+TLS1.3 key schedule+QPACK | 極大（數千行，密碼學正確性/互通性除錯地獄） | 高：擁塞控制與 loss recovery 做不好比 TCP 還慢 |
| B. C shim 綁成熟函式庫 | ngtcp2（QUIC）+ nghttp3（H3/QPACK），Lean 只接 stream/request 抽象 | 中（shim 500–800 行 + Lean 200–300 行） | 中：callback 驅動模型與 epoll 迴圈整合、版本相依 |
| C. OpenSSL QUIC | OpenSSL 3.5+ 有 QUIC server API | 中 | 本機 OpenSSL 3.0.13 無 QUIC（3.2 僅 client、3.5 才 server），需升級/自建 OpenSSL，部署成本高 |

其他函式庫：quiche（Cloudflare，Rust，C API 可綁，但需 Rust 工具鏈，
VM 目前無 cargo）；msquic（C，龐大）；lsquic（C，授權/建置較複雜）。

## 本機環境實測條件（2026-12-17）

- OpenSSL **3.0.13**：無 QUIC API（路線 C 不通，除非自建 OpenSSL 3.5+）。
- apt 有 `libngtcp2-dev` 0.12.1 與 `libnghttp3-dev` 0.8.0（Ubuntu 24.04）：
  路線 B 依賴可裝；但版本偏舊，ngtcp2 0.12 的 crypto backend 需
  OpenSSL QUIC TLS 介面（quictls fork）或 GnuTLS/wolfSSL——
  **與系統 OpenSSL 3.0 的相容性需先 spike 驗證**，這是最大未知數。
  （ngtcp2 後版改用 OpenSSL 3.5 原生 QUIC TLS API。）
- **UDP 限制**：VM sandbox 擋 `sendto` syscall（v0.2 已實測，
  UDP 回覆需 connect+send 繞道）。QUIC server 需對任意 client 位址
  sendto/recvfrom，connect 繞道無法處理多 client 與 migration——
  **在本 VM 可能根本跑不起來**，需先做 UDP sendto spike 確認；
  若被擋，開發/驗證只能在 Mac 或實機 Linux，違反目前雲端開發節奏。
- 驗證工具：curl 本機版無 HTTP/3（nghttp2 有、nghttp3 無）；
  需自建 curl+ngtcp2 或用 python aioquic（pip 可裝）/ nghttp3 的
  h3 client 範例。h2load 不支援 h3（nghttp2 的 h2load 無 QUIC）。

## 工程量估計（路線 B，假設 spike 通過）

1. Spike（0.5 版）：UDP sendto 可用性、ngtcp2+系統 OpenSSL 相容性、
   aioquic client 互通最小 echo。任一不過即停。
2. Shim + Lean 整合（1 版）：UDP socket + ngtcp2 conn callback
   （握手、stream 資料、ACK/timer 驅動——QUIC 需精確定時器，
   與現有 epoll 200ms tick 需改 timerfd 或縮短 timeout）、
   nghttp3 request 組裝成 Srv.Request、Alt-Svc 廣告、0-RTT 先不做。
3. 驗證/benchmark（0.5 版）：aioquic 多 stream、loss 模擬（tc netem，
   權限未驗）、與 nginx QUIC 對照（nginx-light 無 http_v3，需自建）。

合計約 2 版，且效能收益在 loopback/低延遲環境通常不明顯
（HTTP/3 優勢在高 RTT/丟包與連線遷移）；leanux 現有 h2+tls
瓶頸是 CPU 而非協定往返，H3 不會解決目前的 RPS 差距。

## 建議

- **v0.9–v1.1 不做 H3**；優先序讓給 WebSocket、型別化路由、
  多 worker TLS、io_uring 實機驗證。
- 若要試：先做 spike 三項（UDP sendto、ngtcp2 相容、aioquic 互通），
  全過才排版；路線 B（ngtcp2+nghttp3 shim），不自寫 QUIC。
- 純 Lean 部分可先行的是 QPACK 編解碼（與 HPACK 共用 Huffman 表），
  作為定理/教學材料，但無傳輸層配合只是孤島，不建議單獨排。
