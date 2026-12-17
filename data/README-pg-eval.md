# PostgreSQL wire protocol 評估（leanux v1.1）

結論先行：**建議純 Lean 實作**（比照 Redis client 複用 Net.Socket），
libpq shim 只在需要完整型別/複寫/SSL 驗證時才值得。理由與證據如下。

## 實測原型（2026-12-17，VM）

- `apt install postgresql`（16.16）成功；root 不能跑 server，
  以 `postgres` 使用者 initdb（trust auth）+ pg_ctl 起在 127.0.0.1:15432。
- 以 python 手寫 wire protocol 原型驗證（約 40 行）：
  - StartupMessage（protocol 196608，user/database）→
    AuthenticationOk(R) + ParameterStatus(S)×14 + BackendKeyData(K)
    + ReadyForQuery(Z, 'I')
  - Simple Query(Q) `select 1+1, 'lean'` →
    RowDescription(T, 欄位名/OID 23 int4、25 text) + DataRow(D) +
    CommandComplete(C "SELECT 1") + ReadyForQuery
  - Extended Query：Parse(P)/Bind(B, 參數 "32" text 格式)/
    Describe(D)/Execute(E)/Sync(S) → ParseComplete(1)/BindComplete(2)/
    RowDescription/DataRow("42")/CommandComplete/ReadyForQuery
- 三條路徑一次全通，訊息框架只有「1 byte 型別 + int32 長度 + body」
  （Startup 例外：無型別 byte），big-endian。

## 各部分難度

| 部分 | 內容 | 難度 |
|---|---|---|
| 訊息框架 | 型別 byte + 長度 + body，串流切分 | 低（比 RESP 簡單） |
| Startup | 參數 key\0value\0、ParameterStatus 收集 | 低 |
| Auth: trust/cleartext | 直接回密碼 | 低 |
| Auth: MD5 | md5(md5(pw+user)+salt)，需 MD5 實作 | 中（tools 已有純 Lean MD5 可複用） |
| Auth: SCRAM-SHA-256 | PG 預設；SASL 交換、PBKDF2-HMAC-SHA256、channel binding | 高（需 SHA-256+HMAC+PBKDF2；tools 有 SHA-256，HMAC/PBKDF2 需新寫，約 150 行） |
| Simple Query | 多語句、結果集串流、ErrorResponse 欄位解析 | 低–中 |
| Extended Query | Parse/Bind/Describe/Execute、prepared statement、portal、參數格式 | 中 |
| 型別系統 | text 格式全型別可先通；binary 格式逐型別編解碼（int/float/timestamp/numeric/array/jsonb…） | 中–高（text 先行可避開大半） |
| COPY | CopyIn/CopyOut 子協定 | 中 |
| LISTEN/NOTIFY | NotificationResponse 非同步訊息 | 低（訊息迴圈本來就要處理） |
| SSL/TLS | SSLRequest 升級，複用 srv OpenSSL shim | 中 |
| Cancel request | BackendKeyData + 另開連線送 CancelRequest | 低 |
| 複寫協定 | walsender、邏輯複寫 | 高（不在範圍） |

## 工程量估計（純 Lean）

- v1（trust/md5 + simple/extended query + text 型別 + 參數綁定）：約 500–700 行
- SCRAM-SHA-256：+200 行（含 HMAC/PBKDF2）
- binary 型別子集（int2/4/8、float、bool、timestamp、bytea、numeric）：+300 行
- COPY + NOTIFY + cancel：+200 行
- 測試：對真 postgres（自起，trust+md5+scram 三種 auth 各一組）

## 純 Lean vs libpq shim

| 面向 | 純 Lean | libpq shim |
|---|---|---|
| 依賴 | 無（Net.Socket 即可） | libpq-dev + 連結 -lpq |
| 型別 | text 先行，binary 逐型別補 | PQgetvalue 同樣 text 為主，binary 仍要自己解 |
| Auth | SCRAM 要自己寫 | 內建 |
| SSL | 複用自家 TLS shim | 內建（sslmode 全套） |
| 可證明性 | 訊息編解碼純函數可加定理（比照 RESP/dbus） | 黑箱 |
| 風險 | 協定細節（錯誤恢復、Sync 語意）要自己踩 | API 穩定、文件齊 |

建議路線：純 Lean v1 先行（trust/md5、simple+extended、text 型別），
SCRAM 第二步；libpq 只在使用者需要 sslmode=verify-full 或複寫時再評估。
與 SQLite（平行工作）分工：SQLite 本機嵌入、PG 網路服務，API 形狀
（query/參數/列）盡量一致。
