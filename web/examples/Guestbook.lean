import Web

/-! 留言板範例：GET / 列表（模板）、POST /add（form 新增）、
    GET /api/messages（JSON）。記憶體儲存（IO.Ref）。 -/

def pageTpl : String :=
  "<!DOCTYPE html><html><head><meta charset=\"utf-8\"><title>留言板</title></head><body>" ++
  "<h1>留言板（{{count}} 則）</h1>" ++
  "{{#each messages}}<p><b>{{name}}</b>：{{text}}</p>{{/each}}" ++
  "<form method=\"post\" action=\"/add\">" ++
  "<input name=\"name\" placeholder=\"名字\">" ++
  "<input name=\"text\" placeholder=\"留言\">" ++
  "<button type=\"submit\">送出</button></form></body></html>"

def makeApp : IO Web.App := do
  let store ← IO.mkRef ([("小明", "第一則留言")] : List (String × String))
  return Web.router [
    Web.get "/" fun _ => do
      let msgs ← store.get
      let ctx : Web.Json := .obj [
        ("count", .num (toString msgs.length)),
        ("messages", .arr (msgs.map fun (n, t) =>
          .obj [("name", .str n), ("text", .str t)]))]
      return Web.html (Web.template pageTpl ctx),
    Web.post "/add" fun req => do
      let name := req.form "name"
      let text := req.form "text"
      if !name.isEmpty && !text.isEmpty then
        store.modify (· ++ [(name, text)])
      return Web.redirect "/",
    Web.get "/api/messages" fun _ => do
      let msgs ← store.get
      return Web.json (.arr (msgs.map fun (n, t) =>
        .obj [("name", .str n), ("text", .str t)]))
  ]

def main (args : List String) : IO Unit := do
  let port := (args.head?.bind (·.toNat?)).getD 8080
  let app ← makeApp
  let sess ← Web.session
  Web.serve port (Web.logger (Web.cors "*" (sess app)))
