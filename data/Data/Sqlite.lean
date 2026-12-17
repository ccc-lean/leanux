/-! # Data.Sqlite — SQLite 綁定（leanux v1.1）

薄 C shim（`data/c/leanux_sqlite_shim.c`，連結 `-lsqlite3`）+ 型別化 API。
所有值一律經 `?` 參數 bind 傳入，不拼接 SQL 字串，天然防注入：

```lean
import Data.Sqlite
open Data

def main : IO Unit := Sqlite.withDb "app.db" fun db => do
  db.exec "CREATE TABLE IF NOT EXISTS todo (id INTEGER PRIMARY KEY, title TEXT)"
  let _ ← db.execute "INSERT INTO todo (title) VALUES (?)" #[.text "買牛奶"]
  let rows ← db.query "SELECT id, title FROM todo WHERE id > ?" #[.int 0]
  for row in rows do
    IO.println s!"{row.int! 0} {row.text! 1}"
```

`exec` 只供無參數的多語句（DDL/交易控制）；帶值的語句請用
`execute`/`query`（prepare + bind）。錯誤一律擲 `IO.userError`
（訊息含 sqlite3_errmsg）。
-/

namespace Data.Sqlite

@[extern "leanux_sqlite_last_error"] opaque lastErrorFF : IO String
@[extern "leanux_sqlite_libversion"] opaque libversionFF : IO String
@[extern "leanux_sqlite_open"] opaque openFF (path : @& String) : IO Int32
@[extern "leanux_sqlite_close"] opaque closeFF (h : Int32) : IO Bool
@[extern "leanux_sqlite_errmsg"] opaque errmsgFF (h : Int32) : IO String
@[extern "leanux_sqlite_exec"]
opaque execFF (h : Int32) (sql : @& String) : IO Bool
@[extern "leanux_sqlite_last_insert_rowid"]
opaque lastInsertRowidFF (h : Int32) : IO Int64
@[extern "leanux_sqlite_changes"] opaque changesFF (h : Int32) : IO Int32
@[extern "leanux_sqlite_total_changes"]
opaque totalChangesFF (h : Int32) : IO Int32
@[extern "leanux_sqlite_prepare"]
opaque prepareFF (h : Int32) (sql : @& String) : IO Int32
@[extern "leanux_sqlite_bind_int"]
opaque bindIntFF (sh : Int32) (idx : Int32) (v : Int64) : IO Int32
@[extern "leanux_sqlite_bind_real"]
opaque bindRealFF (sh : Int32) (idx : Int32) (v : Float) : IO Int32
@[extern "leanux_sqlite_bind_text"]
opaque bindTextFF (sh : Int32) (idx : Int32) (v : @& String) : IO Int32
@[extern "leanux_sqlite_bind_blob"]
opaque bindBlobFF (sh : Int32) (idx : Int32) (v : @& ByteArray) : IO Int32
@[extern "leanux_sqlite_bind_null"]
opaque bindNullFF (sh : Int32) (idx : Int32) : IO Int32
@[extern "leanux_sqlite_bind_param_count"]
opaque bindParamCountFF (sh : Int32) : IO Int32
@[extern "leanux_sqlite_step"] opaque stepFF (sh : Int32) : IO Int32
@[extern "leanux_sqlite_reset"] opaque resetFF (sh : Int32) : IO Bool
@[extern "leanux_sqlite_clear_bindings"]
opaque clearBindingsFF (sh : Int32) : IO Bool
@[extern "leanux_sqlite_finalize"] opaque finalizeFF (sh : Int32) : IO Bool
@[extern "leanux_sqlite_column_count"]
opaque columnCountFF (sh : Int32) : IO Int32
@[extern "leanux_sqlite_column_type"]
opaque columnTypeFF (sh : Int32) (i : Int32) : IO Int32
@[extern "leanux_sqlite_column_name"]
opaque columnNameFF (sh : Int32) (i : Int32) : IO String
@[extern "leanux_sqlite_column_int"]
opaque columnIntFF (sh : Int32) (i : Int32) : IO Int64
@[extern "leanux_sqlite_column_real"]
opaque columnRealFF (sh : Int32) (i : Int32) : IO Float
@[extern "leanux_sqlite_column_text"]
opaque columnTextFF (sh : Int32) (i : Int32) : IO String
@[extern "leanux_sqlite_column_blob"]
opaque columnBlobFF (sh : Int32) (i : Int32) : IO ByteArray

/-- SQLite 值（bind 參數與 column 結果共用）。 -/
inductive Value where
  | null
  | int (v : Int64)
  | real (v : Float)
  | text (v : String)
  | blob (v : ByteArray)
deriving Inhabited

namespace Value

instance : Repr Value where
  reprPrec v _ := match v with
    | .null => "Value.null"
    | .int x => s!"Value.int {x}"
    | .real x => s!"Value.real {x}"
    | .text x => s!"Value.text {repr x}"
    | .blob x => s!"Value.blob <{x.size} bytes>"

/-- 型別名稱（錯誤訊息用）。 -/
def typeName : Value → String
  | .null => "NULL" | .int _ => "INTEGER" | .real _ => "REAL"
  | .text _ => "TEXT" | .blob _ => "BLOB"

/-- 寬鬆相等（real 用 Float ==，NaN 不等於自身）。 -/
def beq : Value → Value → Bool
  | .null, .null => true
  | .int a, .int b => a == b
  | .real a, .real b => a == b
  | .text a, .text b => a == b
  | .blob a, .blob b => a.data == b.data
  | _, _ => false

instance : BEq Value := ⟨beq⟩

/-- 顯示用（除錯/日誌；不是 SQL 字面量，勿拼回 SQL）。 -/
def toDisplay : Value → String
  | .null => "NULL"
  | .int v => toString v
  | .real v => toString v
  | .text v => v
  | .blob v => s!"<blob {v.size} bytes>"

instance : ToString Value := ⟨toDisplay⟩

/-- 型別檢查解碼：型別不符回 none（real 接受 INTEGER 提升）。 -/
def asInt? : Value → Option Int64
  | .int v => some v | _ => none

def asReal? : Value → Option Float
  | .real v => some v
  | .int v => some v.toFloat
  | _ => none

def asText? : Value → Option String
  | .text v => some v | _ => none

def asBlob? : Value → Option ByteArray
  | .blob v => some v | _ => none

def isNull : Value → Bool
  | .null => true | _ => false

end Value

/-- 一列查詢結果。 -/
abbrev Row := Array Value

namespace Row

/-- 取第 i 欄（越界回 .null）。 -/
def get (row : Row) (i : Nat) : Value := row.getD i .null

def int? (row : Row) (i : Nat) : Option Int64 := (row.get i).asInt?
def real? (row : Row) (i : Nat) : Option Float := (row.get i).asReal?
def text? (row : Row) (i : Nat) : Option String := (row.get i).asText?
def blob? (row : Row) (i : Nat) : Option ByteArray := (row.get i).asBlob?
def isNull (row : Row) (i : Nat) : Bool := (row.get i).isNull

/-- 型別化解碼（Except 版）：型別不符或越界回錯誤訊息，方便 `do` 串接。 -/
def decode (row : Row) (i : Nat) (want : String)
    (f : Value → Option α) : Except String α :=
  match row[i]? with
  | none => .error s!"column {i} out of range (row has {row.size} columns)"
  | some v => match f v with
    | some a => .ok a
    | none => .error s!"column {i}: expected {want}, got {v.typeName}"

def intE (row : Row) (i : Nat) : Except String Int64 :=
  row.decode i "INTEGER" Value.asInt?
def realE (row : Row) (i : Nat) : Except String Float :=
  row.decode i "REAL" Value.asReal?
def textE (row : Row) (i : Nat) : Except String String :=
  row.decode i "TEXT" Value.asText?
def blobE (row : Row) (i : Nat) : Except String ByteArray :=
  row.decode i "BLOB" Value.asBlob?

/-- 強制解碼（型別不符 panic；已知 schema 時的便利版）。 -/
def int! (row : Row) (i : Nat) : Int64 :=
  match row.intE i with | .ok v => v | .error e => panic! e
def real! (row : Row) (i : Nat) : Float :=
  match row.realE i with | .ok v => v | .error e => panic! e
def text! (row : Row) (i : Nat) : String :=
  match row.textE i with | .ok v => v | .error e => panic! e
def blob! (row : Row) (i : Nat) : ByteArray :=
  match row.blobE i with | .ok v => v | .error e => panic! e

end Row

/-- 資料庫連線（handle 由 C registry 管理；close 後失效）。 -/
structure Db where
  handle : Int32
deriving Repr

/-- Prepared statement（finalize 後失效）。 -/
structure Stmt where
  dbHandle : Int32
  handle : Int32
deriving Repr

/-- sqlite3 函式庫版本字串。 -/
def libversion : IO String := libversionFF

private def throwErr (db : Db) (what : String) : IO α := do
  let e ← errmsgFF db.handle
  throw (IO.userError (if e.isEmpty || e == "not an error"
    then what else s!"{what}：{e}"))

/-- 開啟資料庫（不存在則建立；`":memory:"` 為記憶體資料庫）。 -/
def openDb (path : String) : IO Db := do
  let h ← openFF path
  if h < 0 then
    let e ← lastErrorFF
    throw (IO.userError s!"sqlite open {path}：{e}")
  return ⟨h⟩

/-- 關閉連線（未 finalize 的 stmt 由 close_v2 延遲釋放）。 -/
def Db.close (db : Db) : IO Unit := do
  let _ ← closeFF db.handle

/-- 開啟後執行 action，結束（或例外）時自動關閉。 -/
def withDb (path : String) (action : Db → IO α) : IO α := do
  let db ← openDb path
  try action db finally db.close

/-- 無參數多語句執行（DDL、PRAGMA、交易控制）。
    ⚠️ 不要把使用者輸入拼進 sql；帶值請用 execute/query 的 `?` 參數。 -/
def Db.exec (db : Db) (sql : String) : IO Unit := do
  unless ← execFF db.handle sql do throwErr db s!"sqlite exec: {sql}"

/-- 最近一次 INSERT 的 rowid。 -/
def Db.lastInsertRowid (db : Db) : IO Int64 := lastInsertRowidFF db.handle

/-- 最近一條 INSERT/UPDATE/DELETE 影響的列數。 -/
def Db.changes (db : Db) : IO Nat := do
  return (← changesFF db.handle).toNatClampNeg

/-- 連線開啟以來累計影響列數。 -/
def Db.totalChanges (db : Db) : IO Nat := do
  return (← totalChangesFF db.handle).toNatClampNeg

/-- 準備一條語句（只取第一條；多語句請用 exec）。 -/
def Db.prepare (db : Db) (sql : String) : IO Stmt := do
  let h ← prepareFF db.handle sql
  if h < 0 then throwErr db s!"sqlite prepare: {sql}"
  return ⟨db.handle, h⟩

namespace Stmt

/-- bind 第 idx 個 `?` 參數（1-based）。 -/
def bind (stmt : Stmt) (idx : Nat) (v : Value) : IO Unit := do
  let i := idx.toInt32
  let rc ← match v with
    | .null => bindNullFF stmt.handle i
    | .int x => bindIntFF stmt.handle i x
    | .real x => bindRealFF stmt.handle i x
    | .text x => bindTextFF stmt.handle i x
    | .blob x => bindBlobFF stmt.handle i x
  unless rc == 0 do
    throwErr ⟨stmt.dbHandle⟩ s!"sqlite bind parameter {idx}"

/-- 依序 bind 全部參數（陣列第 0 個對應第一個 `?`）。 -/
def bindAll (stmt : Stmt) (params : Array Value) : IO Unit := do
  let want ← bindParamCountFF stmt.handle
  unless params.size.toInt32 == want do
    throw (IO.userError
      s!"sqlite: 語句需要 {want} 個參數，給了 {params.size} 個")
  for i in [:params.size] do
    stmt.bind (i + 1) params[i]!

/-- 前進一列：true = 有列可讀，false = 結束。 -/
def step (stmt : Stmt) : IO Bool := do
  match ← stepFF stmt.handle with
  | 1 => return true
  | 0 => return false
  | _ => throwErr ⟨stmt.dbHandle⟩ "sqlite step"

/-- 目前列的欄位數。 -/
def columnCount (stmt : Stmt) : IO Nat := do
  return (← columnCountFF stmt.handle).toNatClampNeg

/-- 第 i 欄名稱（0-based）。 -/
def columnName (stmt : Stmt) (i : Nat) : IO String :=
  columnNameFF stmt.handle i.toInt32

/-- 讀目前列第 i 欄（0-based），依 sqlite 實際型別回 Value。 -/
def column (stmt : Stmt) (i : Nat) : IO Value := do
  let i32 := i.toInt32
  match ← columnTypeFF stmt.handle i32 with
  | 1 => return .int (← columnIntFF stmt.handle i32)
  | 2 => return .real (← columnRealFF stmt.handle i32)
  | 3 => return .text (← columnTextFF stmt.handle i32)
  | 4 => return .blob (← columnBlobFF stmt.handle i32)
  | _ => return .null

/-- 讀目前整列。 -/
def row (stmt : Stmt) : IO Row := do
  let n ← stmt.columnCount
  let mut out : Row := #[]
  for i in [:n] do
    out := out.push (← stmt.column i)
  return out

/-- 重置到起始狀態（保留 bind 值，可重跑）。 -/
def reset (stmt : Stmt) : IO Unit := do
  let _ ← resetFF stmt.handle

/-- 清除全部 bind 值（設回 NULL）。 -/
def clearBindings (stmt : Stmt) : IO Unit := do
  let _ ← clearBindingsFF stmt.handle

/-- 釋放 statement。 -/
def finalize (stmt : Stmt) : IO Unit := do
  let _ ← finalizeFF stmt.handle

end Stmt

/-- prepare 後執行 action，結束自動 finalize。 -/
def Db.withStmt (db : Db) (sql : String) (action : Stmt → IO α) : IO α := do
  let stmt ← db.prepare sql
  try action stmt finally stmt.finalize

/-- 參數化查詢：回傳全部列。參數經 bind 傳入，防注入。 -/
def Db.query (db : Db) (sql : String) (params : Array Value := #[]) :
    IO (Array Row) :=
  db.withStmt sql fun stmt => do
    stmt.bindAll params
    let mut rows : Array Row := #[]
    while ← stmt.step do
      rows := rows.push (← stmt.row)
    return rows

/-- 參數化查詢，只取第一列。 -/
def Db.queryOne (db : Db) (sql : String) (params : Array Value := #[]) :
    IO (Option Row) := do
  let rows ← db.query sql params
  return rows[0]?

/-- 參數化寫入（INSERT/UPDATE/DELETE）：回傳影響列數。 -/
def Db.execute (db : Db) (sql : String) (params : Array Value := #[]) :
    IO Nat :=
  db.withStmt sql fun stmt => do
    stmt.bindAll params
    while ← stmt.step do pure ()
    db.changes

/-- 交易：action 成功 COMMIT，擲例外 ROLLBACK 後原樣拋出。 -/
def Db.transaction (db : Db) (action : IO α) : IO α := do
  db.exec "BEGIN IMMEDIATE"
  try
    let r ← action
    db.exec "COMMIT"
    return r
  catch e =>
    try db.exec "ROLLBACK" catch _ => pure ()
    throw e

/-- 型別化解碼範例定理：INTEGER 欄位可解、TEXT 欄位解 int 失敗。 -/
theorem row_decode_sample :
    Row.intE #[Value.int 42, Value.text "x"] 0 = Except.ok 42 := rfl

theorem row_decode_type_error :
    Row.intE #[Value.int 42, Value.text "x"] 1 =
      Except.error "column 1: expected INTEGER, got TEXT" := rfl

end Data.Sqlite
