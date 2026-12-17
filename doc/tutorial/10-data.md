# 10 資料層：SQLite / Redis / 排程佇列

v1.1 的 `data/` 層讓 Web 框架（第 05 章）有真正的資料後端：
SQLite 本機嵌入、Redis 網路 KV、cron 排程與任務佇列。

## SQLite：參數化綁定，天然防注入

薄 C shim（連結 `-lsqlite3`）+ 型別化 API。值一律經 `?` 參數
bind，不拼接 SQL：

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

- `Sqlite.openDb path` / `Db.close` / `Sqlite.withDb`（自動關閉；
  `":memory:"` 為記憶體庫）
- `Db.exec` 無參數多語句（DDL/PRAGMA）；`Db.execute` 參數化寫入
  回影響列數；`Db.query`/`Db.queryOne` 參數化查詢
- `Db.transaction`：BEGIN IMMEDIATE，成功 COMMIT、例外 ROLLBACK
- 低階 `Db.prepare` + `Stmt.bind/step/column/reset/finalize`
- `Value`：`.null | .int Int64 | .real Float | .text String | .blob ByteArray`；
  `Row` 解碼 `row.int?/text?/...`（Option）、`row.intE`（Except）、
  `row.int!`（panic 版），型別嚴格檢查
- 錯誤擲 `IO.userError`，訊息含 sqlite3_errmsg

範例 `web/examples/TodoDb.lean`：Web + SQLite 待辦 CRUD。
測試 `sh data/tests/run.sh`（含 sqlite3 CLI 對照同一 db 檔）。
限制：單連線非執行緒安全保證、prepare 只取第一條語句、
無 named parameter/自訂 SQL 函數/backup API。

PostgreSQL 只做了評估（`data/README-pg-eval.md`）：python 原型
實測 wire protocol 三條路徑全通，結論建議純 Lean 實作
（trust/md5 + simple/extended query + text 型別先行，SCRAM 第二步），
尚未實作。

## Redis client：與自家 Cache 共用 RESP

`Data.Redis` 複用 `Srv.Cache.Resp` 解析/編碼——client 與
leanux 自家 RESP cache server 同一套實作，互通測試同時驗兩邊。
同步阻塞 API：

```lean
import Data.Redis

def main : IO Unit := do
  let c ← Data.Redis.connect              -- 預設 127.0.0.1:6379
  IO.println (← c.ping)                    -- "PONG"
  c.set "greeting" "hello" (expireSec := 60)
  IO.println (← c.get "greeting")          -- some "hello"
  let _ ← c.incr "counter"
  let _ ← c.hset "user:1" "name" "lean"
  let fields ← c.hgetall "user:1"
  let replies ← c.pipeline #[#["SET", "a", "1"], #["GET", "a"]]
  c.close
```

- `connect host port auth db`：auth 非空送 AUTH、db 非 0 送 SELECT
- 型別化命令：ping/set（EX）/get/del/expire/ttl/incr、
  hset/hgetall、lpush/lrange、sadd/smembers、publish/subscribe
- 通用 `c.command args` / `c.commandBytes`（binary-safe）回原始
  `Resp`；error 回覆拋例外；`respStr/respInt/respArr/respStrs` 萃取
- `c.pipeline cmds` 一次送多筆、依序讀回

測試 `sh data/tests/run-redis.sh`（對 Srv.Cache 與真 redis 互通）。

## 排程與任務佇列：Svc.Sched

```lean
import Svc.Sched
open Svc.Sched

def main : IO Unit := do
  let sched ← Scheduler.create (logPath := some "sched.log")
  let _ ← sched.addCron "backup" "0 3 * * *" (IO.println "跑備份")
  let _ ← sched.addCronCmd "report" "*/15 * * * *" #["/bin/echo", "report"]
  sched.runFor 60000            -- 跑 60 秒（tick 250ms）

  let q ← Queue.create (fun task => do
    IO.println s!"處理 {task.name}: {task.payload}"; return true)
  let _ ← q.enqueue "mail" "to=user@example.com" (delaySec := 5)
  q.runFor 10000
```

- cron 表達式解析（分 時 日 月 週，含 `*/n`、範圍、清單）；
  `addCron`（IO 動作）/`addCronCmd`（外部命令）
- 錯過執行政策 `MissedPolicy`（`.skip`/`.runOnce`/`.runAll max`，語意由
  `runsFor` 純函數決定，附測試）
- 任務佇列：延遲、優先級（`taskBefore` 排序）、失敗指數退避
  重試（`retryDelayMs`）、`recover` 從 log 恢復未完成任務
- 執行記錄可寫 log 檔或 journal（`toJournal`）

測試 `sh svc/tests/run-sched.sh`。

---

上一章 [09 旗艦應用](09-apps.md)；下一章
[11 核心介面](11-kern.md)；細節見 `data/README.md`。
