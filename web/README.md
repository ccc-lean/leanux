# Web — leanux 網站框架（v0.5）

Flask 式輕鬆寫網站，跑在 srv epoll 高效能 server 上（keep-alive、
sendfile 靜態檔、SO_REUSEPORT 見 Srv.Config）。

## 最小範例

```lean
import Web

def app : Web.App := Web.router [
  Web.get "/"         fun _   => return Web.html "<h1>Hello Lean</h1>",
  Web.get "/user/:id" fun req => return Web.text s!"user {req.param "id"}",
  Web.post "/echo"    fun req => return Web.text req.body
]

def main : IO Unit := Web.serve 8080 app
```

完整範例見 `examples/Hello.lean`、`examples/Guestbook.lean`（留言板：
模板列表 + form 新增 + JSON API）。

## API

- 路由：`Web.get/post/put/delete "pattern" handler`、`Web.router [...]`；
  路徑參數 `:id`（`req.param "id"`）、萬用 `*`（`req.param "*"`）；
  路徑符合 method 不符回 405，皆不符 404。
- Request：`req.method/path/body`、`req.query "q"`、`req.form "name"`
  （urlencoded）、`req.json : Option Web.Json`、`req.header "X"`、
  `req.cookie "sid"`、`req.session.get/set`（需掛 session middleware）。
- Response：`Web.html/text/json/redirect`、`Web.status code resp`、
  `resp.withHeader k v`、`resp.withCookie name value`。
- JSON：`Web.Json`（null/bool/num/str/arr/obj）、`Json.parse/render`、
  `j.get? "key"`。數字保留原始文字避免 Float 失真。
- 模板：`Web.template tpl ctx`，`{{var}}` 自動 HTML 跳脫、
  `{{#each items}}...{{/each}}`（`{{this}}` 或欄位名）、
  `{{#if cond}}...{{/if}}`；ctx 為 Json 物件。
- Middleware（`App → App`，可疊加）：
  `Web.logger`、`Web.cors origin`（含 OPTIONS 預檢）、
  `Web.recover`（例外回 500，serve 內建）、
  `Web.static "/static" "www"`（Srv.Static sendfile/ETag/Range）、
  `Web.session : IO Middleware`（cookie sid + 記憶體 HashMap）。
- 啟動：`Web.serve port app`；進階 `Web.serveConfig config app`
  （host/reusePort/maxRequests 等 Srv.Config）。

```lean
def main : IO Unit := do
  let sess ← Web.session
  Web.serve 8080 (Web.logger (Web.cors () (Web.static "/static" "www" (sess app))))
```

## 測試

```sh
sh web/tests/run.sh   # 純函數 17 項 + curl 真實 server 冒煙 + guestbook
```

## 限制

- session 為記憶體後端（單 process）；Srv.Cache 後端未接。
- 無 multipart 檔案上傳、無型別化路由（規劃 v0.6）、無 WebSocket。
- handler 在事件迴圈同步執行：阻塞 handler 會卡住所有連線。
- 模板不支援巢狀 #each（同名標籤配對取第一個結束標籤）、無 #else。
- body 以 UTF-8 字串呈現（String.fromUTF8!）；二進位 body 請用 Srv 層。

## v0.9 成熟化

- 型別化路由：`Web.getNat "/user/:id" (fun id req => ...)`（另 postNat/getInt），
  參數型別不符回 422 JSON；`route.doc "摘要"` 附加文件。
- OpenAPI：`Web.routerWithDocs routes "標題"` 自動掛 `/openapi.json`
  （OpenAPI 3.0 子集）與 `/docs` HTML 頁。
- WebSocket + SSE：`Web.serveFull port app [Web.ws "/chat" handler]
  [Web.sse "/events" handler]`。WS handler 以 `conn.recvText/sendText`
  讀寫，`Web.WsHub` 做聊天室廣播；SSE handler 以 emit 送事件。
  範例 `examples/Chat.lean`。serveFull 為 thread-per-connection
  （WS/SSE 需接管連線），高併發純 HTTP 仍用 epoll 版 `Web.serve`。
- 上傳：`req.multipart : List Web.Part`、`req.file? "file"`
  （multipart/form-data，原始 bytes 不經 UTF-8）。範例 `examples/Upload.lean`。
- gzip：`Web.gzip minBytes` middleware（zlib shim，連結需
  `web/build/leanux_web_shim.o` + `-lz`；Accept-Encoding 判斷）。
- session Cache 後端：`Web.sessionCache host port : IO Middleware`
  （RESP 短連線，key `sess:{sid}:{key}` TTL 3600，多 process 共享）。
- JWT：`Web.jwtSign secret payload` / `Web.jwtVerify secret token`
  （HS256，HMAC-SHA256 純 Lean；不查 exp，呼叫端自行比對）。
  範例 `examples/JwtApi.lean`（/login + /me）。
- Crypto：`Web.sha1`、`Web.base64Encode/Decode`、`Web.wsAcceptKey`。

v0.9 限制：WS 無 permessage-deflate、serveFull 無 sendfile（讀檔送出）、
session-cache 每操作一條短連線（無連線池）、OpenAPI 只產生
paths/parameters/200+422（無 requestBody schema）、JWT 無 exp/iss 檢查。
