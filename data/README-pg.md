# Data.Pg — PostgreSQL client（純 Lean wire protocol）

不依賴 libpq。訊息框架直接以 `Net.Socket` 實作；API 形狀比照
`Data.Sqlite`（`withConn`/`query`/`execute`/`exec`/`transaction`，
參數 `$1,$2…` 經 Bind 傳入防注入）。

```lean
import Data.Pg
open Data

def main : IO Unit :=
  Pg.withConn { user := "postgres", database := "postgres",
                password := "secret" } fun conn => do
    conn.exec "CREATE TABLE IF NOT EXISTS todo (id serial PRIMARY KEY, title text)"
    let _ ← conn.execute "INSERT INTO todo (title) VALUES ($1)" #[.text "買牛奶"]
    let rows ← conn.query "SELECT id, title FROM todo WHERE id > $1" #[.int 0]
    for row in rows do
      IO.println s!"{row.int! 0} {row.text! 1}"
```

## 支援範圍

- **Auth**：trust、cleartext、MD5（複用 `Tools.Hash` MD5）、
  SCRAM-SHA-256（PBKDF2-HMAC-SHA256 純 Lean，含 server signature 驗證）
- **查詢**：simple query（多語句、多結果集）、extended query
  （Parse/Bind/Describe/Execute/Sync）、prepared statement
  （`prepare`/`queryPrepared`/`executePrepared`/`closePrepared`）
- **型別**：text 格式傳輸，依 OID 解碼 int2/4/8、float4/8、numeric、
  bool、text/varchar、date/time/timestamp/timestamptz、bytea；
  未知型別（jsonb/array/uuid…）以 text 呈現
- **交易**：`begin`/`commit`/`rollback`/`transaction`（例外自動 rollback），
  `transactionStatus` 讀 ReadyForQuery 狀態
- **COPY 子集**：`copyIn`（FROM STDIN）/`copyOut`（TO STDOUT）文字格式
- **其他**：ParameterStatus 收集（`conn.param?`）、NoticeResponse/
  NotificationResponse 收集（`takeNotices`）、CancelRequest（`conn.cancel`）、
  錯誤含 SQLSTATE

## 測試

```sh
sh data/tests/run-pg.sh
```

自起 PostgreSQL 16 三個 cluster（trust/md5/scram-sha-256），
每種 auth 跑 20 項（CRUD、型別解碼、注入安全、prepared、交易
rollback/commit、錯誤恢復、COPY、notice），另驗錯誤密碼被拒與
psql 對照，共 64 項 PASS。

## 限制

- 無 SSL/TLS（SSLRequest 未實作；明文連線，勿跨不可信網路）
- 參數與結果皆 text 格式，無 binary 型別編解碼
- 無連線池、無非同步查詢、單連線同步阻塞
- LISTEN/NOTIFY 只收集訊息（`takeNotices`），無專用等待 API
- SCRAM channel binding 固定 `n,,`（無 TLS 時的標準作法）
- 密碼以明文存於 Config，呼叫端自行保管
