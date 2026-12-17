import Srv.Tls

/-! TlsCheck：HTTPS server 測試程式（由 run-tls.sh 編譯連結後執行）。
    用法：
      tlscheck serve <port> <cert.pem> <key.pem> [maxRequests]
        起 HTTPS server，印 PORT=<實際埠> 後服務：
        GET / -> HTML、GET /hello -> "hello leanux\n"、
        POST /echo -> 回送 body、其他 -> 404。
      tlscheck ktls   印 kTLS 探測結果與 OpenSSL 版本。 -/

def handler (req : Srv.Request) : IO Srv.Response := do
  match req.method, req.target with
  | "GET", "/" => return Srv.Response.html "<h1>Hello Lean TLS</h1>\n"
  | "GET", "/hello" => return Srv.Response.text 200 "hello leanux\n"
  | "GET", "/pid" =>
    return Srv.Response.text 200 s!"{← Srv.getpid}\n"
  | "POST", "/echo" =>
    return { status := 200,
             headers := [("Content-Type", "application/octet-stream")],
             body := .bytes req.body }
  | _, _ => return Srv.Response.notFound

def main (args : List String) : IO UInt32 := do
  match args with
  | ["ktls"] =>
    IO.println s!"openssl: {← Srv.opensslVersion}"
    IO.println s!"ktls: {← Srv.ktlsProbe}"
    return 0
  | "serve" :: portStr :: cert :: key :: rest =>
    let port := portStr.toNat!
    let maxReq := (rest.head?.bind (·.toNat?)).getD 0
    let cfg : Srv.TlsConfig :=
      { certFile := cert, keyFile := key, port, maxRequests := maxReq }
    let srv ← Srv.bindTls cfg handler
    IO.println s!"PORT={← srv.port}"
    (← IO.getStdout).flush
    let served ← srv.run
    IO.println s!"SERVED={served}"
    return 0
  | ["serve-workers", portStr, cert, key, workersStr] =>
    -- v1.8 多 worker：印 PORT 後監督 worker（SIGTERM 優雅退出）
    let cfg : Srv.TlsConfig :=
      { certFile := cert, keyFile := key, port := portStr.toNat! }
    IO.println s!"PORT={portStr}"
    (← IO.getStdout).flush
    Srv.serveTlsWorkers cfg workersStr.toNat! handler
    IO.println "WORKERS-DONE"
    return 0
  | _ =>
    IO.eprintln "usage: tlscheck serve <port> <cert> <key> [maxRequests] | serve-workers <port> <cert> <key> <n> | ktls"
    return 2
