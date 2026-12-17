import Data.Pg

/-! PgCheck：對真 PostgreSQL 的整合測試。
    參數：port password label（run-pg.sh 以 trust/md5/scram 各跑一次）。 -/

open Data

def check (name : String) (cond : Bool) : IO Unit := do
  if cond then IO.println s!"PASS {name}"
  else throw (IO.userError s!"FAIL {name}")

def main (args : List String) : IO UInt32 := do
  let port := (args.getD 0 "15441").toNat?.getD 15441
  let pw := args.getD 1 ""
  let label := args.getD 2 "trust"
  let cfg : Pg.Config :=
    { host := "127.0.0.1", port, user := "postgres",
      database := "postgres", password := pw }
  -- v1.8 ssl 模式：label=ssl-require/ssl-prefer/ssl-verify（第 4 參數 CA 檔）
  if label.startsWith "ssl" then
    let mode : Pg.SslMode := match label with
      | "ssl-require" => .require
      | "ssl-verify-ca" => .verifyCa
      | "ssl-verify-full" => .verifyFull
      | _ => .prefer
    let ca := args.getD 3 ""
    try
      Pg.withConn { cfg with sslMode := mode, sslRootCert := ca }
        fun conn => do
          if label == "ssl-prefer-plain" then
            check s!"{label} fallback 明文" (!(← conn.isTls))
            let rows ← conn.query "SELECT 1"
            check s!"{label} 明文查詢" (rows[0]!.int! 0 == 1)
          else
            check s!"{label} isTls" (← conn.isTls)
            let v ← conn.tlsVersion
            check s!"{label} tlsVersion={v}" (v.startsWith "TLS")
            let rows ← conn.query "SELECT 1"
            check s!"{label} query over TLS" (rows[0]!.int! 0 == 1)
            let sslUsed ← conn.queryOne
              "SELECT ssl FROM pg_stat_ssl WHERE pid = pg_backend_pid()"
            check s!"{label} pg_stat_ssl ssl=true"
              (sslUsed.map (·.bool! 0) == some true)
      IO.println s!"ALL PASS ({label})"
      return 0
    catch e =>
      IO.eprintln s!"FAIL ({label}): {e}"
      return 1
  -- v1.8 連線池模式
  if label == "pool" then
    try
      let pool ← Pg.Pool.create cfg
        { maxConns := 3, checkoutTimeoutMs := 2000 }
      -- 基本借還 + 重用
      pool.withConn fun c => do
        let rows ← c.query "SELECT 1"
        check "pool 基本查詢" (rows[0]!.int! 0 == 1)
      pool.withConn fun c => do
        let _ ← c.query "SELECT 2"
        pure ()
      let (idle1, total1, created1, _) ← pool.stats
      check s!"pool 重用 idle={idle1} total={total1} created={created1}"
        (idle1 == 1 && total1 == 1 && created1 == 1)
      -- 借滿 3 條，第 4 條逾時
      let c1 ← pool.checkout
      let c2 ← pool.checkout
      let c3 ← pool.checkout
      let pids ← [c1, c2, c3].mapM fun c => do
        let r ← c.queryOne "SELECT pg_backend_pid()"
        pure ((r.map (·.int! 0)).getD 0)
      check s!"pool 3 條不同 backend {pids}"
        (pids.eraseDups.length == 3)
      let t0 ← IO.monoMsNow
      let timedOut ← try
          let _ ← pool.checkout
          pure false
        catch _ => pure true
      let waited := (← IO.monoMsNow) - t0
      check s!"pool 借滿逾時 waited={waited}ms" (timedOut && waited >= 1900)
      -- 交易未結束歸還 → 自動 rollback
      c1.exec "CREATE TEMP TABLE pool_t (x int)"
      c1.begin
      let _ ← c1.execute "INSERT INTO pool_t VALUES (1)"
      pool.checkin c1
      pool.withConn fun c => do
        let r ← c.queryOne "SELECT count(*) FROM pool_t"
        check "pool checkin rollback" (r.map (·.int! 0) == some 0)
      pool.checkin c2
      pool.checkin c3
      -- 健康檢查：殺掉閒置連線的 backend，下次 checkout 應丟棄重建
      let victim ← pool.checkout
      let vp ← victim.queryOne "SELECT pg_backend_pid()"
      let vpid := (vp.map (·.int! 0)).getD 0
      pool.checkin victim
      Pg.withConn cfg fun c => do
        let _ ← c.query "SELECT pg_terminate_backend($1)" #[.int vpid]
        pure ()
      IO.sleep 200
      pool.withConn fun c => do
        let rows ← c.query "SELECT 1"
        check "pool 健康檢查重建後查詢" (rows[0]!.int! 0 == 1)
      let (_, _, _, discarded) ← pool.stats
      check s!"pool 壞連線已丟棄 discarded={discarded}" (discarded >= 1)
      pool.close
      let (idle2, total2, _, _) ← pool.stats
      check s!"pool close 後 idle={idle2} total={total2}"
        (idle2 == 0 && total2 == 0)
      IO.println "ALL PASS (pool)"
      return 0
    catch e =>
      IO.eprintln s!"FAIL (pool): {e}"
      return 1
  try
    Pg.withConn cfg fun conn => do
      check s!"{label} server_version 參數"
        ((← conn.param? "server_version").isSome)
      conn.exec "DROP TABLE IF EXISTS todo"
      conn.exec "CREATE TABLE todo (id serial PRIMARY KEY, title text,
        done boolean DEFAULT false, prio int, score float8,
        created timestamp DEFAULT now(), data bytea)"
      -- CRUD + 參數化
      let n ← conn.execute
        "INSERT INTO todo (title, done, prio, score, data)
         VALUES ($1, $2, $3, $4, $5)"
        #[.text "買牛奶", .bool true, .int 3, .real 2.5,
          .blob (ByteArray.mk #[0xde, 0xad])]
      check s!"{label} insert 影響 1 列" (n == 1)
      let _ ← conn.execute "INSERT INTO todo (title, prio) VALUES ($1, $2)"
        #[.text "寫 Lean", .int 1]
      let rows ← conn.query
        "SELECT id, title, done, prio, score, created, data
         FROM todo ORDER BY id"
      check s!"{label} query 2 列" (rows.size == 2)
      check s!"{label} 型別解碼 int/text/bool/real"
        (rows[0]!.int! 0 == 1 && rows[0]!.text! 1 == "買牛奶" &&
         rows[0]!.bool! 2 == true && rows[0]!.int! 3 == 3 &&
         rows[0]!.real! 4 == 2.5)
      check s!"{label} timestamp 解碼" (rows[0]!.text? 5).isSome
      check s!"{label} bytea 解碼"
        (rows[0]!.blob! 6 == ByteArray.mk #[0xde, 0xad])
      check s!"{label} NULL 解碼" (rows[1]!.isNull 2 == false &&
        rows[1]!.isNull 4)
      -- 參數注入安全：惡意字串只是值
      let evil := "x'; DROP TABLE todo; --"
      let _ ← conn.execute "INSERT INTO todo (title) VALUES ($1)"
        #[.text evil]
      let cnt ← conn.queryOne "SELECT count(*) FROM todo"
      check s!"{label} 注入字串安全（表還在、3 列）"
        (cnt.map (·.int! 0) == some 3)
      let got ← conn.queryOne "SELECT title FROM todo WHERE title = $1"
        #[.text evil]
      check s!"{label} 注入字串原樣存回"
        (got.map (·.text! 0) == some evil)
      -- simple query 多語句
      let sets ← conn.querySimple "SELECT 1; SELECT 'a', true"
      check s!"{label} simple query 多結果集"
        (sets.size == 2 && sets[1]!.rows[0]!.text! 0 == "a" &&
         sets[1]!.rows[0]!.bool! 1)
      -- prepared statement
      conn.prepare "by_prio" "SELECT title FROM todo WHERE prio = $1"
      let pr ← conn.queryPrepared "by_prio" #[.int 3]
      check s!"{label} prepared query"
        (pr.size == 1 && pr[0]!.text! 0 == "買牛奶")
      conn.closePrepared "by_prio"
      -- update/delete 影響列數
      let un ← conn.execute "UPDATE todo SET done = $1 WHERE prio >= $2"
        #[.bool true, .int 1]
      check s!"{label} update 影響 2 列" (un == 2)
      -- 交易 rollback
      try
        conn.transaction do
          let _ ← conn.execute "INSERT INTO todo (title) VALUES ($1)"
            #[.text "不該存在"]
          throw (IO.userError "故意失敗")
      catch _ => pure ()
      let cnt2 ← conn.queryOne
        "SELECT count(*) FROM todo WHERE title = '不該存在'"
      check s!"{label} 交易 rollback" (cnt2.map (·.int! 0) == some 0)
      check s!"{label} rollback 後 idle"
        ((← conn.transactionStatus) == 'I')
      -- 交易 commit
      conn.transaction do
        let _ ← conn.execute "INSERT INTO todo (title) VALUES ($1)"
          #[.text "已提交"]
        pure ()
      let cnt3 ← conn.queryOne
        "SELECT count(*) FROM todo WHERE title = '已提交'"
      check s!"{label} 交易 commit" (cnt3.map (·.int! 0) == some 1)
      -- 錯誤處理：SQLSTATE + 連線續用
      let mut errOk := false
      try
        let _ ← conn.query "SELECT * FROM no_such_table"
      catch e =>
        errOk := (toString e).contains "42P01"
      check s!"{label} 錯誤含 SQLSTATE 42P01" errOk
      let after ← conn.queryOne "SELECT 42"
      check s!"{label} 錯誤後連線續用" (after.map (·.int! 0) == some 42)
      -- COPY 子集
      let cn ← conn.copyIn "COPY todo (title, prio) FROM STDIN"
        "copy一\t7\ncopy二\t8\n"
      check s!"{label} COPY IN 2 列" (cn == 2)
      let out ← conn.copyOut
        "COPY (SELECT title FROM todo WHERE prio >= 7 ORDER BY prio) TO STDOUT"
      check s!"{label} COPY OUT 內容"
        (out == "copy一\ncopy二\n")
      -- notice 收集
      conn.exec "DO $$ BEGIN RAISE NOTICE 'hello notice'; END $$"
      let notices ← conn.takeNotices
      check s!"{label} NoticeResponse" (notices.contains "hello notice")
    IO.println s!"ALL PASS ({label})"
    return 0
  catch e =>
    IO.eprintln s!"FAIL ({label}): {e}"
    return 1
