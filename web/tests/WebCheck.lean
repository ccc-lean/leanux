import Web

/-! WebCheck：純函數測試 + serve 模式供 run.sh 冒煙（curl 打真實 server）。 -/

def testApp : Web.App := Web.router [
  Web.get "/" fun _ => return Web.html "<h1>Hello Lean</h1>",
  Web.get "/user/:id" fun req => return Web.text s!"user {req.param "id"}",
  Web.post "/echo" fun req => return Web.text req.body,
  Web.get "/search" fun req => return Web.text (req.query "q"),
  Web.get "/files/*" fun req => return Web.text (req.param "*")
]

def bodyStr (resp : Web.Response) : String :=
  match resp.body with
  | .bytes data => String.fromUTF8! data
  | .file .. => "<file>"

/-- v0.9 冒煙 app：型別化路由/docs/上傳/JWT/gzip/session-cache/WS/SSE。 -/
def serveMain (port : Nat) : IO UInt32 := do
  -- 本機 Srv.Cache 供 session 後端實測
  let cache ← Srv.Cache.Server.start "127.0.0.1" 16379
  let _ ← IO.asTask (prio := .dedicated) cache.run
  let hub ← Web.WsHub.new
  let sess ← Web.sessionCache "127.0.0.1" 16379
  let routes : List Web.Route := [
    (Web.get "/" fun _ => return Web.html "<h1>Hello Lean</h1>").doc "首頁",
    Web.getNat "/user/:id" (fun id _ => return Web.text s!"user {id}") "使用者",
    Web.post "/echo" fun req => return Web.text req.body,
    Web.get "/big" fun _ =>
      return Web.text (String.join (List.replicate 200 "leanux-web-gzip-")),
    Web.post "/upload" fun req => do
      match req.file? "file" with
      | some part => return Web.json (.obj [
          ("filename", .str (part.filename.getD "")),
          ("size", .num (toString part.data.size)),
          ("content", .str part.text)])
      | none => return Web.status 400 (Web.text "no file"),
    Web.post "/login" fun req => do
      let user := ((req.json.bind (·.get? "user")).bind
        Web.Json.asString?).getD "anon"
      return Web.json (.obj [("token",
        .str (Web.jwtSign "test-secret" (.obj [("user", .str user)])))]),
    Web.get "/me" fun req => do
      let auth := req.header "authorization"
      match Web.jwtVerify "test-secret" (String.ofList (auth.toList.drop 7)) with
      | some payload => return Web.json payload
      | none => return Web.status 401 (Web.text "unauthorized"),
    Web.get "/count" fun req => do
      let n := ((← req.session.get "n").bind (·.toNat?)).getD 0
      req.session.set "n" (toString (n + 1))
      return Web.text (toString (n + 1))
  ]
  let app := Web.gzip 64 (sess (Web.routerWithDocs routes "WebCheck API"))
  Web.serveFull port app
    [Web.ws "/chat" fun _ conn => do
      let id ← hub.join conn.stream
      let mut running := true
      while running do
        match ← conn.recvText with
        | some msg => hub.broadcast s!"#{id}: {msg}"
        | none => running := false
      hub.leave id]
    [Web.sse "/events" fun _ emit => do
      emit "hello"
      emit "world"]
  return 0

def main (args : List String) : IO UInt32 := do
  match args with
  | "serve" :: portStr :: _ => serveMain (portStr.toNat?.getD 18080)
  | _ =>
    let failsRef ← IO.mkRef 0
    let totalRef ← IO.mkRef 0
    let check (name : String) (cond : Bool) : IO Unit := do
      totalRef.modify (· + 1)
      if cond then IO.println s!"PASS {name}"
      else failsRef.modify (· + 1); IO.println s!"FAIL {name}"
    -- 路由/參數/404/405
    let r1 ← testApp { method := "GET", path := "/user/42" }
    check "route param" (bodyStr r1 == "user 42")
    let r2 ← testApp { method := "GET", path := "/nope" }
    check "404" (r2.status == 404)
    let r3 ← testApp { method := "DELETE", path := "/user/42" }
    check "405" (r3.status == 405)
    let r4 ← testApp { method := "GET", path := "/files/a/b.txt" }
    check "wildcard" (bodyStr r4 == "a/b.txt")
    -- query/form/cookies
    let qreq := Web.ofSrv { method := "GET", target := "/search?q=lean+web&x=1", version := "HTTP/1.1", headers := [], body := ByteArray.empty }
    check "query" (qreq.query "q" == "lean web")
    let freq : Web.Request := { method := "POST", path := "/add", body := "name=%E5%B0%8F%E6%98%8E&text=hi+there" }
    check "form" (freq.form "text" == "hi there")
    let creq := Web.ofSrv { method := "GET", target := "/", version := "HTTP/1.1", headers := [("Cookie", "sid=abc; theme=dark")], body := ByteArray.empty }
    check "cookie" (creq.cookie "theme" == "dark")
    -- JSON 往返
    let j : Web.Json := .obj [("name", .str "小明\"x"), ("n", .num "-1.5e3"),
      ("ok", .bool true), ("xs", .arr [.null, .str "a\nb"])]
    check "json roundtrip" (Web.Json.parse (Web.Json.render j) == some j)
    check "json parse" ((Web.Json.parse "{\"a\":[1,2]}").bind (·.get? "a")
      == some (.arr [.num "1", .num "2"]))
    check "json invalid" (Web.Json.parse "{oops" == none)
    -- 模板
    check "template escape" (Web.template "<p>{{x}}</p>"
      (.obj [("x", .str "<script>")]) == "<p>&lt;script&gt;</p>")
    check "template each" (Web.template "{{#each xs}}[{{this}}]{{/each}}"
      (.obj [("xs", .arr [.num "1", .num "2"])]) == "[1][2]")
    check "template if" (Web.template "{{#if ok}}yes{{/if}}"
      (.obj [("ok", .bool false)]) == "")
    -- middleware 純函數
    let rc ← Web.cors "*" testApp { method := "OPTIONS", path := "/" }
    check "cors preflight" (rc.status == 204)
    let rr ← Web.recover (fun _ => throw (IO.userError "boom"))
      { method := "GET", path := "/" }
    check "recover 500" (rr.status == 500)
    let sess ← Web.session
    let app2 := sess (Web.router [
      Web.get "/set" fun req => do req.session.set "k" "v"; return Web.text "ok",
      Web.get "/get" fun req => do
        return Web.text ((← req.session.get "k").getD "none")])
    let rs ← app2 { method := "GET", path := "/set" }
    let sid := ((rs.headers.find? (·.1 == "Set-Cookie")).map (·.2)).getD ""
    check "session cookie issued" (sid.startsWith "sid=s")
    let sidVal := ((sid.splitOn ";").headD "").drop 4 |>.toString
    let rg ← app2 { method := "GET", path := "/get", cookies := [("sid", sidVal)] }
    check "session roundtrip" (bodyStr rg == "v")
    -- v0.9：型別化路由 422 / OpenAPI
    let typedApp := Web.routerWithDocs [
      Web.getNat "/user/:id" (fun id _ => return Web.text s!"user {id}") "使用者"]
    let rt1 ← typedApp { method := "GET", path := "/user/7" }
    check "typed nat ok" (bodyStr rt1 == "user 7")
    let rt2 ← typedApp { method := "GET", path := "/user/abc" }
    check "typed nat 422" (rt2.status == 422)
    let rt3 ← typedApp { method := "GET", path := "/openapi.json" }
    check "openapi paths" (Srv.containsStr (bodyStr rt3) "/user/{id}")
    let rt4 ← typedApp { method := "GET", path := "/docs" }
    check "docs page" (Srv.containsStr (bodyStr rt4) "/user/:id")
    -- v0.9：crypto / JWT
    check "base64 roundtrip"
      (Web.base64Decode (Web.base64Encode "leanux!".toUTF8) == some "leanux!".toUTF8)
    check "ws accept rfc"
      (Web.wsAcceptKey "dGhlIHNhbXBsZSBub25jZQ==" == "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=")
    let token := Web.jwtSign "s3cret" (.obj [("user", .str "amy")])
    check "jwt verify"
      ((Web.jwtVerify "s3cret" token).bind (·.get? "user") == some (.str "amy"))
    check "jwt wrong secret" (Web.jwtVerify "wrong" token == none)
    -- v0.9：multipart
    let mpBody := ("--BOUNDARY\r\nContent-Disposition: form-data; name=\"note\"\r\n\r\n" ++
      "hi\r\n--BOUNDARY\r\nContent-Disposition: form-data; name=\"file\"; " ++
      "filename=\"a.txt\"\r\nContent-Type: text/plain\r\n\r\n" ++
      "file-content\r\n--BOUNDARY--\r\n").toUTF8
    let parts := Web.parseMultipart "BOUNDARY" mpBody
    check "multipart parts" (parts.length == 2)
    check "multipart file"
      ((parts.find? (·.name == "file")).map Web.Part.text == some "file-content")
    check "multipart filename"
      ((parts.find? (·.name == "file")).bind (·.filename) == some "a.txt")
    -- v0.9：WS frame / SSE
    check "ws frame masked"
      ((Web.parseWsFrame (Web.encodeWsClientFrame 1 "ping".toUTF8)).map
        (fun (f, _) => String.fromUTF8! f.payload) == some "ping")
    check "ws frame long"
      ((Web.parseWsFrame (Web.encodeWsFrame 1
        (String.join (List.replicate 300 "x")).toUTF8)).map
        (fun (f, _) => f.payload.size) == some 300)
    check "sse format" (Web.sseEvent "a\nb" == "data: a\ndata: b\n\n")
    let fails ← failsRef.get
    let total ← totalRef.get
    IO.println s!"{total - fails}/{total} passed"
    return if fails == 0 then 0 else 1
