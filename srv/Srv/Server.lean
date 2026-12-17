import Net.Epoll
import Srv.Http
import Fs.Stat
import Std.Data.HashMap

/-! # Srv.Server — epoll edge-triggered HTTP/1.1 server（leanux v0.2.5，v0.5 強化）
    單執行緒事件迴圈、多連線非阻塞、keep-alive + pipelining。
    v0.5：serveWorkers 多 process worker（fork + SO_REUSEPORT 核心分攤 accept，
    父行程轉發 SIGTERM/SIGINT、worker 異常退出自動重生）、
    靜態檔 fd 快取（path→fd，1 秒 TTL 內免 open，逾時 stat 驗證 ino/mtime/size）。
    檔案 body 以 sendfile 零拷貝送出；headers+bytes body 以 TCP_CORK 攢送。
    handler 在事件迴圈內同步執行：handler 阻塞會卡住所有連線，
    重運算請自行丟 IO.asTask 並回傳預算好的 Response。
    注意 fork 後子行程只剩主執行緒：handler 內 IO.asTask 的行為未保證，
    多 worker 模式 handler 應為同步計算。 -/
namespace Srv

@[extern "leanux_srv_last_error"] opaque srvLastError : IO String
@[extern "leanux_srv_accept4"] opaque accept4FF (fd : Int32) : IO Int32
@[extern "leanux_srv_recv"] opaque recvFF (fd : Int32) (n : UInt32) : IO ByteArray
@[extern "leanux_srv_send"]
opaque sendFF (fd : Int32) (data : @& ByteArray) (offset : UInt64) : IO Int64
@[extern "leanux_srv_sendfile"]
opaque sendfileFF (outFd inFd : Int32) (offset : Int64) (count : UInt64) : IO Int64
@[extern "leanux_srv_splice"]
opaque spliceFF (inFd outFd : Int32) (count : UInt64) : IO Int64
@[extern "leanux_srv_open_ro"] opaque openRoFF (path : @& String) : IO Int32
@[extern "leanux_srv_close"] opaque srvCloseFF (fd : Int32) : IO Bool
@[extern "leanux_srv_set_cork"] opaque setCorkFF (fd : Int32) (on : Bool) : IO Bool
@[extern "leanux_srv_set_fastopen"]
opaque setFastopenFF (fd : Int32) (qlen : Int32) : IO Bool
@[extern "leanux_srv_fork"] opaque forkFF : IO Int32
@[extern "leanux_srv_getpid"] opaque getpidFF : IO Int32
@[extern "leanux_srv_waitpid_any"] opaque waitpidAnyFF (blocking : Bool) : IO Int32
@[extern "leanux_srv_kill"] opaque killFF (pid sig : Int32) : IO Bool
@[extern "leanux_srv_install_term_handler"] opaque installTermHandlerFF : IO Bool
@[extern "leanux_srv_term_received"] opaque termReceivedFF : IO Bool
@[extern "leanux_srv_exit_process"] opaque exitProcessFF (code : Int32) : IO Bool
@[extern "leanux_srv_nproc"] opaque nprocFF : IO Int32
@[extern "leanux_srv_dup"] opaque dupFF (fd : Int32) : IO Int32
@[extern "leanux_srv_fstat"] opaque fstatFF (fd : Int32) : IO String

/-- 本行程 pid。 -/
def getpid : IO Int32 := getpidFF
/-- 線上 CPU 核數（sysconf _SC_NPROCESSORS_ONLN）。 -/
def nproc : IO Nat := do return (← nprocFF).toNatClampNeg
/-- 是否收到 SIGTERM/SIGINT（需先 installTermHandler）。 -/
def termReceived : IO Bool := termReceivedFF

/-- splice 零拷貝轉發（proxy 用）：回送出量，-1=EAGAIN、-2=錯誤。 -/
def splice (inFd outFd : Int32) (count : Nat) : IO Int64 :=
  spliceFF inFd outFd count.toUInt64

/-- server 設定。 -/
structure Config where
  host : String := "127.0.0.1"
  port : Nat := 8080
  backlog : Nat := 512
  reusePort : Bool := false
  fastOpen : Bool := false
  idleTimeoutMs : Nat := 30000
  maxHeaderBytes : Nat := 65536
  maxBodyBytes : Nat := 16777216
  /-- 同時連線上限（超過直接關閉，防連線洪水）。 -/
  maxConns : Nat := 4096
  /-- 未完成 request 的絕對期限（slowloris 防護：逐 byte 滴入也計時，
      從第一個 byte 起算；0 = 只用 idleTimeoutMs）。 -/
  headerTimeoutMs : Nat := 30000
  /-- 處理滿此 request 數後停止（0 = 無限；測試/benchmark 用）。 -/
  maxRequests : Nat := 0
deriving Repr

/-- 待送檔案區段（sendfile）。 -/
structure FileSend where
  fd : Int32
  offset : Nat
  remaining : Nat
deriving Inhabited

/-- 單一連線狀態。 -/
structure Conn where
  fd : Int32
  inBuf : ByteArray := ByteArray.empty
  outBuf : ByteArray := ByteArray.empty
  outOff : Nat := 0
  fileQueue : List FileSend := []
  closeAfter : Bool := false
  lastActiveMs : Nat := 0
  /-- 目前未完成 request 的首 byte 時間（0 = 無未完成 request）。 -/
  reqStartMs : Nat := 0
  /-- epoll 目前是否含 EPOLLOUT（只在變化時 epoll_ctl，省 syscall）。 -/
  epollOut : Bool := false

/-- HTTP server（已 bind 的 listener + handler）。 -/
structure Server where
  listener : Net.TcpListener
  handler : Request → IO Response
  config : Config

/-- bind listener（port 0 = 系統指派，用 Server.port 查實際埠）。 -/
def bindServer (config : Config) (handler : Request → IO Response) : IO Server := do
  let listener ← Net.TcpListener.bind config.host config.port config.backlog
    config.reusePort
  if config.fastOpen then
    let _ ← setFastopenFF listener.fd 5
  listener.setNonblock
  return ⟨listener, handler, config⟩

def Server.port (srv : Server) : IO Nat := srv.listener.localPort

private abbrev ConnMap := Std.HashMap Int32 Conn

private def findConn (conns : ConnMap) (fd : Int32) : Option Conn := conns[fd]?

private def putConn (conns : ConnMap) (c : Conn) : ConnMap :=
  conns.insert c.fd c

private def dropConn (conns : ConnMap) (fd : Int32) : ConnMap :=
  conns.erase fd

/-- 嘗試把 outBuf + fileSend 送完。回 (更新後 Conn, 是否已送完)。 -/
private def flushConn (c : Conn) : IO (Conn × Bool) := do
  let mut c := c
  while c.outOff < c.outBuf.size do
    let n ← sendFF c.fd c.outBuf c.outOff.toUInt64
    if n == -1 then return (c, false)
    if n < 0 then return ({ c with closeAfter := true }, true)
    c := { c with outOff := c.outOff + n.toNatClampNeg }
  c := { c with outBuf := ByteArray.empty, outOff := 0 }
  let mut queue := c.fileQueue
  while !queue.isEmpty do
    let mut fs := queue.head!
    let mut blocked := false
    while fs.remaining > 0 && !blocked do
      let n ← sendfileFF c.fd fs.fd fs.offset.toInt64 fs.remaining.toUInt64
      if n == -1 then blocked := true
      else if n <= 0 then
        let _ ← srvCloseFF fs.fd
        for rest in queue.tail! do let _ ← srvCloseFF rest.fd
        return ({ c with fileQueue := [], closeAfter := true }, true)
      else
        fs := { fs with offset := fs.offset + n.toNatClampNeg,
                        remaining := fs.remaining - n.toNatClampNeg }
    if blocked then
      return ({ c with fileQueue := fs :: queue.tail! }, false)
    let _ ← srvCloseFF fs.fd
    queue := queue.tail!
  return ({ c with fileQueue := [] }, true)

/-- 靜態檔 fd 快取項目：快取持有 fd，每次 sendfile 用 dup 出的 fd；
    validatedMs 為上次 stat 驗證時間（TTL 內直接 dup，免 open/stat）。 -/
private structure FileCacheEntry where
  fd : Int32
  ino : UInt64
  size : Int64
  mtimeSec : Int64
  mtimeNsec : Int64
  validatedMs : Nat

private initialize fileCacheRef :
    IO.Ref (Std.HashMap String FileCacheEntry) ← IO.mkRef ∅

/-- fd 快取驗證 TTL（ms）：TTL 內檔案被替換/修改可能送出舊 fd 內容
    （比照 nginx open_file_cache 的取捨）；逾時以 stat 比對 ino/mtime/size，
    不符即關閉重開。快取上限 256 項，滿了整批清空。 -/
def fileCacheTtlMs : Nat := 1000

/-- 開檔並入快取（回 dup 出的 fd；快取滿/無 stat 資訊時回原 fd）。 -/
private def openAndCache (path : String) (now : Nat) : IO Int32 := do
  let fd ← openRoFF path
  if fd < 0 then return -1
  let info? ← try some <$> Fs.stat path catch _ => pure none
  match info? with
  | some info =>
    let cache ← fileCacheRef.get
    if cache.size >= 256 then return fd
    fileCacheRef.set (cache.insert path
      ⟨fd, info.ino, info.size, info.mtimeSec, info.mtimeNsec, now⟩)
    let d ← dupFF fd
    return if d >= 0 then d else fd
  | none => return fd

/-- 取得檔案 fd（快取命中 dup、未命中 open 並入快取）。失敗回 -1。 -/
private def acquireFileFd (path : String) : IO Int32 := do
  let now ← IO.monoMsNow
  let cache ← fileCacheRef.get
  match cache[path]? with
  | some e =>
    if now - e.validatedMs < fileCacheTtlMs then
      let d ← dupFF e.fd
      if d >= 0 then return d
    -- 逾時驗證：stat 比對 ino/mtime/size
    let info? ← try some <$> Fs.stat path catch _ => pure none
    match info? with
    | some info =>
      if info.ino == e.ino && info.size == e.size
          && info.mtimeSec == e.mtimeSec && info.mtimeNsec == e.mtimeNsec then
        fileCacheRef.set (cache.insert path { e with validatedMs := now })
        let d ← dupFF e.fd
        if d >= 0 then return d
        return ← openRoFF path
      else
        let _ ← srvCloseFF e.fd
        fileCacheRef.set (cache.erase path)
        return ← openAndCache path now
    | none =>
      let _ ← srvCloseFF e.fd
      fileCacheRef.set (cache.erase path)
      return -1
  | none => openAndCache path now

/-- 把 response 排入連線輸出佇列（file body 取 fd 待 sendfile）。 -/
private def queueResponse (c : Conn) (resp : Response) (keepAlive : Bool) :
    IO Conn := do
  let head := renderHead resp keepAlive
  match resp.body with
  | .bytes data =>
    return { c with outBuf := c.outBuf ++ head ++ data,
                    closeAfter := c.closeAfter || !keepAlive }
  | .file path offset count =>
    if count == 0 then
      return { c with outBuf := c.outBuf ++ head,
                      closeAfter := c.closeAfter || !keepAlive }
    let fd ← acquireFileFd path
    if fd < 0 then
      let err := Response.text 500 "500 Internal Server Error\n"
      return { c with outBuf := c.outBuf ++ renderResponse err keepAlive,
                      closeAfter := c.closeAfter || !keepAlive }
    return { c with outBuf := c.outBuf ++ head,
                    fileQueue := c.fileQueue ++ [⟨fd, offset, count⟩],
                    closeAfter := c.closeAfter || !keepAlive }

/-- 執行事件迴圈，直到 maxRequests 達成或 stopRef 被設 true。回處理的 request 數。 -/
def Server.run (srv : Server) (stopRef : Option (IO.Ref Bool) := none) : IO Nat := do
  let ep ← Net.Epoll.create
  ep.add srv.listener.fd (Net.EPOLLIN ||| Net.EPOLLET)
  let connsRef ← IO.mkRef (∅ : ConnMap)
  let servedRef ← IO.mkRef 0
  let closeConn (fd : Int32) : IO Unit := do
    match findConn (← connsRef.get) fd with
    | some c =>
      for fs in c.fileQueue do let _ ← srvCloseFF fs.fd
    | none => pure ()
    connsRef.modify (dropConn · fd)
    let _ ← Net.closeFF fd
  let mut running := true
  while running do
    let stopped ← match stopRef with
      | some r => r.get
      | none => pure false
    if stopped || (← termReceivedFF) then break
    if srv.config.maxRequests > 0 && (← servedRef.get) >= srv.config.maxRequests then
      break
    let evs ← ep.wait 200 128
    let now ← IO.monoMsNow
    for ev in evs do
      if ev.fd == srv.listener.fd then
        -- accept 到 EAGAIN 為止（ET 必須）
        let mut accepting := true
        while accepting do
          let cfd ← accept4FF srv.listener.fd
          if cfd == -1 then accepting := false
          else if cfd < 0 then accepting := false
          else if (← connsRef.get).size >= srv.config.maxConns then
            let _ ← Net.closeFF cfd
          else
            let _ ← Net.setOptFF cfd Net.IPPROTO_TCP Net.TCP_NODELAY 1
            ep.add cfd (Net.EPOLLIN ||| Net.EPOLLET ||| Net.EPOLLRDHUP)
            connsRef.modify (putConn · { fd := cfd, lastActiveMs := now })
      else
        match findConn (← connsRef.get) ev.fd with
        | none => pure ()
        | some conn0 =>
          let mut c := { conn0 with lastActiveMs := now }
          let mut dead := false
          if ev.readable || ev.error then
            -- 讀到 EAGAIN 為止，逐個解析 pipelined requests
            let mut reading := true
            while reading && !dead do
              let raw ← recvFF c.fd 65536
              if raw.size == 0 then dead := true; reading := false
              else
                match raw.get! 0 with
                | 0 =>
                  if c.inBuf.isEmpty && c.reqStartMs == 0 then
                    c := { c with reqStartMs := now }
                  c := { c with inBuf := c.inBuf ++ raw.extract 1 raw.size }
                  let mut parsing := true
                  while parsing do
                    match parseRequest c.inBuf srv.config.maxHeaderBytes
                        srv.config.maxBodyBytes with
                    | .needMore => parsing := false
                    | .error msg =>
                      let resp := Response.text 400 s!"400 Bad Request: {msg}\n"
                      c ← queueResponse c resp false
                      c := { c with inBuf := ByteArray.empty }
                      parsing := false
                    | .ok req consumed =>
                      c := { c with inBuf := c.inBuf.extract consumed c.inBuf.size }
                      if c.inBuf.isEmpty then c := { c with reqStartMs := 0 }
                      else c := { c with reqStartMs := now }
                      let resp ← try srv.handler req
                        catch _ => pure (Response.text 500 "500 Internal Server Error\n")
                      servedRef.modify (· + 1)
                      c ← queueResponse c resp req.keepAlive
                | 1 => reading := false
                | _ => dead := true; reading := false
          if !dead && (c.outBuf.size > 0 || !c.fileQueue.isEmpty) then
            let _ ← setCorkFF c.fd true
            let (c', done) ← flushConn c
            c := c'
            let _ ← setCorkFF c.fd false
            if done && c.closeAfter then dead := true
            else if !done && !c.epollOut then
              ep.modify c.fd (Net.EPOLLIN ||| Net.EPOLLOUT ||| Net.EPOLLET ||| Net.EPOLLRDHUP)
              c := { c with epollOut := true }
            else if done && c.epollOut then
              ep.modify c.fd (Net.EPOLLIN ||| Net.EPOLLET ||| Net.EPOLLRDHUP)
              c := { c with epollOut := false }
          if dead then closeConn c.fd
          else connsRef.modify (putConn · c)
    -- idle timeout 清掃
    let now2 ← IO.monoMsNow
    for (fd, c) in (← connsRef.get).toList do
      if now2 - c.lastActiveMs > srv.config.idleTimeoutMs then
        closeConn fd
      else if srv.config.headerTimeoutMs > 0 && c.reqStartMs > 0 &&
          now2 - c.reqStartMs > srv.config.headerTimeoutMs then
        closeConn fd
  for (fd, _) in (← connsRef.get).toList do closeConn fd
  ep.close
  srv.listener.close
  servedRef.get

/-- bind + run 一步到位。 -/
def serve (config : Config) (handler : Request → IO Response) : IO Nat := do
  let _ ← installTermHandlerFF
  let srv ← bindServer config handler
  srv.run

/-- 多 worker server：fork `workers` 個子行程，各自以 SO_REUSEPORT
    bind 同一 port 跑 epoll 迴圈（核心分攤 accept，nginx worker 模型）。
    workers = 0 表示核數（sysconf）。
    父行程只做監督：收到 SIGTERM/SIGINT 轉發 SIGTERM 給全部 worker、
    等其優雅退出（5 秒未退補 SIGKILL）後回傳；worker 異常退出自動重生。
    子行程設 PR_SET_PDEATHSIG，父行程被 SIGKILL 也不留孤兒。
    config.port = 0 時父行程先 bind 探測可用埠再關閉（有競態，正式用請給固定 port）。
    maxRequests 在多 worker 下為每 worker 各自計數。 -/
def serveWorkers (config : Config) (workers : Nat)
    (handler : Request → IO Response) : IO Unit := do
  let _ ← installTermHandlerFF
  let n ← if workers == 0 then nproc else pure workers
  let n := max n 1
  let port ← if config.port != 0 then pure config.port
    else do
      let probe ← bindServer { config with port := 0, reusePort := true } handler
      let p ← probe.port
      probe.listener.close
      pure p
  let childConfig := { config with port, reusePort := true }
  let spawnWorker : IO Int32 := do
    (← IO.getStdout).flush
    (← IO.getStderr).flush
    let pid ← forkFF
    if pid == 0 then
      -- 子行程：bind + run，結束直接 _exit（不跑父行程的收尾）
      try
        let srv ← bindServer childConfig handler
        let _ ← srv.run
        let _ ← exitProcessFF 0
      catch e =>
        IO.eprintln s!"leanux worker {← getpidFF} 錯誤：{e}"
        let _ ← exitProcessFF 1
      return 0
    else if pid < 0 then
      throw (IO.userError s!"fork 失敗：{← srvLastError}")
    else return pid
  let mut pids : Array Int32 := #[]
  for _ in [0:n] do pids := pids.push (← spawnWorker)
  -- 父行程監督迴圈
  let mut terminating := false
  let mut termStartMs := 0
  while !pids.isEmpty do
    if !terminating && (← termReceivedFF) then
      terminating := true
      termStartMs ← IO.monoMsNow
      for pid in pids do let _ ← killFF pid 15  -- SIGTERM
    let reaped ← waitpidAnyFF false
    if reaped > 0 then
      pids := pids.filter (· != reaped)
      if !terminating then
        -- worker 異常退出：重生（nginx 模型）
        try pids := pids.push (← spawnWorker)
        catch e => IO.eprintln s!"leanux worker 重生失敗：{e}"
    else
      if terminating && (← IO.monoMsNow) - termStartMs > 5000 then
        for pid in pids do let _ ← killFF pid 9  -- SIGKILL
        termStartMs ← IO.monoMsNow
      IO.sleep 50

end Srv
