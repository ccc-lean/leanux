import Srv.Server
import Srv.Static
import Web.Json
import Web.Template

/-! # Web.Core — Flask 式網站框架（leanux v0.5）
    路由/參數/query/form/cookies/session/middleware，跑在 Srv epoll server 上。

    ```lean
    def app : Web.App := Web.router [
      Web.get "/" fun _ => return Web.html "<h1>Hello</h1>",
      Web.get "/user/:id" fun req => return Web.text (req.param "id")
    ]
    def main : IO Unit := Web.serve 8080 app
    ```
-/
namespace Web

/-- session 存取（由 session middleware 注入；未掛時 get 回 none、set 無作用）。 -/
structure Session where
  get : String → IO (Option String) := fun _ => return none
  set : String → String → IO Unit := fun _ _ => return ()
deriving Inhabited

/-- 框架層 request（已解析 target/query/cookies）。 -/
structure Request where
  method : String
  path : String
  params : List (String × String) := []
  queryPairs : List (String × String) := []
  headers : List (String × String) := []
  cookies : List (String × String) := []
  body : String := ""
  /-- 原始 body bytes（multipart/二進位用；body 為其 UTF-8 解讀）。 -/
  bodyBytes : ByteArray := ByteArray.empty
  /-- 客戶端 IP（v1.8 新增，additive）。Srv epoll 層目前不暴露 peer 位址，
      ofSrv 填空字串；反向代理/自訂 server 可填入，rate limit 優先用此欄位，
      空時退回 X-Forwarded-For（見 Web.clientIp 的信任警告）。 -/
  remoteAddr : String := ""
  session : Session := {}
deriving Inhabited

def Request.param (req : Request) (name : String) : String :=
  ((req.params.find? (·.1 == name)).map (·.2)).getD ""

def Request.query (req : Request) (name : String) : String :=
  ((req.queryPairs.find? (·.1 == name)).map (·.2)).getD ""

def Request.header (req : Request) (name : String) : String :=
  (Srv.header? req.headers name).getD ""

def Request.cookie (req : Request) (name : String) : String :=
  ((req.cookies.find? (·.1 == name)).map (·.2)).getD ""

/-- 解析 a=1&b=2 形式（query 與 form 共用，+ 視為空白）。 -/
def parsePairs (s : String) : List (String × String) :=
  if s.isEmpty then []
  else (s.splitOn "&").filterMap fun part =>
    match part.splitOn "=" with
    | [k] => some (Srv.urlDecode (k.replace "+" " "), "")
    | k :: rest => some (Srv.urlDecode (k.replace "+" " "),
        Srv.urlDecode ((String.intercalate "=" rest).replace "+" " "))
    | [] => none

/-- form 欄位（application/x-www-form-urlencoded body）。 -/
def Request.form (req : Request) (name : String) : String :=
  ((parsePairs req.body |>.find? (·.1 == name)).map (·.2)).getD ""

/-- body 以 JSON 解析。 -/
def Request.json (req : Request) : Option Json := Json.parse req.body

/-- 框架層 response（body 可為 bytes 或 sendfile 檔案區段）。 -/
structure Response where
  status : Nat := 200
  headers : List (String × String) := []
  body : Srv.Body := .bytes ByteArray.empty
deriving Inhabited

def html (s : String) : Response :=
  { headers := [("Content-Type", "text/html; charset=utf-8")],
    body := .bytes s.toUTF8 }

def text (s : String) : Response :=
  { headers := [("Content-Type", "text/plain; charset=utf-8")],
    body := .bytes s.toUTF8 }

def json (j : Json) : Response :=
  { headers := [("Content-Type", "application/json; charset=utf-8")],
    body := .bytes (Json.render j).toUTF8 }

def redirect (url : String) : Response :=
  { status := 302, headers := [("Location", url)] }

def status (code : Nat) (resp : Response) : Response := { resp with status := code }

def Response.withHeader (resp : Response) (k v : String) : Response :=
  { resp with headers := resp.headers ++ [(k, v)] }

def Response.withCookie (resp : Response) (name value : String) : Response :=
  -- 剔除 ;/CR/LF/空白防 cookie 注入；預設 HttpOnly + SameSite=Lax
  let clean := fun (x : String) => String.ofList
    (x.toList.filter (fun c => c.toNat > 0x20 && c != ';' && c != ','))
  resp.withHeader "Set-Cookie"
    s!"{clean name}={clean value}; Path=/; HttpOnly; SameSite=Lax"

/-- handler 與 App（middleware 包裝 App）。 -/
abbrev Handler := Request → IO Response
abbrev App := Handler
abbrev Middleware := App → App

structure Route where
  method : String
  pattern : String
  handler : Handler
  /-- OpenAPI 文件摘要（v0.9）。 -/
  summary : String := ""
  /-- 型別化參數宣告 (名稱, 型別)，OpenAPI/422 檢查用（v0.9）。 -/
  typedParams : List (String × String) := []

def get (pattern : String) (h : Handler) : Route := { method := "GET", pattern, handler := h }
def post (pattern : String) (h : Handler) : Route := { method := "POST", pattern, handler := h }
def put (pattern : String) (h : Handler) : Route := { method := "PUT", pattern, handler := h }
def delete (pattern : String) (h : Handler) : Route := { method := "DELETE", pattern, handler := h }

private def segments (path : String) : List String :=
  (path.splitOn "/").filter (!·.isEmpty)

/-- 路徑比對：`:name` 擷取一段、`*` 擷取剩餘（param 名 "*")。 -/
def matchPath : List String → List String → Option (List (String × String))
  | [], [] => some []
  | "*" :: _, rest => some [("*", String.intercalate "/" rest)]
  | p :: ps, s :: ss =>
    if p.startsWith ":" then
      (matchPath ps ss).map fun params => (String.ofList (p.toList.drop 1), Srv.urlDecode s) :: params
    else if p == s then matchPath ps ss
    else none
  | _, _ => none

theorem matchPath_param :
    matchPath ["user", ":id"] ["user", "42"] = some [("id", "42")] := by
  native_decide

/-- 路由器：路徑符合但 method 不符回 405，皆不符回 404。 -/
def router (routes : List Route) : App := fun req => do
  let pathSegs := segments req.path
  let mut pathMatched := false
  for route in routes do
    match matchPath (segments route.pattern) pathSegs with
    | some params =>
      if route.method == req.method then
        return ← route.handler { req with params }
      else pathMatched := true
    | none => pure ()
  if pathMatched then
    return status 405 (text "405 Method Not Allowed\n")
  else
    return status 404 (text "404 Not Found\n")

/-! ## Middleware -/

/-- 存取日誌：印 method path status 到 stdout。 -/
def logger : Middleware := fun app req => do
  let resp ← app req
  IO.println s!"{req.method} {req.path} {resp.status}"
  return resp

/-- CORS：所有回應加 Allow-Origin，OPTIONS 預檢直接回 204。 -/
def cors (origin : String := "*") : Middleware := fun app req => do
  if req.method == "OPTIONS" then
    return { status := 204,
             headers := [("Access-Control-Allow-Origin", origin),
                         ("Access-Control-Allow-Methods", "GET, POST, PUT, DELETE, OPTIONS"),
                         ("Access-Control-Allow-Headers", "Content-Type, Authorization")] }
  let resp ← app req
  return resp.withHeader "Access-Control-Allow-Origin" origin

/-- 例外回收：handler 拋例外回 500（不中斷 server）。 -/
def recover : Middleware := fun app req => do
  try app req
  catch e =>
    IO.eprintln s!"[web] handler 例外：{e}"
    return status 500 (text "500 Internal Server Error\n")

/-- 靜態檔 middleware：prefix 之下交 Srv.Static（sendfile/ETag/Range）。 -/
def static (pfx root : String) : Middleware := fun app req => do
  if req.path == pfx || req.path.startsWith (pfx ++ "/") then
    let sub := String.ofList (req.path.toList.drop pfx.length)
    let srvReq : Srv.Request :=
      { method := req.method, target := if sub.isEmpty then "/" else sub,
        version := "HTTP/1.1", headers := req.headers, body := ByteArray.empty }
    let resp ← Srv.staticHandler root srvReq
    return { status := resp.status, headers := resp.headers, body := resp.body }
  else app req

/-- 產生不可預測 session id：/dev/urandom 16 bytes hex（失敗退回時間+計數）。 -/
def newSessionId (counter : IO.Ref Nat) : IO String := do
  try
    let h ← IO.FS.Handle.mk "/dev/urandom" .read
    let bs ← h.read 16
    if bs.size == 16 then
      let hex := "0123456789abcdef".toList
      return "s" ++ String.ofList (bs.toList.flatMap fun b =>
        [hex[b.toNat / 16]!, hex[b.toNat % 16]!])
    throw (IO.userError "short urandom")
  catch _ =>
    let n ← counter.modifyGet fun n => (n + 1, n + 1)
    let t ← IO.monoMsNow
    return s!"s{t}-{n}"

/-- sid 格式檢查（我方發出的 32 hex 或退回格式）。 -/
def validSessionId (sid : String) : Bool :=
  sid.startsWith "s" && sid.length >= 10 && sid.length <= 64 &&
    (sid.toList.drop 1).all (fun c => c.isAlphanum || c == '-')

/-- session middleware：cookie sid（urandom 隨機）+ 記憶體 store。
    未知 sid 重新發放（fixation 防護）；req.session.get/set 存取資料。 -/
def session : IO Middleware := do
  let store ← IO.mkRef ([] : List (String × List (String × String)))
  let counter ← IO.mkRef 0
  return fun app req => do
    let existing := req.cookie "sid"
    let known ← do
      let m ← store.get
      pure (m.any (·.1 == existing))
    -- session fixation 防護：未知/格式錯誤的 sid 一律重新發放
    let pair : String × Bool ←
      if existing.isEmpty || !validSessionId existing || !known then
        pure (← newSessionId counter, true)
      else pure (existing, false)
    let sid := pair.1
    let sess : Session :=
      { get := fun key => do
          let m ← store.get
          return (((m.find? (·.1 == sid)).map (·.2)).bind
            fun kv => (kv.find? (·.1 == key)).map (·.2)),
        set := fun key value => do
          store.modify fun m =>
            let kv := ((m.find? (·.1 == sid)).map (·.2)).getD []
            (sid, (key, value) :: kv.filter (·.1 != key))
              :: m.filter (·.1 != sid) }
    let resp ← app { req with session := sess }
    if pair.2 then return resp.withCookie "sid" sid else return resp

/-! ## 接 Srv server -/

private def parseCookies (headerVal : String) : List (String × String) :=
  (headerVal.splitOn ";").filterMap fun part =>
    match (part.splitOn "=") with
    | k :: rest => some (Srv.trimWs k, Srv.trimWs (String.intercalate "=" rest))
    | [] => none

/-- "1.2.3.4:5678" / "[::1]:5678" → 裸 IP（Net.Stream.peerAddr 格式，v1.8）。 -/
def peerIp (peerAddr : String) : String :=
  if peerAddr.startsWith "[" then
    ((peerAddr.splitOn "]").headD "").drop 1 |>.toString
  else ((peerAddr.splitOn ":").headD "")

theorem peerIp_v4 : peerIp "1.2.3.4:5678" = "1.2.3.4" := by native_decide
theorem peerIp_v6 : peerIp "[::1]:5678" = "::1" := by native_decide

/-- Srv.Request → Web.Request。 -/
def ofSrv (req : Srv.Request) : Request :=
  let (path, queryStr) := match req.target.splitOn "?" with
    | [p] => (p, "")
    | p :: rest => (p, String.intercalate "?" rest)
    | [] => ("/", "")
  { method := req.method, path := Srv.urlDecode path,
    queryPairs := parsePairs queryStr, headers := req.headers,
    cookies := parseCookies ((Srv.header? req.headers "cookie").getD ""),
    body := (String.fromUTF8? req.body).getD "", bodyBytes := req.body }

/-- 在 port 上啟動（阻塞）。 -/
def serve (port : Nat) (app : App) : IO Unit := do
  IO.println s!"leanux web listening on http://127.0.0.1:{port}"
  let _ ← Srv.serve { port } fun req => do
    let resp ← recover app (ofSrv req)
    return { status := resp.status, headers := resp.headers, body := resp.body }

/-- 自訂 Srv.Config 啟動（host/maxRequests 等）。 -/
def serveConfig (config : Srv.Config) (app : App) : IO Nat :=
  Srv.serve config fun req => do
    let resp ← recover app (ofSrv req)
    return { status := resp.status, headers := resp.headers, body := resp.body }

end Web
