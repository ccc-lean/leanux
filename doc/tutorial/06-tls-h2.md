# 06 TLS 與 HTTP/2

## HTTPS：Srv.Tls

OpenSSL shim + epoll 狀態機，handler 與明文 `Srv.serve` 同型別
（`Request → IO Response`），Web 框架可直接接。

```lean
import Srv.Tls

def main : IO Unit := do
  let cfg : Srv.TlsConfig :=
    { certFile := "cert.pem", keyFile := "key.pem", port := 8443 }
  let _ ← Srv.serveTls cfg fun req =>
    return Srv.Response.html "<h1>Hello Lean TLS</h1>\n"
```

自簽憑證（測試用）：

```sh
openssl req -x509 -newkey rsa:2048 -nodes -days 365 \
  -keyout key.pem -out cert.pem -subj "/CN=localhost" \
  -addext "subjectAltName=DNS:localhost,IP:127.0.0.1"
curl -k https://127.0.0.1:8443/
```

設計要點：

- 每連線狀態機處理 SSL_accept/read/write 的 WANT_READ/WANT_WRITE，
  epoll interest 依等待方向切換；keep-alive/pipelining/idle timeout
  比照 Srv.Server
- 最低 TLS 1.2、關 compression、server cipher preference；
  實測協商 TLS 1.3 / TLS_AES_256_GCM_SHA384
- ALPN：`TlsConfig.alpn` 預設 `["http/1.1"]`，只廣告實際支援的協定
- SNI 子集：`sniCerts` 依 hostname 切換憑證
- 檔案 body 讀入記憶體（TLS 無法 sendfile）；kTLS 僅探測
  （`Srv.ktlsProbe`），VM 核心無 tls ULP 模組未實作資料路徑

Benchmark（wrk loopback）：leanux TLS ~31.5k RPS，約 nginx ssl
0.74 倍，與明文版比例相近。限制：單執行緒（無 TLS 多 worker）、
無 mTLS/OCSP/0-RTT。測試：`sh srv/tests/run-tls.sh bench`。

## HTTP/2：Srv.H2（h2c）

純 Lean frame 層 + HPACK + stream 多工，請求組裝成同一個
`Srv.Request`（version = "HTTP/2"）交 handler：

```lean
import Srv.H2
def main : IO Nat :=
  Srv.serveH2c 8080 (fun req => return Srv.Response.text 200 s!"hello {req.target}\n")
```

支援：h2c prior-knowledge 明文、SETTINGS/HEADERS/DATA/PING/
GOAWAY/RST_STREAM/WINDOW_UPDATE、CONTINUATION 累積、trailers；
HPACK 靜態表 61 項 + 動態表 + **Huffman 解碼完整支援**
（RFC 7541 附錄 B 全表）；flow control 雙向尊重視窗。

驗證：H2Check 20/20（含 RFC 7541 附錄 C 向量）、python h2 多
stream 冒煙、nghttp 實測、h2load **49,871 req/s**（loopback）。

限制：無 server push/優先級、無 TLS ALPN h2（與 TLS 整合規劃
v0.9）、無 h2c upgrade、handler 同步、慢 client 阻塞 sendAll
會卡事件迴圈。測試：`sh srv/tests/run-h2.sh`。
