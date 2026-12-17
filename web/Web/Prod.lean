import Web.Core

/-! # Web.Prod — 生產化 middleware（leanux v1.8）
    rate limit（token bucket per IP）/ Prometheus metrics / 結構化 JSON
    access log / key=value 設定檔 / graceful shutdown（SIGTERM/SIGINT drain）。
    全部 additive，不改既有 API（1.x freeze）。

    快速上手：
    ```lean
    def main : IO Unit := do
      let cfg ← Web.loadConfig "prod.conf"   -- port/host/workers/rate/...
      let _ ← Web.serveProd cfg app          -- 自動掛 metrics+ratelimit+log
    ```
    誠實限制：
    - Srv epoll 層不暴露 peer IP，per-IP 預設靠 X-Forwarded-For 首項
      （見 clientIp 警告）；req.remoteAddr 有值時優先用它。
    - 多 worker（fork）下 rate limit / metrics 為每 worker 各自計數。
    - access log 時間戳為 monotonic ms（Lean IO 無 wall clock），
      需牆鐘時間請由收集端（journald/fluent-bit）補上。 -/
namespace Web

/-! ## client IP -/

/-- 取客戶端 IP：remoteAddr（可信，server 填）優先；空時看
    X-Forwarded-For 首項、再 X-Real-IP；皆無回 "unknown"。
    ⚠ XFF 可被客戶端偽造：直接對外暴露（無可信反向代理）時
    應在 rateLimit 設定 trustForwardedFor := false，此時所有請求
    共用 "unknown" bucket（全域限流），或由代理層填 remoteAddr。 -/
def clientIp (req : Request) (trustForwardedFor : Bool := true) : String :=
  if !req.remoteAddr.isEmpty then req.remoteAddr
  else if !trustForwardedFor then "unknown"
  else
    let xff := req.header "x-forwarded-for"
    if !xff.isEmpty then Srv.trimWs ((xff.splitOn ",").headD "")
    else
      let real := Srv.trimWs (req.header "x-real-ip")
      if real.isEmpty then "unknown" else real

/-! ## Rate limit：token bucket per IP -/

/-- token bucket 狀態（milli-token 精度，純函數可測）。 -/
structure Bucket where
  tokensMilli : Nat
  lastMs : Nat
deriving Repr, BEq, Inhabited

/-- 從 bucket 取 1 token。回 (新 bucket, 是否放行, Retry-After 秒數)。
    refillMilliPerSec = 每秒補充的 milli-token（1 token = 1000）。 -/
def bucketTake (capacity refillMilliPerSec : Nat) (b : Bucket) (nowMs : Nat) :
    Bucket × Bool × Nat :=
  let capMilli := capacity * 1000
  let elapsed := nowMs - b.lastMs
  let refilled := min capMilli (b.tokensMilli + elapsed * refillMilliPerSec / 1000)
  if refilled >= 1000 then
    ({ tokensMilli := refilled - 1000, lastMs := nowMs }, true, 0)
  else
    let deficit := 1000 - refilled
    let retry := if refillMilliPerSec == 0 then 60
      else max 1 ((deficit + refillMilliPerSec - 1) / refillMilliPerSec)
    ({ tokensMilli := refilled, lastMs := nowMs }, false, retry)

theorem bucketTake_full_allows :
    (bucketTake 3 1000 ⟨3000, 0⟩ 0).2.1 = true := by native_decide
theorem bucketTake_empty_denies :
    (bucketTake 3 1000 ⟨0, 0⟩ 0).2 = (false, 1) := by native_decide
theorem bucketTake_refills :
    (bucketTake 3 1000 ⟨0, 0⟩ 2000).2.1 = true := by native_decide
theorem bucketTake_caps_at_capacity :
    (bucketTake 2 1000 ⟨2000, 0⟩ 100000).1.tokensMilli = 1000 := by native_decide

structure RateLimitConfig where
  /-- bucket 容量（突發上限，token 數）。 -/
  capacity : Nat := 60
  /-- 每秒補充 token 數（整數；分鐘級速率用 rateLimitPerMinute）。 -/
  refillPerSec : Nat := 1
  /-- 是否信任 X-Forwarded-For（見 clientIp 警告）。 -/
  trustForwardedFor : Bool := true
  /-- 追蹤的 IP 上限（超過時清掉已補滿的 bucket，防記憶體膨脹）。 -/
  maxTrackedIps : Nat := 10000
deriving Repr, Inhabited

/-- rate limit middleware（IO 建立狀態）：超限回 429 + Retry-After，
    放行回應帶 X-RateLimit-Limit / X-RateLimit-Remaining。 -/
def rateLimit (cfg : RateLimitConfig := {}) : IO Middleware := do
  let state ← IO.mkRef ([] : List (String × Bucket))
  let refillMilli := cfg.refillPerSec * 1000
  return fun app req => do
    let ip := clientIp req cfg.trustForwardedFor
    let now ← IO.monoMsNow
    let decision ← state.modifyGet fun m =>
      let b := (m.find? (·.1 == ip)).map (·.2)
        |>.getD { tokensMilli := cfg.capacity * 1000, lastMs := now }
      let (b', ok, retry) := bucketTake cfg.capacity refillMilli b now
      let m' := (ip, b') :: m.filter (·.1 != ip)
      let m'' := if m'.length > cfg.maxTrackedIps then
          -- 清掉已補滿者（等同新 IP，不影響限流語意）
          m'.filter fun (_, bk) => bk.tokensMilli < cfg.capacity * 1000
        else m'
      ((ok, retry, b'.tokensMilli / 1000), m'')
    let (ok, retry, remaining) := decision
    if ok then
      let resp ← app req
      return (resp.withHeader "X-RateLimit-Limit" (toString cfg.capacity))
        |>.withHeader "X-RateLimit-Remaining" (toString remaining)
    else
      return (status 429 (text "429 Too Many Requests\n"))
        |>.withHeader "Retry-After" (toString retry)
        |>.withHeader "X-RateLimit-Limit" (toString cfg.capacity)
        |>.withHeader "X-RateLimit-Remaining" "0"

/-- 每分鐘 n 個請求、突發上限 burst（預設 = n）的 rate limit。
    內部以 milli-token/秒換算（n=60 → 1000 milli/s = 1/s）。 -/
def rateLimitPerMinute (n : Nat) (burst : Nat := 0)
    (trustForwardedFor : Bool := true) : IO Middleware := do
  let capacity := if burst == 0 then n else burst
  let state ← IO.mkRef ([] : List (String × Bucket))
  let refillMilli := n * 1000 / 60
  return fun app req => do
    let ip := clientIp req trustForwardedFor
    let now ← IO.monoMsNow
    let decision ← state.modifyGet fun m =>
      let b := (m.find? (·.1 == ip)).map (·.2)
        |>.getD { tokensMilli := capacity * 1000, lastMs := now }
      let (b', ok, retry) := bucketTake capacity refillMilli b now
      ((ok, retry, b'.tokensMilli / 1000), (ip, b') :: m.filter (·.1 != ip))
    let (ok, retry, remaining) := decision
    if ok then
      let resp ← app req
      return (resp.withHeader "X-RateLimit-Limit" (toString capacity))
        |>.withHeader "X-RateLimit-Remaining" (toString remaining)
    else
      return (status 429 (text "429 Too Many Requests\n"))
        |>.withHeader "Retry-After" (toString retry)
        |>.withHeader "X-RateLimit-Limit" (toString capacity)
        |>.withHeader "X-RateLimit-Remaining" "0"

/-! ## Prometheus metrics -/

/-- 延遲 histogram bucket 上界（ms），對應 le 標籤秒數。 -/
def latencyBucketsMs : List Nat :=
  [5, 10, 25, 50, 100, 250, 500, 1000, 2500, 5000, 10000]

/-- ms → 秒字串（Prometheus le / _sum 用，如 250 → "0.250"）。 -/
def formatSecondsMs (ms : Nat) : String :=
  let whole := ms / 1000
  let frac := ms % 1000
  let fracStr := if frac < 10 then s!"00{frac}"
    else if frac < 100 then s!"0{frac}" else toString frac
  s!"{whole}.{fracStr}"

theorem formatSecondsMs_sample : formatSecondsMs 250 = "0.250" := by native_decide

/-- metrics 狀態快照（純資料，renderMetrics 可測）。 -/
structure MetricsSnapshot where
  /-- (method, status) → 次數。 -/
  counts : List (String × Nat × Nat) := []
  /-- 每個 latency bucket 的累計次數（與 latencyBucketsMs 等長）。 -/
  bucketCounts : List Nat := []
  latencySumMs : Nat := 0
  latencyCount : Nat := 0
  inFlight : Nat := 0
  uptimeMs : Nat := 0
deriving Repr, Inhabited

private def escapeLabel (s : String) : String :=
  String.ofList (s.toList.flatMap fun c =>
    if c == '"' then ['\\', '"']
    else if c == '\\' then ['\\', '\\']
    else if c == '\n' then ['\\', 'n']
    else [c])

/-- Prometheus text exposition format 渲染（純函數）。 -/
def renderMetrics (snap : MetricsSnapshot) : String := Id.run do
  let mut out := ""
  out := out ++ "# HELP http_requests_total Total HTTP requests by method and status.\n"
  out := out ++ "# TYPE http_requests_total counter\n"
  for (method, statusCode, n) in snap.counts do
    out := out ++ s!"http_requests_total\{method=\"{escapeLabel method}\",status=\"{statusCode}\"} {n}\n"
  out := out ++ "# HELP http_request_duration_seconds HTTP request latency.\n"
  out := out ++ "# TYPE http_request_duration_seconds histogram\n"
  for (leMs, n) in latencyBucketsMs.zip snap.bucketCounts do
    out := out ++ s!"http_request_duration_seconds_bucket\{le=\"{formatSecondsMs leMs}\"} {n}\n"
  out := out ++ s!"http_request_duration_seconds_bucket\{le=\"+Inf\"} {snap.latencyCount}\n"
  out := out ++ s!"http_request_duration_seconds_sum {formatSecondsMs snap.latencySumMs}\n"
  out := out ++ s!"http_request_duration_seconds_count {snap.latencyCount}\n"
  out := out ++ "# HELP http_requests_in_flight Requests currently being handled.\n"
  out := out ++ "# TYPE http_requests_in_flight gauge\n"
  out := out ++ s!"http_requests_in_flight {snap.inFlight}\n"
  out := out ++ "# HELP process_uptime_seconds Seconds since metrics creation.\n"
  out := out ++ "# TYPE process_uptime_seconds gauge\n"
  out := out ++ s!"process_uptime_seconds {formatSecondsMs snap.uptimeMs}\n"
  return out

/-- metrics 收集器（IO 狀態）。path 為 scrape 路徑，middleware 不計該路徑。 -/
structure Metrics where
  path : String := "/metrics"
  state : IO.Ref MetricsSnapshot
  startMs : Nat

def Metrics.new (path : String := "/metrics") : IO Metrics := do
  return { path, state := ← IO.mkRef {}, startMs := ← IO.monoMsNow }

/-- 記錄一次請求（middleware 內部用，也可手動呼叫）。 -/
def Metrics.record (m : Metrics) (method : String) (statusCode : Nat)
    (durationMs : Nat) : IO Unit :=
  m.state.modify fun snap =>
    let counts := match snap.counts.find? (fun (me, st, _) => me == method && st == statusCode) with
      | some _ => snap.counts.map fun (me, st, n) =>
          if me == method && st == statusCode then (me, st, n + 1) else (me, st, n)
      | none => snap.counts ++ [(method, statusCode, 1)]
    let buckets := if snap.bucketCounts.length == latencyBucketsMs.length
        then snap.bucketCounts else List.replicate latencyBucketsMs.length 0
    let bucketCounts := (latencyBucketsMs.zip buckets).map fun (le, n) =>
      if durationMs <= le then n + 1 else n
    { snap with counts := counts, bucketCounts := bucketCounts, latencySumMs := snap.latencySumMs + durationMs, latencyCount := snap.latencyCount + 1 }

def Metrics.snapshot (m : Metrics) : IO MetricsSnapshot := do
  let snap ← m.state.get
  let now ← IO.monoMsNow
  return { snap with uptimeMs := now - m.startMs }

/-- metrics middleware：計數 + 延遲 + in-flight（例外以 500 記錄後重拋）。
    scrape 路徑本身不計，避免自我噪音。 -/
def metrics (m : Metrics) : Middleware := fun app req => do
  if req.path == m.path then return ← app req
  m.state.modify fun s => { s with inFlight := s.inFlight + 1 }
  let start ← IO.monoMsNow
  try
    let resp ← app req
    let dur := (← IO.monoMsNow) - start
    m.state.modify fun s => { s with inFlight := s.inFlight - 1 }
    m.record req.method resp.status dur
    return resp
  catch e =>
    let dur := (← IO.monoMsNow) - start
    m.state.modify fun s => { s with inFlight := s.inFlight - 1 }
    m.record req.method 500 dur
    throw e

/-- /metrics handler（text/plain; version=0.0.4）。 -/
def metricsHandler (m : Metrics) : Handler := fun _ => do
  let body ← renderMetrics <$> m.snapshot
  return { headers := [("Content-Type", "text/plain; version=0.0.4; charset=utf-8")],
           body := .bytes body.toUTF8 }

/-- 把 /metrics 路由掛到 app 前（其餘路徑交 app）。 -/
def withMetricsEndpoint (m : Metrics) (app : App) : App := fun req =>
  if req.path == m.path then metricsHandler m req else app req

/-! ## 結構化 JSON access log -/

/-- response body 位元組數（file body 用區段長度）。 -/
def responseBytes (resp : Response) : Nat :=
  match resp.body with
  | .bytes data => data.size
  | .file _ _ count => count

/-- 一行 JSON access log（純函數）：ts_ms 為 monotonic ms。 -/
def accessLogLine (req : Request) (statusCode durationMs bytes : Nat)
    (tsMs : Nat) : String :=
  Json.render (.obj [
    ("ts_ms", .num (toString tsMs)),
    ("method", .str req.method),
    ("path", .str req.path),
    ("status", .num (toString statusCode)),
    ("duration_ms", .num (toString durationMs)),
    ("bytes", .num (toString bytes)),
    ("client_ip", .str (clientIp req)),
    ("user_agent", .str (req.header "user-agent"))])

/-- access log middleware：每請求輸出一行 JSON 到 sink
    （預設 stdout 且逐行 flush，重導向檔案/journald 不緩衝）。
    例外以 status 500 記錄後重拋（配合 recover 放在內層或外層皆可）。 -/
def accessLog (sink : String → IO Unit :=
    fun line => do IO.println line; (← IO.getStdout).flush) : Middleware :=
  fun app req => do
    let start ← IO.monoMsNow
    try
      let resp ← app req
      let now ← IO.monoMsNow
      sink (accessLogLine req resp.status (now - start) (responseBytes resp) now)
      return resp
    catch e =>
      let now ← IO.monoMsNow
      sink (accessLogLine req 500 (now - start) 0 now)
      throw e

/-! ## 設定檔（key=value） -/

/-- 生產設定。rate = 每分鐘請求上限（0 = 不限流），rateBurst 0 = 同 rate。 -/
structure ProdConfig where
  host : String := "127.0.0.1"
  port : Nat := 8080
  workers : Nat := 1
  rate : Nat := 0
  rateBurst : Nat := 0
  metricsPath : String := "/metrics"
  accessLogEnabled : Bool := true
  shutdownTimeoutMs : Nat := 5000
deriving Repr, Inhabited

def ProdConfig.toSrvConfig (cfg : ProdConfig) : Srv.Config :=
  { host := cfg.host, port := cfg.port }

private def parseBool (s : String) : Option Bool :=
  match s.toLower with
  | "true" | "yes" | "1" | "on" => some true
  | "false" | "no" | "0" | "off" => some false
  | _ => none

/-- 解析 key=value 設定文字（# 註解、空白行忽略；未知 key / 壞值回 error）。
    keys：host port workers rate rate_burst metrics_path access_log
    shutdown_timeout_ms。 -/
def parseConfig (text : String) : Except String ProdConfig := do
  let mut cfg : ProdConfig := {}
  let mut lineNo := 0
  for rawLine in text.splitOn "\n" do
    lineNo := lineNo + 1
    let line := Srv.trimWs rawLine
    if line.isEmpty || line.startsWith "#" then continue
    match line.splitOn "=" with
    | key :: rest =>
      let key := Srv.trimWs key
      let value := Srv.trimWs (String.intercalate "=" rest)
      let natVal : Except String Nat := match value.toNat? with
        | some n => .ok n
        | none => .error s!"line {lineNo}: {key} 需要非負整數，得到 '{value}'"
      match key with
      | "host" => cfg := { cfg with host := value }
      | "port" => cfg := { cfg with port := ← natVal }
      | "workers" => cfg := { cfg with workers := ← natVal }
      | "rate" => cfg := { cfg with rate := ← natVal }
      | "rate_burst" => cfg := { cfg with rateBurst := ← natVal }
      | "metrics_path" => cfg := { cfg with metricsPath := value }
      | "access_log" =>
        match parseBool value with
        | some b => cfg := { cfg with accessLogEnabled := b }
        | none => throw s!"line {lineNo}: access_log 需要 true/false，得到 '{value}'"
      | "shutdown_timeout_ms" => cfg := { cfg with shutdownTimeoutMs := ← natVal }
      | _ => throw s!"line {lineNo}: 未知設定 key '{key}'"
    | [] => throw s!"line {lineNo}: 格式錯誤（需 key=value）"
  if cfg.port > 65535 then throw s!"port 超出範圍：{cfg.port}"
  if cfg.workers == 0 then throw "workers 至少 1"
  return cfg

theorem parseConfig_sample :
    (parseConfig "# c\nport=9090\nrate=120\n").toOption.map (·.port) = some 9090 := by
  native_decide

/-- 從檔案載入設定（解析失敗拋 IO error，訊息含行號）。 -/
def loadConfig (path : String) : IO ProdConfig := do
  let text ← IO.FS.readFile path
  match parseConfig text with
  | .ok cfg => return cfg
  | .error msg => throw (IO.userError s!"設定檔 {path}：{msg}")

/-! ## Graceful shutdown -/

/-- in-flight 追蹤包裝：回 (包裝後 app, inFlight ref)。 -/
def trackInFlight (app : App) : IO (App × IO.Ref Nat) := do
  let inFlight ← IO.mkRef 0
  let wrapped : App := fun req => do
    inFlight.modify (· + 1)
    try
      let resp ← app req
      inFlight.modify (· - 1)
      return resp
    catch e =>
      inFlight.modify (· - 1)
      throw e
  return (wrapped, inFlight)

/-- 等 in-flight 歸零或逾時。回 true = 已排空。 -/
def drainWait (inFlight : IO.Ref Nat) (timeoutMs : Nat) : IO Bool := do
  let start ← IO.monoMsNow
  let mut drained := false
  let mut waiting := true
  while waiting do
    if (← inFlight.get) == 0 then
      drained := true; waiting := false
    else if (← IO.monoMsNow) - start >= timeoutMs then
      waiting := false
    else IO.sleep 20
  return drained

/-- 程式化 shutdown 把手（嵌入/測試用）：requestStop 後 serveShutdown
    停止 accept、等 in-flight 排空（或逾時）後回傳。 -/
structure Shutdown where
  stopRef : IO.Ref Bool
  inFlight : IO.Ref Nat

def Shutdown.new : IO Shutdown := do
  return { stopRef := ← IO.mkRef false, inFlight := ← IO.mkRef 0 }

def Shutdown.requestStop (s : Shutdown) : IO Unit := s.stopRef.set true
def Shutdown.stopRequested (s : Shutdown) : IO Bool := s.stopRef.get

/-- 以 Shutdown 把手啟動（單 worker）：stop 後 drain。
    注意：此路徑不安裝 SIGTERM handler（Srv 層 private）；
    訊號驅動請用 serveProd。回處理的 request 數。 -/
def serveShutdown (cfg : ProdConfig) (app : App) (shutdown : Shutdown) :
    IO Nat := do
  let wrapped : App := fun req => do
    shutdown.inFlight.modify (· + 1)
    try
      let resp ← recover app req
      shutdown.inFlight.modify (· - 1)
      return resp
    catch e =>
      shutdown.inFlight.modify (· - 1)
      throw e
  let srv ← Srv.bindServer cfg.toSrvConfig fun req => do
    let resp ← wrapped (ofSrv req)
    return { status := resp.status, headers := resp.headers, body := resp.body }
  let task ← IO.asTask (prio := .dedicated) (srv.run (some shutdown.stopRef))
  -- 等 stop 請求（或 server 自行結束）
  let mut waiting := true
  while waiting do
    if (← shutdown.stopRequested) then waiting := false
    else IO.sleep 50
  let drained ← drainWait shutdown.inFlight cfg.shutdownTimeoutMs
  if !drained then
    IO.eprintln s!"[web] shutdown drain 逾時（{cfg.shutdownTimeoutMs}ms），強制結束"
  match ← IO.wait task with
  | .ok n => return n
  | .error e => throw e

/-- 生產啟動：依 cfg 自動掛 access log（外）→ metrics → rate limit →
    app，並在 metricsPath 提供 /metrics（不限流、不計數）。
    SIGTERM/SIGINT：停止 accept、等 in-flight 排空（上限
    shutdownTimeoutMs）後回傳處理數。workers > 1 走 Srv.serveWorkers
    （父行程轉發 SIGTERM、5 秒未退 SIGKILL；metrics/rate 為每 worker
    各自計數，回傳 0）。 -/
def serveProd (cfg : ProdConfig) (app : App) : IO Nat := do
  let m ← Metrics.new cfg.metricsPath
  let limited ← if cfg.rate > 0 then
      (rateLimitPerMinute cfg.rate cfg.rateBurst) <&> (· app)
    else pure app
  let withEndpoint := withMetricsEndpoint m limited
  let measured := metrics m withEndpoint
  let logged := if cfg.accessLogEnabled then accessLog (sink := fun line => do
      IO.println line; (← IO.getStdout).flush) measured
    else measured
  let (tracked, inFlight) ← trackInFlight logged
  IO.println s!"leanux web (prod) listening on http://{cfg.host}:{cfg.port} workers={cfg.workers} rate={cfg.rate}/min metrics={cfg.metricsPath}"
  if cfg.workers > 1 then
    Srv.serveWorkers cfg.toSrvConfig cfg.workers fun req => do
      let resp ← recover tracked (ofSrv req)
      return { status := resp.status, headers := resp.headers, body := resp.body }
    return 0
  else
    let task ← IO.asTask (prio := .dedicated) do
      Srv.serve cfg.toSrvConfig fun req => do
        let resp ← recover tracked (ofSrv req)
        return { status := resp.status, headers := resp.headers, body := resp.body }
    -- Srv.serve 安裝 SIGTERM/SIGINT handler 且迴圈在訊號後 ≤200ms
    -- 停止 accept；handler 在迴圈內同步執行，進行中的請求會先完成
    -- 並 flush 才 break。此處等訊號後做 drain 確認與逾時報告。
    let mut waiting := true
    while waiting do
      if (← Srv.termReceived) then waiting := false
      else IO.sleep 50
    IO.println "[web] 收到終止訊號，drain 中…"
    let drained ← drainWait inFlight cfg.shutdownTimeoutMs
    if drained then IO.println "[web] drain 完成，優雅結束"
    else IO.eprintln s!"[web] drain 逾時（{cfg.shutdownTimeoutMs}ms），強制結束"
    match ← IO.wait task with
    | .ok n => return n
    | .error e => throw e

end Web
