import Net.Socket
import Net.Epoll
import Std.Data.HashMap

/-! # Srv.Proxy — TCP reverse proxy（leanux v0.2.5，v0.5 splice 零拷貝）

    accept → 連 upstream → epoll 雙向轉發；多 upstream 輪詢（round-robin）
    + 健康檢查（定期 connect 探測，不健康者跳過，全部不健康時仍嘗試）。

    v0.5 轉發方式：splice 零拷貝——每方向一條 pipe，
    client →(splice)→ pipe →(splice)→ upstream，資料不進 user space。
    splice 失敗（-2）時該方向 fallback 回 buffer 轉發（recv→outBuf→send），
    並計入 stats.fallbacks。連線 epoll 用 level-triggered（pipe 滿時
    暫時解除 EPOLLIN 防 busy loop，pipeBytes 上限 256KB 背壓）。

    連線池（idle pool 子集）：client 乾淨關閉（雙向已排空、upstream 未 EOF、
    雙向都有資料往來）時 upstream 連線回池重用，每 upstream 上限 poolSize 條、
    idle 逾 30 秒或 checkout 時 peek 驗證失敗即棄用。
    誠實限制：通用 TCP 無法判斷「回應是否完整」，回池假設 client 關閉即
    交易完成（HTTP/1.0 式）；half-close 後等回應的協定請設 poolSize := 0。
    upstream connect 仍為阻塞式（連到不回應的遠端會卡事件迴圈）。 -/

namespace Srv.Proxy

@[extern "leanux_srv_splice"]
opaque spliceFF (inFd outFd : Int32) (count : UInt64) : IO Int64
@[extern "leanux_srv_pipe"] opaque pipeFF : IO Int64
@[extern "leanux_srv_close"] opaque srvCloseFF (fd : Int32) : IO Bool
@[extern "leanux_srv_peek"] opaque peekFF (fd : Int32) : IO Int32

structure Upstream where
  host : String
  port : Nat
deriving Repr, Inhabited

private structure Conn where
  stream : Net.Stream
  peer : Int32
  isClient : Bool
  upstreamIdx : Nat
  /-- 本方向 splice 中繼 pipe（-1 = 無/fallback）。 -/
  pipeR : Int32 := -1
  pipeW : Int32 := -1
  pipeBytes : Nat := 0
  /-- fallback buffer（splice 失敗方向的待送資料，存在目的地連線上）。 -/
  outBuf : ByteArray := ByteArray.empty
  useSplice : Bool := true
  srcEof : Bool := false
  peerShutdown : Bool := false
  sentBytes : Nat := 0

structure Server where
  listener : Net.TcpListener
  epoll : Net.Epoll
  upstreams : Array Upstream
  healthy : IO.Ref (Array Bool)
  counter : IO.Ref Nat
  lastProbeMs : IO.Ref Nat
  conns : IO.Ref (Std.HashMap Int32 Conn)
  /-- 每 upstream 的 idle 連線池（stream, 入池時間 ms）。 -/
  pool : IO.Ref (Array (Array (Net.Stream × Nat)))
  poolSize : Nat
  /-- (splice 轉發 bytes, fallback 方向數, 連線池重用數)。 -/
  statsRef : IO.Ref (Nat × Nat × Nat)

private def ignoreErr (act : IO α) : IO Unit := do
  try let _ ← act catch _ => pure ()

/-- 健康探測：connect 成功即健康（隨即關閉）。阻塞式。 -/
def probe (u : Upstream) : IO Bool := do
  try
    let s ← Net.tcpConnect u.host u.port
    ignoreErr s.close
    return true
  catch _ => return false

namespace Server

def start (host : String) (port : Nat) (upstreams : Array Upstream)
    (poolSize : Nat := 8) : IO Server := do
  let listener ← Net.TcpListener.bind host port
  listener.setNonblock
  let epoll ← Net.Epoll.create
  epoll.add listener.fd (Net.EPOLLIN ||| Net.EPOLLET)
  let healthy ← upstreams.mapM probe
  return ⟨listener, epoll, upstreams, ← IO.mkRef healthy, ← IO.mkRef 0,
    ← IO.mkRef (← IO.monoMsNow), ← IO.mkRef ∅,
    ← IO.mkRef (Array.replicate upstreams.size #[]), poolSize,
    ← IO.mkRef (0, 0, 0)⟩

def port (srv : Server) : IO Nat := srv.listener.localPort

/-- (splice bytes, fallback 方向數, 連線池重用數)。 -/
def stats (srv : Server) : IO (Nat × Nat × Nat) := srv.statsRef.get

/-- 重新探測全部 upstream 健康狀態。 -/
def refreshHealth (srv : Server) : IO Unit := do
  srv.healthy.set (← srv.upstreams.mapM probe)
  srv.lastProbeMs.set (← IO.monoMsNow)

/-- 輪詢挑下一個 upstream（跳過不健康者；全不健康則照輪詢挑）。 -/
private def pick (srv : Server) : IO (Option Nat) := do
  let n := srv.upstreams.size
  if n == 0 then return none
  let start ← srv.counter.get
  srv.counter.set (start + 1)
  let healthy ← srv.healthy.get
  for i in [0:n] do
    let idx := (start + i) % n
    if healthy[idx]! then return some idx
  return some (start % n)

private def closePipes (c : Conn) : IO Unit := do
  if c.pipeR >= 0 then let _ ← srvCloseFF c.pipeR
  if c.pipeW >= 0 then let _ ← srvCloseFF c.pipeW

private def closePair (srv : Server) (fd : Int32) : IO Unit := do
  let conns ← srv.conns.get
  if let some c := conns[fd]? then
    let peer := c.peer
    ignoreErr (srv.epoll.remove fd)
    closePipes c
    ignoreErr c.stream.close
    let conns' := conns.erase fd
    if let some pc := conns'[peer]? then
      ignoreErr (srv.epoll.remove peer)
      closePipes pc
      ignoreErr pc.stream.close
      srv.conns.set (conns'.erase peer)
    else srv.conns.set conns'

/-- 依目前狀態重算每條連線的 epoll 事件（LT 模式防 busy loop）：
    pipe 滿或已 EOF 解除 EPOLLIN；有待送資料才要 EPOLLOUT。 -/
private def refreshEvents (srv : Server) : IO Unit := do
  let conns ← srv.conns.get
  for (fd, c) in conns.toList do
    let peerPipe := (conns[c.peer]?).map (·.pipeBytes) |>.getD 0
    let evIn : UInt32 :=
      if c.srcEof || c.pipeBytes >= 262144 then 0 else Net.EPOLLIN
    let evOut : UInt32 :=
      if peerPipe > 0 || !c.outBuf.isEmpty then Net.EPOLLOUT else 0
    ignoreErr (srv.epoll.modify fd (evIn ||| evOut ||| Net.EPOLLRDHUP))

/-- 把 source 方向 pipe 內資料 splice 到目的地 fd；回是否存活。 -/
private def drainPipe (srv : Server) (srcFd : Int32) : IO Bool := do
  let mut alive := true
  let mut done := false
  while !done do
    let conns ← srv.conns.get
    match conns[srcFd]? with
    | none => done := true; alive := false
    | some c =>
      if c.pipeBytes == 0 || c.pipeR < 0 then done := true
      else
        let n ← spliceFF c.pipeR c.peer 65536
        if n > 0 then
          srv.conns.set (conns.insert srcFd
            { c with pipeBytes := c.pipeBytes - min c.pipeBytes n.toNatClampNeg })
          srv.statsRef.modify fun (b, f, r) => (b + n.toNatClampNeg, f, r)
        else if n == -1 then done := true        -- 目的地暫時寫不進
        else if n == 0 then done := true         -- pipe 空（理論上不該）
        else srv.closePair srcFd; done := true; alive := false
  return alive

/-- 送出目的地 outBuf（fallback 路徑；pipe 未排空前不送，保順序）。 -/
private def flushBuf (srv : Server) (fd : Int32) : IO Unit := do
  let mut done := false
  while !done do
    let conns ← srv.conns.get
    match conns[fd]? with
    | none => done := true
    | some c =>
      let peerPipe := (conns[c.peer]?).map (·.pipeBytes) |>.getD 0
      if c.outBuf.isEmpty || peerPipe > 0 then done := true
      else
        let n ← Net.sendFF fd c.outBuf
        if n > 0 then
          let rest := c.outBuf.extract n.toNatClampNeg c.outBuf.size
          srv.conns.set (conns.insert fd { c with outBuf := rest })
          if rest.isEmpty then done := true
        else if n == 0 then srv.closePair fd; done := true
        else
          let err ← Net.lastError
          if err.contains "temporarily" || err.contains "would block" then
            done := true
          else srv.closePair fd; done := true

/-- 一方向 EOF 且排空後的收尾：回池 / 關 pair / shutdown peer 寫端。 -/
private def checkFinish (srv : Server) (fd : Int32) : IO Unit := do
  let conns ← srv.conns.get
  match conns[fd]? with
  | none => pure ()
  | some c =>
    match conns[c.peer]? with
    | none => srv.closePair fd
    | some pc =>
      if c.srcEof && c.pipeBytes == 0 && pc.outBuf.isEmpty then
        if pc.srcEof && pc.pipeBytes == 0 && c.outBuf.isEmpty then
          srv.closePair fd
        else if c.isClient && srv.poolSize > 0 && !pc.srcEof
            && pc.pipeBytes == 0 && c.outBuf.isEmpty
            && c.sentBytes > 0 && pc.sentBytes > 0 then
          -- client 乾淨關閉：upstream 回池（假設交易完成，見檔頭限制）
          ignoreErr (srv.epoll.remove fd)
          ignoreErr (srv.epoll.remove c.peer)
          closePipes c
          closePipes pc
          ignoreErr c.stream.close
          srv.conns.set ((conns.erase fd).erase c.peer)
          let pool ← srv.pool.get
          let idle := pool[c.upstreamIdx]!
          if idle.size < srv.poolSize then
            srv.pool.set (pool.set! c.upstreamIdx
              (idle.push (pc.stream, ← IO.monoMsNow)))
          else ignoreErr pc.stream.close
        else if !c.peerShutdown then
          ignoreErr (Net.shutdownFF c.peer Net.SHUT_WR)
          srv.conns.set (conns.insert fd { c with peerShutdown := true })

/-- splice 方向讀取：src → pipe → peer，盡量一次排空。 -/
private def handleSplice (srv : Server) (fd : Int32) : IO Unit := do
  let mut done := false
  let mut iter := 0
  while !done && iter < 256 do
    iter := iter + 1
    let conns ← srv.conns.get
    match conns[fd]? with
    | none => done := true
    | some c =>
      if c.srcEof then done := true
      else if c.pipeBytes >= 262144 then
        let _ ← srv.drainPipe fd
        done := true
      else
        let n ← spliceFF fd c.pipeW 65536
        if n > 0 then
          srv.conns.set (conns.insert fd
            { c with pipeBytes := c.pipeBytes + n.toNatClampNeg,
                     sentBytes := c.sentBytes + n.toNatClampNeg })
          let _ ← srv.drainPipe fd
        else if n == 0 then
          srv.conns.set (conns.insert fd { c with srcEof := true })
          done := true
        else if n == -1 then done := true
        else
          -- splice 失敗：本方向 fallback buffer 轉發（pipe 殘量先排空保順序）
          srv.statsRef.modify fun (b, f, r) => (b, f + 1, r)
          srv.conns.set (conns.insert fd { c with useSplice := false })
          done := true

/-- fallback buffer 方向讀取（v0.2.5 路徑）。 -/
private def handleBuffer (srv : Server) (fd : Int32) : IO Unit := do
  let mut done := false
  while !done do
    let conns ← srv.conns.get
    match conns[fd]? with
    | none => done := true
    | some c =>
      if c.srcEof then done := true
      else
        let chunk ← Net.recvFF fd 16384
        if chunk.isEmpty then
          -- EAGAIN 或 EOF：以 peek 區分（0=EOF）
          if (← peekFF fd) == 0 then
            srv.conns.set (conns.insert fd { c with srcEof := true })
          done := true
        else
          match conns[c.peer]? with
          | none => done := true
          | some pc =>
            srv.conns.set ((conns.insert fd
              { c with sentBytes := c.sentBytes + chunk.size }).insert c.peer
              { pc with outBuf := pc.outBuf ++ chunk })
            srv.flushBuf c.peer

private def handleReadable (srv : Server) (fd : Int32) : IO Unit := do
  let conns ← srv.conns.get
  match conns[fd]? with
  | none => pure ()
  | some c =>
    if c.useSplice && c.pipeW >= 0 then srv.handleSplice fd
    else srv.handleBuffer fd
    -- fallback 後可能還有資料可讀（LT 會再通知，這裡直接續讀一輪）
    let conns' ← srv.conns.get
    if let some c' := conns'[fd]? then
      if !c'.useSplice && !c'.srcEof && c.useSplice then srv.handleBuffer fd
    srv.checkFinish fd
    let conns'' ← srv.conns.get
    if let some c'' := conns''[fd]? then srv.checkFinish c''.peer

/-- 從連線池取 idle upstream（peek 驗證 + idle 逾時棄用）。 -/
private def checkoutPool (srv : Server) (idx : Nat) :
    IO (Option Net.Stream) := do
  let mut result : Option Net.Stream := none
  let mut searching := true
  while searching do
    let pool ← srv.pool.get
    let idle := pool[idx]!
    match idle[idle.size - 1]? with
    | none => searching := false
    | some (stream, since) =>
      srv.pool.set (pool.set! idx idle.pop)
      let now ← IO.monoMsNow
      if now - since > 30000 || (← peekFF stream.fd) != 1 then
        ignoreErr stream.close
      else
        srv.statsRef.modify fun (b, f, r) => (b, f, r + 1)
        result := some stream
        searching := false
  return result

private def mkPipe : IO (Int32 × Int32) := do
  let packed ← pipeFF
  if packed < 0 then return (-1, -1)
  return ((packed >>> 32).toInt32, (packed &&& 0xffffffff).toInt32)

private def acceptLoop (srv : Server) : IO Unit := do
  let mut done := false
  while !done do
    try
      let client ← srv.listener.accept
      -- 依輪詢順序嘗試 upstream（先池後新連），失敗標記不健康並換下一個
      let mut upstreamStream : Option (Net.Stream × Nat) := none
      for _ in [0:srv.upstreams.size] do
        if upstreamStream.isNone then
          match ← srv.pick with
          | none => pure ()
          | some idx =>
              match ← srv.checkoutPool idx with
              | some s => upstreamStream := some (s, idx)
              | none =>
                let u := srv.upstreams[idx]!
                try upstreamStream := some (← Net.tcpConnect u.host u.port, idx)
                catch _ =>
                  let healthy ← srv.healthy.get
                  srv.healthy.set (healthy.set! idx false)
      match upstreamStream with
      | none => ignoreErr client.close
      | some (upstream, idx) =>
          client.setNonblock
          upstream.setNonblock
          ignoreErr client.setNodelay
          ignoreErr upstream.setNodelay
          let (cr, cw) ← mkPipe
          let (ur, uw) ← mkPipe
          srv.epoll.add client.fd (Net.EPOLLIN ||| Net.EPOLLRDHUP)
          srv.epoll.add upstream.fd (Net.EPOLLIN ||| Net.EPOLLRDHUP)
          let conns ← srv.conns.get
          srv.conns.set ((conns.insert client.fd
            { stream := client, peer := upstream.fd, isClient := true,
              upstreamIdx := idx, pipeR := cr, pipeW := cw,
              useSplice := cr >= 0 }).insert upstream.fd
            { stream := upstream, peer := client.fd, isClient := false,
              upstreamIdx := idx, pipeR := ur, pipeW := uw,
              useSplice := ur >= 0 })
    catch _ => done := true   -- accept EAGAIN（ET 讀乾）

/-- 處理一輪 epoll 事件；每 5 秒做一次健康探測。 -/
def step (srv : Server) (timeoutMs : Int32 := 1000) : IO Unit := do
  let now ← IO.monoMsNow
  if now - (← srv.lastProbeMs.get) ≥ 5000 then srv.refreshHealth
  let evs ← srv.epoll.wait timeoutMs
  for ev in evs do
    if ev.fd == srv.listener.fd then srv.acceptLoop
    else
      if ev.readable
          || ev.events &&& (Net.EPOLLRDHUP ||| Net.EPOLLHUP ||| Net.EPOLLERR) != 0 then
        srv.handleReadable ev.fd
      if ev.writable then
        let conns ← srv.conns.get
        if let some c := conns[ev.fd]? then
          let _ ← srv.drainPipe c.peer
          srv.flushBuf ev.fd
          srv.checkFinish c.peer
          srv.checkFinish ev.fd
  srv.refreshEvents

def run (srv : Server) : IO Unit := do
  while true do srv.step

def close (srv : Server) : IO Unit := do
  let conns ← srv.conns.get
  for (fd, _) in conns.toList do srv.closePair fd
  for idle in ← srv.pool.get do
    for (stream, _) in idle do ignoreErr stream.close
  ignoreErr srv.listener.close
  ignoreErr srv.epoll.close

end Server

/-- 起 reverse proxy 並阻塞跑事件迴圈。 -/
def serve (host : String) (port : Nat) (upstreams : Array Upstream)
    (poolSize : Nat := 8) : IO Unit := do
  let srv ← Server.start host port upstreams poolSize
  srv.run

end Srv.Proxy
