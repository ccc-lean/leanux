import Srv.Http
import Srv.Server
import Srv.Static
import Net.Socket

open Srv

/-- 測試 handler：/hello、/echo（回 body）、/static/* 靜態檔、其餘 404。 -/
def handler (root : String) : Request → IO Response := fun req =>
  if req.target == "/hello" then pure (Response.text 200 "hello leanux\n")
  else if req.target == "/echo" then
    pure { status := 200, body := .bytes req.body }
  else if req.target.startsWith "/static/" then
    staticHandler root { req with target := (req.target.drop 7).toString }
  else pure Response.notFound

/-- 用 Net client 送原始 request、讀到含 marker 或 EOF/逾時（簡化：讀滿 expectLen 或 EOF）。 -/
def rawRequest (port : Nat) (raw : String) (expectSubstr : String) : IO String := do
  let client ← Net.tcpConnect "127.0.0.1" port
  let _ ← client.sendStr raw
  let mut acc := ByteArray.empty
  let mut done := false
  while !done do
    let chunk ← client.recv 8192
    if chunk.isEmpty then done := true
    else
      acc := acc ++ chunk
      if containsStr (String.fromUTF8! acc) expectSubstr then done := true
  client.close
  return String.fromUTF8! acc

def main (args : List String) : IO UInt32 := do
  -- benchmark 模式：httpcheck bench <root>，印 PORT=<n> 後 serve 到被殺
  if args.head? == some "bench" then
    let root := args[1]?.getD "/tmp"
    let srv ← bindServer { port := 0, backlog := 512 } (handler root)
    IO.println s!"PORT={← srv.port}"
    (← IO.getStdout).flush
    let _ ← srv.run
    return 0
  let passRef ← IO.mkRef 0
  let totalRef ← IO.mkRef 0
  let check (name : String) (cond : Bool) : IO Unit := do
    totalRef.modify (· + 1)
    if cond then passRef.modify (· + 1); IO.println s!"PASS {name}"
    else IO.println s!"FAIL {name}"

  -- 純解析單元測試
  let raw1 := "GET /index.html HTTP/1.1\r\nHost: example.com\r\nAccept: */*\r\n\r\n"
  match parseRequest raw1.toUTF8 with
  | .ok req consumed =>
    check "parse GET" (req.method == "GET" && req.target == "/index.html"
      && consumed == raw1.toUTF8.size)
    check "header lookup ci" (req.header? "HOST" == some "example.com")
    check "keepAlive 1.1 default" req.keepAlive
  | _ => check "parse GET" false
  let raw2 := "POST /echo HTTP/1.1\r\nContent-Length: 5\r\nConnection: close\r\n\r\nhelloGET / HTTP/1.1\r\n\r\n"
  match parseRequest raw2.toUTF8 with
  | .ok req consumed =>
    check "parse CL body" (String.fromUTF8! req.body == "hello")
    check "keepAlive close" (!req.keepAlive)
    match parseRequest (raw2.toUTF8.extract consumed raw2.toUTF8.size) with
    | .ok req2 _ => check "pipelined second" (req2.method == "GET")
    | _ => check "pipelined second" false
  | _ => check "parse CL body" false
  let raw3 := "POST /echo HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n4\r\nWiki\r\n5\r\npedia\r\n0\r\n\r\n"
  match parseRequest raw3.toUTF8 with
  | .ok req _ => check "parse chunked" (String.fromUTF8! req.body == "Wikipedia")
  | _ => check "parse chunked" false
  check "needMore partial"
    (match parseRequest "GET / HTTP/1.1\r\nHost: x".toUTF8 with
     | .needMore => true | _ => false)
  check "error bad line"
    (match parseRequest "GARBAGE\r\n\r\n".toUTF8 with
     | .error _ => true | _ => false)
  check "range parse" (parseRange "bytes=2-5" 10 == some (2, 4)
    && parseRange "bytes=8-" 10 == some (8, 2)
    && parseRange "bytes=-3" 10 == some (7, 3)
    && parseRange "bytes=10-" 10 == none)
  check "http date roundtrip"
    (parseHttpDate (formatHttpDate 784111777) == some 784111777)
  check "urlDecode" (urlDecode "/a%20b/%2e%2e" == "/a b/..")
  check "mime" (mimeOf "x.HTML" == "text/html; charset=utf-8"
    && mimeOf "x.bin" == "application/octet-stream")

  -- 靜態檔 fixture
  let root := "/tmp/leanux_srv_test"
  IO.FS.createDirAll (root ++ "/sub")
  IO.FS.writeFile (root ++ "/hello.txt") "static hello\n"
  IO.FS.writeFile (root ++ "/sub/index.html") "<h1>idx</h1>\n"

  -- 起 server（maxRequests 計數停止；下面共 8 個 request）
  let srv ← bindServer { port := 0, maxRequests := 8 } (handler root)
  let port ← srv.port
  check "server port > 0" (port > 0)
  let serverTask ← IO.asTask (prio := .dedicated) srv.run

  let r1 ← rawRequest port "GET /hello HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n" "hello leanux"
  check "GET /hello" (containsStr r1 "200 OK" && containsStr r1 "hello leanux")
  -- keep-alive：同一連線兩個 request（pipelined 一次送）
  let r2 ← rawRequest port
    "GET /hello HTTP/1.1\r\nHost: x\r\n\r\nGET /hello HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"
    "hello leanux"
  check "keep-alive pipelined x2" ((r2.splitOn "hello leanux").length == 3)
  let r3 ← rawRequest port
    "POST /echo HTTP/1.1\r\nContent-Length: 4\r\nConnection: close\r\n\r\nping" "ping"
  check "POST echo" (containsStr r3 "200 OK" && containsStr r3 "ping")
  let r4 ← rawRequest port
    "GET /static/hello.txt HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n" "static hello"
  check "static file sendfile" (containsStr r4 "200 OK" && containsStr r4 "static hello"
    && containsStr r4 "ETag:")
  let r5 ← rawRequest port
    "GET /static/hello.txt HTTP/1.1\r\nHost: x\r\nRange: bytes=0-5\r\nConnection: close\r\n\r\n"
    "static"
  check "static range 206" (containsStr r5 "206" && containsStr r5 "Content-Range: bytes 0-5/13")
  let r6 ← rawRequest port "GET /nope HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n" "404"
  check "404" (containsStr r6 "404 Not Found")
  let r7 ← rawRequest port
    "GET /static/../hello.txt HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n" "403"
  check "path traversal 403" (containsStr r7 "403")

  match ← IO.wait serverTask with
  | .ok served => check "server served count" (served == 8)
  | .error e => check s!"server task ({e})" false

  let pass ← passRef.get
  let total ← totalRef.get
  IO.println s!"{pass}/{total} passed"
  return if pass == total then 0 else 1
