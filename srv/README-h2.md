# Srv.H2 — HTTP/2 子集（h2c + HTTP/2 over TLS）

leanux v0.6。`srv/Srv/H2.lean`：純 Lean frame 層 + HPACK + stream 多工，
請求組裝成 `Srv.Request`（version = "HTTP/2"）交 handler，與 HTTP/1.1 同型別。

```lean
import Srv.H2
def main : IO Nat :=
  Srv.serveH2c 8080 (fun req => return Srv.Response.text 200 s!"hello {req.target}\n")
```

## HTTP/2 over TLS（v0.9）

`Srv.serveH2Tls` / `Srv.bindH2Tls`（srv/Srv/Tls.lean）：ALPN 廣告
`["h2", "http/1.1"]`（server 偏好 h2），handshake 後依協商結果分流——
h2 走 H2 frame 層、http/1.1（或無 ALPN）走既有 HTTP/1.1 解析，
**同 port 雙協定、同一 handler**。H2.Conn 送出已抽象化為 `sendFn`：
h2c 直接 socket sendAll，TLS 版 frame 排入佇列經 SSL_write 送出
（非阻塞 WANT_READ/WANT_WRITE 狀態機沿用 TlsServer.run）。

```lean
import Srv.Tls
def main : IO Nat :=
  Srv.serveH2Tls { certFile := "cert.pem", keyFile := "key.pem", port := 8443 }
    (fun req => return Srv.Response.text 200 s!"hello {req.target} {req.version}\n")
-- curl --http2 -k https://127.0.0.1:8443/  與  curl --http1.1 -k 同 port 皆可
```

亦可直接 `serveTls { cfg with alpn := ["h2", "http/1.1"] }`，效果相同；
alpn 不含 "h2" 時維持純 HTTP/1.1（TlsCheck 預設行為不變）。

驗證（2026-12-17，VM，`sh srv/tests/run-h2tls.sh bench`，全 PASS）：

- openssl s_client ALPN：`h2`→h2、`http/1.1`→http/1.1、`h2,http/1.1`→h2
- curl --http2（body、http_version=2、handler 見 version="HTTP/2"、POST echo）
  與 curl --http1.1（version=1.1）同 port 皆通
- nghttp -y -v https：:status 200、body 正確
- python h2+ssl：ALPN=h2、TLSv1.3、4 stream 多工 + /big 200,000 bytes 全 PASS
- h2load https（-n 20000 -c 10 -m 10，loopback）：**12,477 / 17,933 req/s**
  兩輪（20000/20000 succeeded）。同機同條件對照：leanux h2c 15,767 req/s
  （v0.6 安靜時 49,871，VM 平行負載影響大）、nginx h2 ssl 12,494 req/s
  （且 nginx 預設每連線 1000 requests 上限使 h2load 計 10000 failed）。
  結論：目前瓶頸是 VM CPU/負載，TLS 加密非主因；數字僅供量級參考。
- 回歸：H2Check 20/20（run-h2.sh）；TlsCheck 功能驗證通過
  （注意：Tls.lean 現 import Srv.H2，run-tls.sh 手動編譯清單需加 H2 模組
  並連結 Srv/H2.c，父層整合時一併更新）

## 支援範圍

- h2c prior-knowledge 明文（client preface 驗證）；HTTP/2 over TLS 見上節（v0.9）
- Frame：SETTINGS（含 ACK、INITIAL_WINDOW_SIZE delta 套用到既有 stream、
  MAX_FRAME_SIZE）、HEADERS（含 padding/priority 欄位解析、CONTINUATION
  header block fragment 累積、trailers）、DATA（含 padding）、PING/ACK、
  GOAWAY、RST_STREAM、WINDOW_UPDATE、PRIORITY（忽略）、未知 frame 忽略、
  PUSH_PROMISE 回 GOAWAY
- HPACK：靜態表 61 項、動態表（插入/逐出/dynamic table size update）、
  prefix 整數、indexed / literal（incremental、without、never）、
  **Huffman 解碼完整支援**（RFC 7541 附錄 B 全表，含 padding/EOS 驗證）；
  回應編碼用 literal without indexing（:status 常見值 indexed），不 Huffman
- Stream 多工：單連線多 stream 並行組裝，handler 依 END_STREAM 順序同步執行
- Flow control：送出尊重 conn/stream window 與 peer MAX_FRAME_SIZE，
  pending DATA 在 WINDOW_UPDATE 後續送；接收立即以 WINDOW_UPDATE 補充
  （conn 初始 +1MB、stream INITIAL_WINDOW_SIZE 1MB）
- 傳輸：Net.Epoll LT 多連線、單執行緒；連線 socket 阻塞式 sendAll

## 驗證（2026-12-17，VM）

`sh srv/tests/run-h2.sh`：

- H2Check **20/20**：frame 往返、HPACK int、RFC 7541 附錄 C.3/C.4/C.6
  向量（含 Huffman 與動態表大小）、編碼往返、動態表逐出
- python `h2` 函式庫多 stream 冒煙：4 stream 同連線（2 GET、POST echo、
  GET /big 200,000 bytes flow-control 分段）全 PASS
- `nghttp -v http://127.0.0.1:18081/`：:status 200、body 正確
- h2load benchmark（-n 20000 -c 10 -m 10，loopback，13-byte body）：
  **49,871 req/s**，20000/20000 succeeded，0 failed

## 限制

- 無 server push、無優先級排程（PRIORITY frame 忽略）
- h2c upgrade（HTTP/1.1 Upgrade: h2c）未支援；TLS 版單執行緒、無多 worker、
  無 0-RTT/mTLS（同 Srv.Tls 限制）；h2 連線 maxRequests 以已回應 stream 計
- handler 同步執行於事件迴圈；慢 client 阻塞 sendAll 時卡住其他連線
- 回應 file body 讀檔送出（無 sendfile 路徑）；HEADERS 回應不分段
  （header block 超過 peer MAX_FRAME_SIZE 時未切 CONTINUATION）
- MAX_CONCURRENT_STREAMS 宣告 100 但未強制；stream id 順序/奇偶未嚴格驗證
- HPACK 動態表上限固定 4096（SETTINGS_HEADER_TABLE_SIZE 宣告未送，
  對方 size update 超過 4096 回錯誤）
