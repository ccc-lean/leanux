import Net.Epoll
import Srv.Http
import Srv.Server
import Srv.H2
import Std.Data.HashMap

/-! # Srv.Tls — HTTPS server（leanux v0.6）
    OpenSSL shim（srv/c/leanux_tls_shim.c）+ epoll 事件迴圈整合：
    非阻塞 SSL_accept/SSL_read/SSL_write 狀態機處理 WANT_READ/WANT_WRITE，
    epoll interest 依狀態切換 EPOLLIN/EPOLLOUT。
    採 level-triggered（非 ET）：TLS record 可能部分到達、SSL 內部有
    已解密 pending 資料，LT 較不易漏事件；讀取迴圈仍讀到 WANT_READ 為止。
    handler 與 Srv.serve 相同（Request → IO Response），Web 框架可直接接：
    `serveTls cfg fun req => do let resp ← app (Web.ofSrv req); return ⟨resp.status, resp.headers, resp.body, none⟩`
    （Web.Response.body 即 Srv.Body）。
    限制：檔案 body 無法 sendfile（TLS 需加密），改讀入記憶體送出；
    單執行緒事件迴圈，handler 同步執行（同 Srv.Server）。
    v0.9 HTTP/2 over TLS：config.alpn 含 "h2" 時（serveH2Tls 預設
    ["h2", "http/1.1"]），handshake 後依 ALPN 協商結果分流——
    h2 走 Srv.H2 frame 層（sendFn 排入 SSL_write 佇列），
    http/1.1（或無 ALPN）走既有 HTTP/1.1 解析；同 port 雙協定、
    同一 handler。 -/
namespace Srv

@[extern "leanux_tls_last_error"] opaque tlsLastError : IO String
@[extern "leanux_tls_openssl_version"] opaque opensslVersion : IO String
@[extern "leanux_tls_ctx_new"]
opaque tlsCtxNewFF (cert key alpnCsv : @& String) : IO Int32
@[extern "leanux_tls_ctx_add_sni"]
opaque tlsCtxAddSniFF (ctx : Int32) (host cert key : @& String) : IO Bool
@[extern "leanux_tls_ctx_free"] opaque tlsCtxFreeFF (ctx : Int32) : IO Bool
@[extern "leanux_tls_accept4"] opaque tlsAccept4FF (fd : Int32) : IO Int32
@[extern "leanux_tls_new_conn"] opaque tlsNewConnFF (ctx fd : Int32) : IO Int32
@[extern "leanux_tls_handshake"] opaque tlsHandshakeFF (ssl : Int32) : IO Int32
@[extern "leanux_tls_read"] opaque tlsReadFF (ssl : Int32) (n : UInt32) : IO ByteArray
@[extern "leanux_tls_write"]
opaque tlsWriteFF (ssl : Int32) (data : @& ByteArray) (offset : UInt64) : IO Int64
@[extern "leanux_tls_shutdown"] opaque tlsShutdownFF (ssl : Int32) : IO Int32
@[extern "leanux_tls_free_conn"] opaque tlsFreeConnFF (ssl : Int32) : IO Bool
@[extern "leanux_tls_version"] opaque tlsVersionFF (ssl : Int32) : IO String
@[extern "leanux_tls_cipher"] opaque tlsCipherFF (ssl : Int32) : IO String
@[extern "leanux_tls_alpn_selected"] opaque tlsAlpnFF (ssl : Int32) : IO String
@[extern "leanux_tls_sni_name"] opaque tlsSniFF (ssl : Int32) : IO String
@[extern "leanux_tls_ktls_probe"] opaque ktlsProbe : IO String

/-- TLS server 設定。alpn 為 server 偏好順序（只廣告實際支援者）；
    含 "h2" 時啟用 HTTP/2 over TLS 分流（見 serveH2Tls）。 -/
structure TlsConfig where
  certFile : String
  keyFile : String
  alpn : List String := ["http/1.1"]
  /-- SNI 子集：(hostname, certFile, keyFile)，命中時換憑證。 -/
  sniCerts : List (String × String × String) := []
  host : String := "127.0.0.1"
  port : Nat := 8443
  backlog : Nat := 512
  reusePort : Bool := false
  idleTimeoutMs : Nat := 30000
  maxHeaderBytes : Nat := 65536
  maxBodyBytes : Nat := 16777216
  /-- 處理滿此 request 數後停止（0 = 無限；測試/benchmark 用）。 -/
  maxRequests : Nat := 0
deriving Repr

/-- 連線階段。 -/
private inductive TlsPhase where
  | handshake
  | open
deriving BEq

private structure TlsConn where
  fd : Int32
  ssl : Int32
  phase : TlsPhase := .handshake
  /-- 目前等待方向：true = 等可寫（EPOLLOUT），false = 等可讀。 -/
  wantWrite : Bool := false
  inBuf : ByteArray := ByteArray.empty
  outBuf : ByteArray := ByteArray.empty
  outOff : Nat := 0
  closeAfter : Bool := false
  lastActiveMs : Nat := 0
  epollOut : Bool := false
  /-- ALPN 協商結果："" 未定、"h2"、"http/1.1"。 -/
  proto : String := ""
  /-- h2 連線狀態（proto = "h2" 時）。 -/
  h2 : Option H2.Conn := none
  /-- H2 sendFn 的輸出佇列：frame 先累積於此，事件迴圈再併入 outBuf
      經 SSL_write 送出（sendFn 閉包只能碰 ref，不能改連線值）。 -/
  h2Out : IO.Ref ByteArray

/-- HTTPS server（已 bind listener + 已建 SSL_CTX）。 -/
structure TlsServer where
  listener : Net.TcpListener
  ctx : Int32
  handler : Request → IO Response
  config : TlsConfig

/-- bind listener + 建 SSL_CTX（載入 cert/key、ALPN、SNI 表）。
    port 0 = 系統指派，用 TlsServer.port 查實際埠。 -/
def bindTls (config : TlsConfig) (handler : Request → IO Response) :
    IO TlsServer := do
  let ctx ← tlsCtxNewFF config.certFile config.keyFile
    (String.intercalate "," config.alpn)
  if ctx < 0 then
    throw (IO.userError s!"TLS ctx 建立失敗：{← tlsLastError}")
  for (host, cert, key) in config.sniCerts do
    unless ← tlsCtxAddSniFF ctx host cert key do
      let _ ← tlsCtxFreeFF ctx
      throw (IO.userError s!"SNI 憑證載入失敗（{host}）：{← tlsLastError}")
  let listener ← Net.TcpListener.bind config.host config.port config.backlog
    config.reusePort
  listener.setNonblock
  return ⟨listener, ctx, handler, config⟩

def TlsServer.port (srv : TlsServer) : IO Nat := srv.listener.localPort

private abbrev TlsConnMap := Std.HashMap Int32 TlsConn

/-- 把 response 排入輸出（file body 讀入記憶體，TLS 無法 sendfile）。 -/
private def queueTlsResponse (c : TlsConn) (resp : Response) (keepAlive : Bool) :
    IO TlsConn := do
  let head := renderHead resp keepAlive
  match resp.body with
  | .bytes data =>
    return { c with outBuf := c.outBuf ++ head ++ data,
                    closeAfter := c.closeAfter || !keepAlive }
  | .file path offset count =>
    let data ← try IO.FS.readBinFile path catch _ => pure ByteArray.empty
    let slice := data.extract offset (min data.size (offset + count))
    return { c with outBuf := c.outBuf ++ head ++ slice,
                    closeAfter := c.closeAfter || !keepAlive }

/-- 執行 epoll 事件迴圈，直到 maxRequests 達成或 stopRef 被設 true。
    回處理的 request 數。結束時關閉全部連線、listener 與 SSL_CTX。 -/
def TlsServer.run (srv : TlsServer) (stopRef : Option (IO.Ref Bool) := none) :
    IO Nat := do
  let ep ← Net.Epoll.create
  ep.add srv.listener.fd Net.EPOLLIN
  let connsRef ← IO.mkRef (∅ : TlsConnMap)
  let servedRef ← IO.mkRef 0
  let closeConn (fd : Int32) : IO Unit := do
    match (← connsRef.get)[fd]? with
    | some c =>
      -- best effort 送 close_notify（不等 peer 回應，避免阻塞迴圈）
      let _ ← tlsShutdownFF c.ssl
      let _ ← tlsFreeConnFF c.ssl
    | none => pure ()
    connsRef.modify (·.erase fd)
    let _ ← Net.closeFF fd
  let mut running := true
  while running do
    let stopped ← match stopRef with
      | some r => r.get
      | none => pure false
    if stopped then break
    -- v1.8：多 worker 模式父行程轉發 SIGTERM，worker 在此優雅退出
    if ← termReceivedFF then break
    if srv.config.maxRequests > 0 && (← servedRef.get) >= srv.config.maxRequests then
      break
    let evs ← ep.wait 200 128
    let now ← IO.monoMsNow
    for ev in evs do
      if ev.fd == srv.listener.fd then
        let mut accepting := true
        while accepting do
          let cfd ← tlsAccept4FF srv.listener.fd
          if cfd < 0 then accepting := false
          else
            let _ ← Net.setOptFF cfd Net.IPPROTO_TCP Net.TCP_NODELAY 1
            let ssl ← tlsNewConnFF srv.ctx cfd
            if ssl < 0 then
              let _ ← Net.closeFF cfd
            else
              ep.add cfd (Net.EPOLLIN ||| Net.EPOLLRDHUP)
              let h2Out ← IO.mkRef ByteArray.empty
              connsRef.modify (·.insert cfd
                { fd := cfd, ssl, lastActiveMs := now, h2Out })
      else
        match (← connsRef.get)[ev.fd]? with
        | none => pure ()
        | some conn0 =>
          let mut c := { conn0 with lastActiveMs := now }
          let mut dead := false
          -- handshake 階段：依等待方向在 readable/writable 事件推進
          if c.phase == .handshake then
            let mut hs := true
            while hs && !dead do
              let st ← tlsHandshakeFF c.ssl
              if st == 1 then
                -- ALPN 分流：協商 h2 且設定廣告 h2 → H2 frame 層
                let alpn ← tlsAlpnFF c.ssl
                if alpn == "h2" && srv.config.alpn.contains "h2" then
                  let outRef := c.h2Out
                  c := { c with phase := .open, wantWrite := false, proto := "h2",
                                h2 := some { sendFn := fun d =>
                                  outRef.modify (· ++ d) } }
                else
                  c := { c with phase := .open, wantWrite := false,
                                proto := "http/1.1" }
                hs := false
              else if st == 2 then
                c := { c with wantWrite := false }; hs := false
              else if st == 3 then
                c := { c with wantWrite := true }; hs := false
              else dead := true
          -- open 階段讀取：讀到 WANT_READ 為止，逐個解析 pipelined requests
          if !dead && c.phase == .open && (ev.readable || ev.error) then
            let mut reading := true
            while reading && !dead do
              let raw ← tlsReadFF c.ssl 65536
              if raw.size == 0 then dead := true; reading := false
              else
                match raw.get! 0 with
                | 0 =>
                  let data := raw.extract 1 raw.size
                  if c.proto == "h2" then
                    match c.h2 with
                    | none => dead := true; reading := false
                    | some h2conn =>
                      let before := (h2conn.streams.toList.filter
                        (fun kv => kv.2.responded)).length
                      let (h2conn2, close) ← H2.processBuffer
                        { h2conn with buf := h2conn.buf ++ data } srv.handler
                      let after := (h2conn2.streams.toList.filter
                        (fun kv => kv.2.responded)).length
                      servedRef.modify (· + (after - before))
                      c := { c with h2 := some h2conn2 }
                      if close then
                        c := { c with closeAfter := true }
                        reading := false
                  else
                    c := { c with inBuf := c.inBuf ++ data }
                    let mut parsing := true
                    while parsing do
                      match parseRequest c.inBuf srv.config.maxHeaderBytes
                          srv.config.maxBodyBytes with
                      | .needMore => parsing := false
                      | .error msg =>
                        let resp := Response.text 400 s!"400 Bad Request: {msg}\n"
                        c ← queueTlsResponse c resp false
                        c := { c with inBuf := ByteArray.empty }
                        parsing := false
                      | .ok req consumed =>
                        c := { c with inBuf := c.inBuf.extract consumed c.inBuf.size }
                        let resp ← try srv.handler req
                          catch _ => pure (Response.text 500 "500 Internal Server Error\n")
                        servedRef.modify (· + 1)
                        c ← queueTlsResponse c resp req.keepAlive
                | 1 => reading := false
                | 2 =>
                  -- SSL_read 需先寫出（key update 等）：等 EPOLLOUT 再讀
                  c := { c with wantWrite := true }; reading := false
                | _ => dead := true; reading := false
          -- h2 frame 佇列併入輸出緩衝
          if !dead && c.proto == "h2" then
            let pending ← c.h2Out.get
            if !pending.isEmpty then
              c.h2Out.set ByteArray.empty
              c := { c with outBuf := c.outBuf ++ pending }
          -- 輸出：SSL_write 到 WANT_WRITE/WANT_READ 為止
          if !dead && c.phase == .open && c.outOff < c.outBuf.size then
            let mut writing := true
            while writing && c.outOff < c.outBuf.size do
              let n ← tlsWriteFF c.ssl c.outBuf c.outOff.toUInt64
              if n > 0 then
                c := { c with outOff := c.outOff + n.toNatClampNeg,
                              wantWrite := false }
              else if n == -1 then
                c := { c with wantWrite := true }; writing := false
              else if n == -4 then
                c := { c with wantWrite := false }; writing := false
              else dead := true; writing := false
            if c.outOff >= c.outBuf.size then
              c := { c with outBuf := ByteArray.empty, outOff := 0 }
              if c.closeAfter then dead := true
          if !dead && c.closeAfter && c.outOff >= c.outBuf.size then
            dead := true
          -- epoll interest 依等待方向/待送資料調整
          if !dead then
            let wantOut := c.wantWrite || c.outOff < c.outBuf.size
            if wantOut && !c.epollOut then
              ep.modify c.fd (Net.EPOLLIN ||| Net.EPOLLOUT ||| Net.EPOLLRDHUP)
              c := { c with epollOut := true }
            else if !wantOut && c.epollOut then
              ep.modify c.fd (Net.EPOLLIN ||| Net.EPOLLRDHUP)
              c := { c with epollOut := false }
          if dead then closeConn c.fd
          else connsRef.modify (·.insert c.fd c)
    -- idle timeout 清掃
    let now2 ← IO.monoMsNow
    for (fd, c) in (← connsRef.get).toList do
      if now2 - c.lastActiveMs > srv.config.idleTimeoutMs then
        closeConn fd
  for (fd, _) in (← connsRef.get).toList do closeConn fd
  ep.close
  srv.listener.close
  let _ ← tlsCtxFreeFF srv.ctx
  servedRef.get

/-- bind + run 一步到位（HTTPS 版 Srv.serve）。 -/
def serveTls (config : TlsConfig) (handler : Request → IO Response) : IO Nat := do
  let _ ← installTermHandlerFF
  let srv ← bindTls config handler
  srv.run

/-- 多 worker HTTPS server（v1.8，比照 Srv.serveWorkers）：fork `workers`
    個子行程，各自 SO_REUSEPORT bind 同一 port 跑 TLS epoll 迴圈
    （核心分攤 accept，nginx worker 模型；每 worker 自建 SSL_CTX）。
    workers = 0 表示核數。父行程只做監督：SIGTERM/SIGINT 轉發給全部
    worker 等優雅退出（5 秒未退補 SIGKILL）；worker 異常退出自動重生。
    config.port = 0 時父行程先 bind 探測可用埠再關閉（有競態，
    正式用請給固定 port）。maxRequests 為每 worker 各自計數。
    注意 fork 後子行程只剩主執行緒，handler 應為同步計算。 -/
def serveTlsWorkers (config : TlsConfig) (workers : Nat)
    (handler : Request → IO Response) : IO Unit := do
  let _ ← installTermHandlerFF
  let n ← if workers == 0 then nproc else pure workers
  let n := max n 1
  let port ← if config.port != 0 then pure config.port
    else do
      let probe ← bindTls { config with port := 0, reusePort := true } handler
      let p ← probe.port
      probe.listener.close
      let _ ← tlsCtxFreeFF probe.ctx
      pure p
  let childConfig := { config with port, reusePort := true }
  let spawnWorker : IO Int32 := do
    (← IO.getStdout).flush
    (← IO.getStderr).flush
    let pid ← forkFF
    if pid == 0 then
      try
        let srv ← bindTls childConfig handler
        let _ ← srv.run
        let _ ← exitProcessFF 0
      catch e =>
        IO.eprintln s!"leanux tls worker {← getpidFF} 錯誤：{e}"
        let _ ← exitProcessFF 1
      return 0
    else if pid < 0 then
      throw (IO.userError s!"fork 失敗：{← srvLastError}")
    else return pid
  let mut pids : Array Int32 := #[]
  for _ in [0:n] do pids := pids.push (← spawnWorker)
  let mut terminating := false
  let mut termStartMs := 0
  while !pids.isEmpty do
    if !terminating && (← termReceivedFF) then
      terminating := true
      termStartMs ← IO.monoMsNow
      for pid in pids do let _ ← killFF pid 15
    let reaped ← waitpidAnyFF false
    if reaped > 0 then
      pids := pids.filter (· != reaped)
      if !terminating then
        try pids := pids.push (← spawnWorker)
        catch e => IO.eprintln s!"leanux tls worker 重生失敗：{e}"
    else
      if terminating && (← IO.monoMsNow) - termStartMs > 5000 then
        for pid in pids do let _ ← killFF pid 9
        termStartMs ← IO.monoMsNow
      IO.sleep 50

/-- HTTP/2 over TLS 版 bind：ALPN 廣告 ["h2", "http/1.1"]（server 偏好 h2），
    協商 h2 走 H2 frame 層、http/1.1 走 HTTP/1.1，同 port 雙協定。
    config.alpn 會被覆寫；其餘設定（cert/key/SNI/port…）照用。 -/
def bindH2Tls (config : TlsConfig) (handler : Request → IO Response) :
    IO TlsServer :=
  bindTls { config with alpn := ["h2", "http/1.1"] } handler

/-- bindH2Tls + run 一步到位。回處理的 request 數（h1+h2 合計）。 -/
def serveH2Tls (config : TlsConfig) (handler : Request → IO Response) :
    IO Nat := do
  let _ ← installTermHandlerFF
  let srv ← bindH2Tls config handler
  srv.run

/-- 多 worker HTTP/2 over TLS（v1.8）：serveTlsWorkers + ALPN h2/http1.1。 -/
def serveH2TlsWorkers (config : TlsConfig) (workers : Nat)
    (handler : Request → IO Response) : IO Unit :=
  serveTlsWorkers { config with alpn := ["h2", "http/1.1"] } workers handler

end Srv
