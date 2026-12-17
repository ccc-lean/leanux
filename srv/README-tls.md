# Srv.Tls — HTTPS server（v0.6）

OpenSSL shim + epoll 事件迴圈的 HTTPS/1.1 server。handler 與 `Srv.serve`
相同（`Request → IO Response`），Web 框架可直接接（`Web.Response.body`
即 `Srv.Body`，轉換三行）。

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
```

## 檔案

| 檔案 | 內容 |
|---|---|
| `Srv/Tls.lean` | `TlsConfig`、`bindTls`/`TlsServer.run`/`serveTls`、epoll 狀態機 |
| `c/leanux_tls_shim.c` | OpenSSL 薄層（`leanux_tls_` 前綴）：ctx/ALPN/SNI、非阻塞 handshake/read/write/shutdown、kTLS 探測 |
| `build-tls.sh` | 建 shim → `build/leanux_tls_shim.o`（連結加 `-lssl -lcrypto`） |
| `tests/TlsCheck.lean` + `tests/run-tls.sh` | 測試程式與腳本（`bench` 參數加跑 wrk） |

## 設計

- **epoll 整合**：單執行緒事件迴圈（level-triggered；TLS record 部分到達
  與 SSL 內部 pending 資料使 LT 較不易漏事件），每連線狀態機處理
  `SSL_accept`/`SSL_read`/`SSL_write` 的 WANT_READ/WANT_WRITE，
  epoll interest 依等待方向切換 EPOLLIN/EPOLLOUT。keep-alive、pipelining、
  idle timeout、maxRequests、handler 例外回 500，皆比照 `Srv.Server`。
- **TLS 設定**：最低 TLS 1.2、關 compression、server cipher preference、
  session cache（server 模式）。實測協商 TLS 1.3 / TLS_AES_256_GCM_SHA384。
- **ALPN**：`TlsConfig.alpn` 為 server 偏好順序，預設 `["http/1.1"]`。
  只應廣告實際支援的協定——handler 是 HTTP/1.1，HTTP/2 層整合前不要加 `"h2"`。
  測試中 client 廣告 `h2,http/1.1`，server 正確選 `http/1.1`。
- **SNI 子集**：`TlsConfig.sniCerts : List (hostname × cert × key)`，
  client servername 命中時切換 SSL_CTX（換憑證）；未命中用預設憑證。
- **檔案 body**：TLS 需加密，無法 sendfile，改讀入記憶體送出
  （靜態大檔效能不如明文版，誠實標示）。
- **kTLS**：僅探測。VM 實測 `setsockopt(TCP_ULP, "tls")` 回 ENOENT
  （核心未載入/未建 tls ULP 模組，kernel 7.0.0-57-generic），
  故未實作 kTLS 資料路徑；`Srv.ktlsProbe` 可在目標機檢查。

## 測試（`sh srv/tests/run-tls.sh bench`，全 PASS）

openssl 產生自簽憑證起 server 後驗證：`GET /`、`GET /hello`、
`POST /echo`、404、keep-alive 兩請求、明文 HTTP 打 TLS port 被拒、
`openssl s_client` 確認 TLSv1.3 + ALPN http/1.1 + TLS cipher。

## Benchmark（wrk -t2 -c16 -d5s loopback，自簽憑證，/hello 13 bytes）

三輪（期間有平行編譯工作，數字波動大，取範圍）：

| server | RPS |
|---|---|
| leanux TLS | 22,204 / 22,789 / 31,544 |
| nginx ssl（1 worker） | 16,324 / 39,808 / 42,536 |

誠實解讀：機器忙碌時兩者都大幅波動（nginx 首輪 16k 為異常低值）；
較安靜的第三輪 leanux 約 nginx 的 0.74 倍，與明文版比例相近。
TLS 加密本身（AES-GCM）非瓶頸，主要成本仍在事件迴圈與 Lean handler 路徑。

## 連結注意

`leanc` 連結路徑含 Lean toolchain 自帶的靜態 `libssl.a`/`libcrypto.a`
（實測 runtime OpenSSL 3.6.0），`-lssl -lcrypto` 會優先取用；
shim 只用 OpenSSL 3.0 headers 的穩定 API 子集，版本差異無礙。
lakefile 整合需：tlsShimO target（跑 `sh srv/build-tls.sh`）+
`moreLinkObjs` 加 tlsShimO + `moreLinkArgs` 加 `-lssl -lcrypto`，
且 `Srv.lean` 加 `import Srv.Tls`。

## 限制

- 單執行緒事件迴圈（無多 worker 版；`serveWorkers` 尚未支援 TLS）
- 無 client 憑證驗證（mTLS）、無 OCSP stapling、無 early data (0-RTT)
- close_notify 為 best effort（送出後不等 peer 回應即關閉，避免阻塞迴圈）
- registry 上限：64 個 ctx、4096 條同時連線；單執行緒使用不加鎖
