# data/ — 資料層（leanux v1.1）

## Data.Sqlite — SQLite 綁定

薄 C shim（`c/leanux_sqlite_shim.c`，符號 `leanux_sqlite_` 前綴，
連結 `-lsqlite3`）+ 型別化 Lean API。值一律經 `?` 參數 bind，
不拼接 SQL，天然防注入。

```lean
import Data.Sqlite
open Data

def main : IO Unit := Sqlite.withDb "app.db" fun db => do
  db.exec "CREATE TABLE IF NOT EXISTS todo
             (id INTEGER PRIMARY KEY, title TEXT, done INTEGER DEFAULT 0)"
  let _ ← db.execute "INSERT INTO todo (title) VALUES (?)" #[.text "買牛奶"]
  let id ← db.lastInsertRowid
  db.transaction do
    let _ ← db.execute "UPDATE todo SET done = 1 WHERE id = ?" #[.int id]
    pure ()
  let rows ← db.query "SELECT id, title, done FROM todo WHERE done = ?" #[.int 1]
  for row in rows do
    IO.println s!"{row.int! 0} {row.text! 1} done={row.int! 2}"
```

### API

| 函數 | 說明 |
|---|---|
| `Sqlite.openDb path` / `Db.close` / `Sqlite.withDb path action` | 連線（`":memory:"` 記憶體庫）；withDb 自動關閉 |
| `Db.exec sql` | 無參數多語句（DDL/PRAGMA/交易控制）；勿拼使用者輸入 |
| `Db.execute sql params` | 參數化寫入，回影響列數 |
| `Db.query sql params` / `Db.queryOne` | 參數化查詢，回 `Array Row` / `Option Row` |
| `Db.transaction action` | BEGIN IMMEDIATE；成功 COMMIT、例外 ROLLBACK |
| `Db.lastInsertRowid` / `Db.changes` / `Db.totalChanges` | 寫入資訊 |
| `Db.prepare sql` + `Stmt.bind/bindAll/step/column/row/reset/clearBindings/finalize` | 低階 prepared statement |
| `Sqlite.libversion` | sqlite3 版本字串 |

`Value`：`.null | .int Int64 | .real Float | .text String | .blob ByteArray`。
`Row`（= `Array Value`）型別化解碼：`row.int?/real?/text?/blob?`（Option）、
`row.intE/...`（Except 含錯誤訊息）、`row.int!/...`（panic 版）。
型別嚴格檢查（INTEGER 欄位解 text 失敗；real 接受 INTEGER 提升）。
錯誤擲 `IO.userError`，訊息含 sqlite3_errmsg。

### 範例

`web/examples/TodoDb.lean`：Web 框架 + SQLite 待辦 CRUD
（GET 列表模板、POST 新增、toggle/delete、JSON API + DELETE）。

### 測試

```sh
sh data/tests/run.sh   # SqliteCheck（:memory: + 檔案）+ sqlite3 CLI 對照
```

涵蓋建表/插入/查詢/UPDATE/交易 commit+rollback/注入字串安全/
型別解碼/參數個數檢查/語法錯誤，並以 sqlite3 CLI 驗證同一 db 檔。

## 父層整合需求

1. lakefile 加 `sqliteShimO` target（比照 webShimO，跑 `sh data/build.sh`，
   產物 `data/build/leanux_sqlite_shim.o`），leanux exe `moreLinkObjs`
   加 sqliteShimO、`moreLinkArgs` 加 `"-lsqlite3"`。
2. `Leanux.lean` 加 `import Data`（若要總入口涵蓋）。
3. `.gitignore` 加 `data/build/`。
4. 系統需 `libsqlite3-dev`（已裝，3.45.1）。

## 限制

- 單連線物件非執行緒安全保證（sqlite 開 FULLMUTEX，但 registry
  handle 查找未全程加鎖；Web 框架 handler 同步單執行緒無礙）。
- prepare 只取第一條語句；多語句用 exec（無參數）。
- 無 named parameter（`:name`）、無自訂 SQL 函數/排序規則、無 backup API。
- TEXT 以 UTF-8 往返；含 NUL 的文字會被 sqlite 截斷（blob 不受影響）。
- 範例 form 中文經 percent-encoding 會亂碼：既有 Web `urlDecode`
  把 %XX 當 Latin1 字元（JSON body 中文正常）；屬 web/srv 層待修項。
