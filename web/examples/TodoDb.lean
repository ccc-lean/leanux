import Web
import Data.Sqlite

/-! 待辦清單範例：Web 框架 + SQLite 持久化 CRUD（leanux v1.1）。

    用法：todb [port] [db路徑]（預設 8080、todo.db）
    - GET    /                列表（模板）+ 新增表單
    - POST   /add             form 新增（title）→ redirect /
    - POST   /toggle/:id      切換 done → redirect /
    - POST   /delete/:id      刪除 → redirect /
    - GET    /api/todos       JSON 列表
    - POST   /api/todos       JSON 新增 {"title":"..."} → 201 + 新列
    - DELETE /api/todos/:id   刪除 → 204（不存在 404）

    全部查詢走參數化 bind，title 含引號/注入字串也安全。
    連結需 data shim + -lsqlite3（見 data/README.md）。 -/

open Data

def pageTpl : String :=
  "<!DOCTYPE html><html><head><meta charset=\"utf-8\"><title>待辦清單</title></head><body>" ++
  "<h1>待辦清單（{{count}} 項）</h1><ul>" ++
  "{{#each todos}}<li>[{{state}}] {{title}} " ++
  "<form method=\"post\" action=\"/toggle/{{id}}\" style=\"display:inline\">" ++
  "<button type=\"submit\">切換</button></form> " ++
  "<form method=\"post\" action=\"/delete/{{id}}\" style=\"display:inline\">" ++
  "<button type=\"submit\">刪除</button></form></li>{{/each}}</ul>" ++
  "<form method=\"post\" action=\"/add\">" ++
  "<input name=\"title\" placeholder=\"新待辦\">" ++
  "<button type=\"submit\">新增</button></form></body></html>"

def todoJson (row : Sqlite.Row) : Web.Json :=
  .obj [("id", .num (toString (row.int! 0))),
        ("title", .str (row.text! 1)),
        ("done", .bool (row.int! 2 != 0))]

def makeApp (db : Sqlite.Db) : Web.App :=
  Web.router [
    Web.get "/" fun _ => do
      let rows ← db.query "SELECT id, title, done FROM todo ORDER BY id"
      let ctx : Web.Json := .obj [
        ("count", .num (toString rows.size)),
        ("todos", .arr (rows.toList.map fun row => .obj [
          ("id", .num (toString (row.int! 0))),
          ("title", .str (row.text! 1)),
          ("state", .str (if row.int! 2 != 0 then "x" else " "))]))]
      return Web.html (Web.template pageTpl ctx),
    Web.post "/add" fun req => do
      let title := req.form "title"
      if !title.isEmpty then
        let _ ← db.execute "INSERT INTO todo (title) VALUES (?)" #[.text title]
      return Web.redirect "/",
    Web.post "/toggle/:id" fun req => do
      match (req.param "id").toInt? with
      | some id =>
        let _ ← db.execute
          "UPDATE todo SET done = 1 - done WHERE id = ?" #[.int id.toInt64]
        return Web.redirect "/"
      | none => return Web.status 400 (Web.text "bad id"),
    Web.post "/delete/:id" fun req => do
      match (req.param "id").toInt? with
      | some id =>
        let _ ← db.execute "DELETE FROM todo WHERE id = ?" #[.int id.toInt64]
        return Web.redirect "/"
      | none => return Web.status 400 (Web.text "bad id"),
    Web.get "/api/todos" fun _ => do
      let rows ← db.query "SELECT id, title, done FROM todo ORDER BY id"
      return Web.json (.arr (rows.toList.map todoJson)),
    Web.post "/api/todos" fun req => do
      let title := ((req.json.bind (·.get? "title")).bind Web.Json.asString?)
        |>.getD ""
      if title.isEmpty then
        return Web.status 400 (Web.json (.obj [("error", .str "title required")]))
      let _ ← db.execute "INSERT INTO todo (title) VALUES (?)" #[.text title]
      let id ← db.lastInsertRowid
      let row ← db.queryOne "SELECT id, title, done FROM todo WHERE id = ?"
        #[.int id]
      match row with
      | some r => return Web.status 201 (Web.json (todoJson r))
      | none => return Web.status 500 (Web.text "insert failed"),
    Web.delete "/api/todos/:id" fun req => do
      match (req.param "id").toInt? with
      | some id =>
        let n ← db.execute "DELETE FROM todo WHERE id = ?" #[.int id.toInt64]
        if n == 0 then
          return Web.status 404 (Web.json (.obj [("error", .str "not found")]))
        return Web.status 204 (Web.text "")
      | none => return Web.status 400 (Web.text "bad id")
  ]

def main (args : List String) : IO Unit := do
  let port := (args[0]?.bind (·.toNat?)).getD 8080
  let path := args[1]?.getD "todo.db"
  let db ← Sqlite.openDb path
  db.exec "CREATE TABLE IF NOT EXISTS todo
             (id INTEGER PRIMARY KEY, title TEXT NOT NULL,
              done INTEGER NOT NULL DEFAULT 0)"
  IO.println s!"TodoDb: http://127.0.0.1:{port}/  (db: {path})"
  Web.serve port (Web.logger (Web.cors "*" (makeApp db)))
