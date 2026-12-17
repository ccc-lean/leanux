import Data.Sqlite

/-! SqliteCheck：建表/插入/查詢/交易 rollback/注入安全/型別解碼。
    用法：sqlitecheck [db路徑]（預設 :memory:；給路徑時 run.sh 以
    sqlite3 CLI 對照同一檔案內容）。 -/

open Data

def check (name : String) (cond : Bool) : IO Bool := do
  IO.println s!"{if cond then "PASS" else "FAIL"} {name}"
  return cond

def main (args : List String) : IO UInt32 := do
  let path := args.head?.getD ":memory:"
  let okRef ← IO.mkRef true
  let ver ← Sqlite.libversion
  okRef.modify (· && (← check s!"libversion {ver}" (!ver.isEmpty)))
  Sqlite.withDb path fun db => do
    db.exec "DROP TABLE IF EXISTS todo"
    db.exec "CREATE TABLE todo (id INTEGER PRIMARY KEY, title TEXT NOT NULL,
             done INTEGER NOT NULL DEFAULT 0, score REAL, payload BLOB, note TEXT)"
    -- 參數化插入（含注入字串：應原樣存入，不執行）
    let evil := "x'); DROP TABLE todo; --"
    let n1 ← db.execute
      "INSERT INTO todo (title, done, score, payload, note) VALUES (?, ?, ?, ?, ?)"
      #[.text evil, .int 1, .real 3.5, .blob ⟨#[0, 1, 2, 255]⟩, .null]
    okRef.modify (· && (← check "insert changes=1" (n1 == 1)))
    let id1 ← db.lastInsertRowid
    okRef.modify (· && (← check s!"lastInsertRowid={id1}" (id1 == 1)))
    let _ ← db.execute "INSERT INTO todo (title) VALUES (?)" #[.text "買牛奶"]
    -- 查詢 + 型別化解碼
    let rows ← db.query "SELECT id, title, done, score, payload, note
                          FROM todo ORDER BY id"
    okRef.modify (· && (← check "query 2 rows（注入未生效，表還在）" (rows.size == 2)))
    let r0 := rows[0]!
    okRef.modify (· && (← check "row int/text/real/blob/null 解碼"
      (r0.int! 0 == 1 && r0.text! 1 == evil && r0.int! 2 == 1 &&
       r0.real! 3 == 3.5 && r0.blob! 4 == ⟨#[0, 1, 2, 255]⟩ &&
       r0.isNull 5)))
    okRef.modify (· && (← check "型別不符解碼回 none/error"
      (r0.int? 1 == none &&
       (match r0.textE 0 with | .error _ => true | .ok _ => false))))
    -- 參數化 WHERE（注入字串查不到額外列）
    let hit ← db.query "SELECT id FROM todo WHERE title = ?" #[.text evil]
    let miss ← db.query "SELECT id FROM todo WHERE title = ?"
      #[.text "' OR 1=1 --"]
    okRef.modify (· && (← check "參數化 WHERE 命中1/注入命中0"
      (hit.size == 1 && miss.size == 0)))
    -- UPDATE / DELETE + changes
    let n2 ← db.execute "UPDATE todo SET done = 1 WHERE title = ?"
      #[.text "買牛奶"]
    okRef.modify (· && (← check "update changes=1" (n2 == 1)))
    -- 交易 commit
    db.transaction do
      let _ ← db.execute "INSERT INTO todo (title) VALUES (?)" #[.text "交易內"]
      pure ()
    let c1 ← db.queryOne "SELECT COUNT(*) FROM todo"
    okRef.modify (· && (← check "transaction commit 後 3 列"
      ((c1.map (·.int! 0)).getD 0 == 3)))
    -- 交易 rollback（例外自動回復）
    try
      db.transaction do
        let _ ← db.execute "INSERT INTO todo (title) VALUES (?)" #[.text "應回復"]
        throw (IO.userError "故意失敗")
    catch _ => pure ()
    let c2 ← db.queryOne "SELECT COUNT(*) FROM todo"
    okRef.modify (· && (← check "transaction rollback 後仍 3 列"
      ((c2.map (·.int! 0)).getD 0 == 3)))
    -- prepare/bind/step/column 低階 API + reset 重跑
    db.withStmt "SELECT title FROM todo WHERE id = ?" fun stmt => do
      stmt.bind 1 (.int 2)
      let has ← stmt.step
      let title ← stmt.column 0
      okRef.modify (· && (← check "stmt step/column"
        (has && title == .text "買牛奶")))
      stmt.reset
      stmt.clearBindings
      stmt.bind 1 (.int 1)
      let has2 ← stmt.step
      let name ← stmt.columnName 0
      okRef.modify (· && (← check "stmt reset 重跑 + columnName"
        (has2 && name == "title")))
    -- 參數個數不符應擲例外
    let mut threw := false
    try
      let _ ← db.query "SELECT ? + ?" #[.int 1]
    catch _ => threw := true
    okRef.modify (· && (← check "參數個數不符擲例外" threw))
    -- SQL 語法錯誤應擲例外（含 errmsg）
    threw := false
    try
      let _ ← db.query "SELECT FROM WHERE"
    catch _ => threw := true
    okRef.modify (· && (← check "語法錯誤擲例外" threw))
    let total ← db.totalChanges
    okRef.modify (· && (← check s!"totalChanges={total} >= 4" (total >= 4)))
  let ok ← okRef.get
  IO.println (if ok then "ALL PASS" else "SOME FAILED")
  return if ok then 0 else 1
