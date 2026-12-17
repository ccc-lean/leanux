# 安全稽核（v1.0 穩定化，2026-12-17）

範圍：srv/ + web/。回歸測試 `tests/security/SecurityCheck.lean`
（`sh tests/security/run.sh`，42/42）。以下「修」= 本輪已修正並有
回歸測試；「驗」= 檢查後無問題，記錄驗證方式。

## 路徑穿越（Srv.Static / Web.static）

- 驗：`../`、`%2e%2e`、`..%2f`、`%2e%2e%2f` 解碼後 `..` 區段拒絕 403；
  雙重編碼 `%252e%252e` 只解一層、落到字面檔名 404，不穿越。
- **修：symlink 逃逸**。原實作只擋 `..` 區段，root 內 symlink 指向
  外部可讀任意檔。新增 `canonicalize`（逐段 lstat/readlink 解析，
  深度上限 40），正規化後不在 root 之下回 403。檔案與目錄
  symlink 兩種逃逸皆有測試。
- **修：`%00`/控制字元**。解碼後路徑含 NUL/控制字元拒絕 403
  （防 C 字串截斷）。
- 驗：反斜線在 Linux 非路徑分隔符，`..\` 不構成穿越，未特別處理。

## 請求走私（Srv.Http.parseRequest）

- **修：CL + TE 同時出現**原以 chunked 為準忽略 CL（CL.TE 走私面）
  → 直接拒絕。
- **修：重複 Content-Length**原取第一個 → 拒絕。
- **修：Transfer-Encoding** 原只要含 "chunked" 子串即接受
  （`gzip, chunked`、混淆寫法）→ 只接受恰好 `chunked`，
  重複 TE 拒絕。
- **修：header 行**原無冒號行被當空值 header、obs-fold 被接受、
  名稱含空白（`Host :`）被 trim 接受 → 全部拒絕；method 須 token、
  target/header 值不得含控制字元、版本只接受 HTTP/1.0 與 1.1。
- **修：CL 非純數字**（`5x` 等）拒絕；chunk 資料後缺 CRLF 拒絕。
- **修：response splitting**。`renderHead` 剔除 header 名/值中的
  CR/LF。

## Slowloris / 資源上限

- **修：HTTP server** 原只有 idle timeout（逐 byte 滴入可無限持有
  連線）→ 新增 `Config.headerTimeoutMs`（預設 30s，未完成 request
  自首 byte 起的絕對期限）與 `Config.maxConns`（預設 4096）。
- **修：chunked body** 原累積完整才查上限（無限 chunk 撐爆記憶體）
  → 解碼途中檢查 `maxBodyBytes`；chunk-size 行上限 8KB；
  `parseRequest` 總緩衝上限 header+body+64KB。
- **修：RESP** bulk 宣告上限 512MB、array 上限 1M（原巨大 array
  長度會讓迴圈空轉 `len` 次）、單行上限 64KB、負長度只允許 -1；
  cache server 連線上限 10000、單連線 inBuf 上限 64MB。
- **修：HPACK bomb** header list 上限 256 欄位 / 64KB
  （原少量 indexed 欄位可展開成任意大清單）；動態表本身原已有
  4096 上限與逐出（驗）。
- **修：H2** 宣告 frame 長度 >16384（我方 SETTINGS）立即 GOAWAY
  不等資料；CONTINUATION 累積上限 64KB；stream body 上限 16MB
  （原視窗即時補充可無限灌入）；強制 MAX_CONCURRENT_STREAMS=100
  （原只宣告未強制，超額回 RST_STREAM REFUSED_STREAM）。
- **修：WebSocket** 單 frame/組裝訊息上限 16MB；client frame
  未遮罩拒絕（RFC 6455 §5.1）。
- **修：multipart** part 數上限 1000。
- 驗：HTTP header 64KB、body 16MB 上限原已存在（`Config` 可調）。

## Session / Cookie / JWT（Web）

- **修：session id 可預測**原 `s{monoMs}-{counter}` → `/dev/urandom`
  16 bytes hex（`Web.newSessionId`）。
- **修：session fixation**原接受任意 client 自帶 sid → 記憶體版
  未知 sid 重新發放；Cache 版格式不符重新發放。
- **修：cookie 屬性** `withCookie` 加 `SameSite=Lax`（原只有
  HttpOnly）；name/value 剔除 `;`/空白/CR/LF 防注入。
  未加 `Secure`：框架同時服務 HTTP，強制 Secure 會讓本機開發
  session 失效；TLS 部署者應自行覆寫（已知取捨，記錄於此）。
- **修：JWT** 驗證 `alg` 恰為 HS256（防 alg 混淆）、簽名常數時間
  比對。`exp` 仍由呼叫端檢查（原文件已標示）。

## UTF-8 panic（fuzz 發現）

- **修**：srv/web 全部 `String.fromUTF8!` 對不可信輸入改
  `fromUTF8?`（見 `tests/fuzz/README.md`）。svc Dbus 與 tools tar
  尚有同型問題，超出本輪修正範圍，已記錄待修。

## 未涵蓋 / 已知限制

- TLS 層（Srv.Tls）未做專項稽核（OpenSSL 設定：最低 TLS 1.2、
  關 compression 原已設定）。
- Cache server 無認證（Redis 預設亦然），部署須綁 loopback/內網。
- handler 同步執行於事件迴圈：慢 handler 阻塞全連線（架構限制，
  非本輪範圍）。
