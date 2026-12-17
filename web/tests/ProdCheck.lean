import Web

/-! ProdCheck：v1.8 生產化測試（rate limit/metrics/access log/config/
    graceful shutdown）。無參數跑 unit（含程式化 shutdown 真 socket）；
    `serve <port>` 跑 serveProd 供 prod_run.sh curl + SIGTERM 冒煙。 -/

def prodApp : Web.App := Web.router [
  Web.get "/" fun _ => return Web.text "prod-ok",
  Web.get "/slow" fun _ => do IO.sleep 800; return Web.text "slow-ok"
]

def bodyStr (resp : Web.Response) : String :=
  match resp.body with
  | .bytes data => (String.fromUTF8? data).getD ""
  | .file .. => "<file>"

def serveMain (port : Nat) : IO UInt32 := do
  -- rate=60/min、burst=3：快速連打第 4 次起 429（同 XFF）
  let cfg : Web.ProdConfig :=
    { port, rate := 60, rateBurst := 3, shutdownTimeoutMs := 3000 }
  let n ← Web.serveProd cfg prodApp
  IO.println s!"serveProd returned served={n}"
  return 0

def main (args : List String) : IO UInt32 := do
  match args with
  | "serve" :: portStr :: _ => serveMain (portStr.toNat?.getD 18099)
  | _ =>
    let failsRef ← IO.mkRef 0
    let totalRef ← IO.mkRef 0
    let check (name : String) (cond : Bool) : IO Unit := do
      totalRef.modify (· + 1)
      if cond then IO.println s!"PASS {name}"
      else failsRef.modify (· + 1); IO.println s!"FAIL {name}"
    let req (path : String) (headers : List (String × String) := [])
        (remote : String := "") : Web.Request :=
      { method := "GET", path, headers, remoteAddr := remote }
    -- clientIp
    check "clientIp remoteAddr priority"
      (Web.clientIp (req "/" [("X-Forwarded-For", "9.9.9.9")] "1.2.3.4") == "1.2.3.4")
    check "clientIp xff first"
      (Web.clientIp (req "/" [("X-Forwarded-For", "9.9.9.9, 10.0.0.1")]) == "9.9.9.9")
    check "clientIp untrust xff"
      (Web.clientIp (req "/" [("X-Forwarded-For", "9.9.9.9")]) false == "unknown")
    check "clientIp unknown" (Web.clientIp (req "/") == "unknown")
    check "peerIp v4/v6"
      (Web.peerIp "1.2.3.4:80" == "1.2.3.4" && Web.peerIp "[::1]:80" == "::1")
    -- bucket 純函數
    check "bucket deny retry"
      ((Web.bucketTake 2 500 ⟨0, 0⟩ 0).2 == (false, 2))
    check "bucket refill partial deny"
      ((Web.bucketTake 2 1000 ⟨0, 0⟩ 500).2.1 == false)
    check "bucket refill 1s allow"
      ((Web.bucketTake 2 1000 ⟨0, 0⟩ 1000).2.1 == true)
    -- rate limit middleware
    let rl ← Web.rateLimit { capacity := 2, refillPerSec := 0 }
    let limited := rl prodApp
    let a1 ← limited (req "/" [] "1.1.1.1")
    let a2 ← limited (req "/" [] "1.1.1.1")
    let a3 ← limited (req "/" [] "1.1.1.1")
    let b1 ← limited (req "/" [] "2.2.2.2")
    check "ratelimit allow burst" (a1.status == 200 && a2.status == 200)
    check "ratelimit 429" (a3.status == 429)
    check "ratelimit retry-after"
      ((a3.headers.find? (·.1 == "Retry-After")).map (·.2) == some "60")
    check "ratelimit remaining header"
      ((a1.headers.find? (·.1 == "X-RateLimit-Remaining")).map (·.2) == some "1")
    check "ratelimit per-ip isolation" (b1.status == 200)
    let rl2 ← Web.rateLimitPerMinute 60 1
    let limited2 := rl2 prodApp
    let c1 ← limited2 (req "/" [("X-Forwarded-For", "3.3.3.3")])
    let c2 ← limited2 (req "/" [("X-Forwarded-For", "3.3.3.3")])
    let c3 ← limited2 (req "/" [("X-Forwarded-For", "4.4.4.4")])
    check "ratelimit per-minute burst"
      (c1.status == 200 && c2.status == 429 && c3.status == 200)
    check "ratelimit per-minute retry-after 1s"
      ((c2.headers.find? (·.1 == "Retry-After")).map (·.2) == some "1")
    -- metrics
    let m ← Web.Metrics.new
    let measured := Web.metrics m (Web.withMetricsEndpoint m prodApp)
    let _ ← measured (req "/")
    let _ ← measured (req "/")
    let _ ← measured (req "/nope")
    let scrape ← measured (req "/metrics")
    let scrape2 ← measured (req "/metrics")
    check "metrics endpoint 200" (scrape.status == 200)
    check "metrics content-type"
      (((scrape.headers.find? (·.1 == "Content-Type")).map (·.2)).getD ""
        |>.startsWith "text/plain; version=0.0.4")
    check "metrics counter"
      (Srv.containsStr (bodyStr scrape)
        "http_requests_total{method=\"GET\",status=\"200\"} 2")
    check "metrics counter 404"
      (Srv.containsStr (bodyStr scrape)
        "http_requests_total{method=\"GET\",status=\"404\"} 1")
    check "metrics histogram"
      (Srv.containsStr (bodyStr scrape)
        "http_request_duration_seconds_bucket{le=\"+Inf\"} 3"
        && Srv.containsStr (bodyStr scrape) "# TYPE http_request_duration_seconds histogram")
    check "metrics scrape not counted"
      (Srv.containsStr (bodyStr scrape2) "http_request_duration_seconds_count 3")
    check "metrics inflight gauge"
      (Srv.containsStr (bodyStr scrape) "http_requests_in_flight 0")
    let renderSample := Web.renderMetrics
      { counts := [("GET", 200, 5)], bucketCounts := List.replicate 11 5,
        latencySumMs := 250, latencyCount := 5, inFlight := 1, uptimeMs := 1500 }
    check "metrics render sum/uptime"
      (Srv.containsStr renderSample "http_request_duration_seconds_sum 0.250"
        && Srv.containsStr renderSample "process_uptime_seconds 1.500")
    -- metrics 例外以 500 記錄並重拋
    let m2 ← Web.Metrics.new
    let boom := Web.metrics m2 (fun _ => throw (IO.userError "boom"))
    let threw ← try let _ ← boom (req "/"); pure false catch _ => pure true
    let snap2 ← m2.snapshot
    check "metrics exception 500 rethrow"
      (threw && snap2.counts == [("GET", 500, 1)] && snap2.inFlight == 0)
    -- access log
    let linesRef ← IO.mkRef ([] : List String)
    let logged := Web.accessLog (fun line => linesRef.modify (line :: ·)) prodApp
    let _ ← logged (req "/" [("User-Agent", "test\"agent")] "5.5.5.5")
    let lines ← linesRef.get
    let parsed := lines.head?.bind Web.Json.parse
    check "accesslog json fields"
      ((parsed.bind (·.get? "method")) == some (.str "GET")
        && (parsed.bind (·.get? "status")) == some (.num "200")
        && (parsed.bind (·.get? "client_ip")) == some (.str "5.5.5.5")
        && (parsed.bind (·.get? "user_agent")) == some (.str "test\"agent")
        && (parsed.bind (·.get? "bytes")) == some (.num "7"))
    let loggedBoom := Web.accessLog (fun line => linesRef.modify (line :: ·))
      (fun _ => throw (IO.userError "boom"))
    let threw2 ← try let _ ← loggedBoom (req "/x"); pure false catch _ => pure true
    let lines2 ← linesRef.get
    check "accesslog exception 500"
      (threw2 && Srv.containsStr (lines2.headD "") "\"status\":500")
    -- config
    let cfgText := "# prod\n host = 0.0.0.0 \nport=9090\nworkers=4\nrate=120\n" ++
      "rate_burst=20\nmetrics_path=/m\naccess_log=false\nshutdown_timeout_ms=2500\n"
    match Web.parseConfig cfgText with
    | .ok cfg =>
      check "config parse"
        (cfg.host == "0.0.0.0" && cfg.port == 9090 && cfg.workers == 4
          && cfg.rate == 120 && cfg.rateBurst == 20 && cfg.metricsPath == "/m"
          && cfg.accessLogEnabled == false && cfg.shutdownTimeoutMs == 2500)
    | .error e => check s!"config parse ({e})" false
    check "config defaults"
      ((Web.parseConfig "").toOption.map (·.port) == some 8080)
    check "config unknown key"
      (match Web.parseConfig "bogus=1" with | .error _ => true | .ok _ => false)
    check "config bad nat"
      (match Web.parseConfig "port=abc" with | .error _ => true | .ok _ => false)
    check "config port range"
      (match Web.parseConfig "port=70000" with | .error _ => true | .ok _ => false)
    check "config workers zero"
      (match Web.parseConfig "workers=0" with | .error _ => true | .ok _ => false)
    check "config bad bool"
      (match Web.parseConfig "access_log=maybe" with | .error _ => true | .ok _ => false)
    IO.FS.writeFile "/tmp/leanux-prodcheck.conf" "port=18097\nrate=30\n"
    let loaded ← Web.loadConfig "/tmp/leanux-prodcheck.conf"
    check "config load file" (loaded.port == 18097 && loaded.rate == 30)
    -- drainWait / trackInFlight
    let inFlight ← IO.mkRef 0
    check "drainWait already drained" (← Web.drainWait inFlight 100)
    inFlight.set 1
    check "drainWait timeout" (!(← Web.drainWait inFlight 60))
    let drainTask ← IO.asTask (prio := .dedicated) do
      IO.sleep 80; inFlight.set 0
    check "drainWait waits" (← Web.drainWait inFlight 2000)
    let _ ← IO.wait drainTask
    -- 程式化 graceful shutdown：真 socket，slow 請求進行中 requestStop，
    -- 回應仍完整送達且 serveShutdown 回傳
    let shutdown ← Web.Shutdown.new
    let cfg : Web.ProdConfig := { port := 18098, shutdownTimeoutMs := 3000 }
    let serverTask ← IO.asTask (prio := .dedicated)
      (Web.serveShutdown cfg prodApp shutdown)
    IO.sleep 300
    let clientTask ← IO.asTask (prio := .dedicated) do
      let stream ← Net.tcpConnect "127.0.0.1" 18098
      let _ ← stream.sendStr
        "GET /slow HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"
      let data ← stream.recvAll
      stream.close
      return (String.fromUTF8? data).getD ""
    IO.sleep 200  -- slow handler 進行中
    shutdown.requestStop
    let clientResp ← match ← IO.wait clientTask with
      | .ok s => pure s | .error e => pure s!"error {e}"
    check "shutdown drains in-flight"
      (Srv.containsStr clientResp "slow-ok")
    let served ← match ← IO.wait serverTask with
      | .ok n => pure n | .error _ => pure 999
    check "shutdown returns served count" (served == 1)
    let fails ← failsRef.get
    let total ← totalRef.get
    IO.println s!"{total - fails}/{total} passed"
    return if fails == 0 then 0 else 1
