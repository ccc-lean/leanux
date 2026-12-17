# 05 網站框架 Web：用 Lean 寫你的第一個網站

`web/` 是 Flask 式網站框架，跑在 srv epoll 高效能 server 上
（keep-alive、sendfile 靜態檔、SO_REUSEPORT）。目標：寫網站像
Flask 一樣輕鬆，傳輸層是 leanux 的效能。

## 最小網站（完整可跑）

```lean
import Web

def app : Web.App := Web.router [
  Web.get "/"         fun _   => return Web.html "<h1>Hello Lean</h1>",
  Web.get "/user/:id" fun req => return Web.text s!"user {req.param "id"}",
  Web.post "/echo"    fun req => return Web.text req.body
]

def main (args : List String) : IO Unit := do
  let port := (args.head?.bind (·.toNat?)).getD 8080
  Web.serve port app
```

這就是 `web/examples/Hello.lean`。編譯執行後：

```sh
curl localhost:8080/
curl localhost:8080/user/42
curl -X POST -d 'hi' localhost:8080/echo
```

## 路由與 Request/Response

- 路由：`Web.get/post/put/delete "pattern" handler`、`Web.router [...]`；
  路徑參數 `:id`（`req.param "id"`）、萬用 `*`（`req.param "*"`）；
  路徑符合 method 不符回 405，皆不符 404
- Request：`req.method/path/body`、`req.query "q"`、`req.form "name"`
  （urlencoded）、`req.json : Option Web.Json`、`req.header "X"`、
  `req.cookie "sid"`、`req.session.get/set`（需掛 session middleware）
- Response：`Web.html/text/json/redirect`、`Web.status code resp`、
  `resp.withHeader k v`、`resp.withCookie name value`

## JSON 與模板

`Web.Json`（null/bool/num/str/arr/obj），`Json.parse/render`、
`j.get? "key"`；數字保留原始文字避免 Float 失真。

模板 `Web.template tpl ctx`（ctx 為 Json 物件）：`{{var}}` 自動
HTML 跳脫、`{{#each items}}...{{/each}}`（`{{this}}` 或欄位名）、
`{{#if cond}}...{{/if}}`。

## Middleware

`App → App`，可疊加：`Web.logger`、`Web.cors origin`（含 OPTIONS
預檢）、`Web.recover`（例外回 500，serve 內建）、
`Web.static "/static" "www"`（sendfile/ETag/Range）、
`Web.session : IO Middleware`（cookie sid + 記憶體 HashMap）。

```lean
def main : IO Unit := do
  let sess ← Web.session
  Web.serve 8080 (Web.logger (Web.cors "*" (Web.static "/static" "www" (sess app))))
```

進階啟動：`Web.serveConfig config app`（host/reusePort/maxRequests
等 Srv.Config）。

## 範例：留言板

`web/examples/Guestbook.lean` 是完整小網站：GET / 模板列表、
POST /add form 新增（redirect 回首頁）、GET /api/messages JSON API，
記憶體儲存（IO.Ref），掛 logger/cors/session。讀它一遍就掌握
框架的全部常用面。

測試：`sh web/tests/run.sh`（純函數 17 項 + curl 真實冒煙 + 留言板）。

限制：session 記憶體後端（單 process，Cache 後端未接）；
無 multipart 上傳、無型別化路由、無 WebSocket（規劃 v0.9）；
handler 同步執行，阻塞會卡所有連線；模板不支援巢狀同名 #each、
無 #else；body 以 UTF-8 字串呈現，二進位 body 用 Srv 層。
