import Web.Core
import Web.Crypto
import Net.Socket

/-! # Web.Ws — WebSocket（RFC 6455）+ SSE + serveFull（leanux v0.9）
    Srv epoll server 的 handler 模型無法接管連線，故 serveFull 自有
    thread-per-connection 迴圈：一般 HTTP 交 App、Upgrade 交 WS handler、
    SSE 路由串流送出。限制：連線數 = 執行緒數，不適合大量閒置連線
    （聊天室/即時推播子集適用；高併發仍用 Web.serve epoll 版）。 -/
namespace Web

/-! ## Frame 編解碼（純函數） -/

structure WsFrame where
  fin : Bool
  opcode : Nat
  payload : ByteArray
deriving Inhabited

/-- 解析一個 frame（client 遮罩自動解開）。不足回 none。 -/
def parseWsFrame (buf : ByteArray) : Option (WsFrame × Nat) := Id.run do
  if buf.size < 2 then return none
  let b0 := buf[0]!.toNat
  let b1 := buf[1]!.toNat
  let fin := b0 &&& 0x80 != 0
  let opcode := b0 &&& 0x0f
  let masked := b1 &&& 0x80 != 0
  let len0 := b1 &&& 0x7f
  let mut pos := 2
  let mut len := len0
  if len0 == 126 then
    if buf.size < pos + 2 then return none
    len := buf[pos]!.toNat * 256 + buf[pos+1]!.toNat
    pos := pos + 2
  else if len0 == 127 then
    if buf.size < pos + 8 then return none
    len := 0
    for i in List.range 8 do len := len * 256 + buf[pos+i]!.toNat
    pos := pos + 8
  let mut mask : Array UInt8 := #[]
  if masked then
    if buf.size < pos + 4 then return none
    mask := #[buf[pos]!, buf[pos+1]!, buf[pos+2]!, buf[pos+3]!]
    pos := pos + 4
  if buf.size < pos + len then return none
  let mut payload := ByteArray.empty
  for i in List.range len do
    let byte := buf[pos+i]!
    payload := payload.push (if masked then byte ^^^ mask[i % 4]! else byte)
  return some (⟨fin, opcode, payload⟩, pos + len)

/-- 產生 server frame（不遮罩）。opcode: 1 text、2 binary、8 close、9 ping、10 pong。 -/
def encodeWsFrame (opcode : Nat) (payload : ByteArray) (fin : Bool := true) :
    ByteArray := Id.run do
  let mut out := ByteArray.empty
  out := out.push ((if fin then 0x80 else 0) + opcode).toUInt8
  let len := payload.size
  if len < 126 then
    out := out.push len.toUInt8
  else if len < 65536 then
    out := out.push 126
    out := out.push (len / 256).toUInt8
    out := out.push (len % 256).toUInt8
  else
    out := out.push 127
    for i in List.range 8 do
      out := out.push ((len >>> ((7 - i) * 8)) &&& 0xff).toUInt8
  return out ++ payload

/-- 產生 client frame（遮罩，測試/客戶端用）。 -/
def encodeWsClientFrame (opcode : Nat) (payload : ByteArray)
    (maskKey : UInt32 := 0x12345678) : ByteArray := Id.run do
  let mask : Array UInt8 := #[(maskKey >>> 24).toUInt8, (maskKey >>> 16).toUInt8,
    (maskKey >>> 8).toUInt8, maskKey.toUInt8]
  let mut out := ByteArray.empty
  out := out.push (0x80 + opcode).toUInt8
  let len := payload.size
  if len < 126 then out := out.push (0x80 + len).toUInt8
  else if len < 65536 then
    out := out.push (0x80 + 126).toUInt8
    out := out.push (len / 256).toUInt8
    out := out.push (len % 256).toUInt8
  else
    out := out.push (0x80 + 127).toUInt8
    for i in List.range 8 do
      out := out.push ((len >>> ((7 - i) * 8)) &&& 0xff).toUInt8
  for m in mask do out := out.push m
  for i in List.range len do
    out := out.push (payload[i]! ^^^ mask[i % 4]!)
  return out

theorem wsFrame_roundtrip :
    (parseWsFrame (encodeWsClientFrame 1 "hi".toUTF8)).map
      (fun (f, _) => String.fromUTF8! f.payload) = some "hi" := by
  native_decide

/-! ## 連線與廣播 hub -/

structure WsConn where
  stream : Net.Stream
  id : Nat
  bufRef : IO.Ref ByteArray
  fragRef : IO.Ref (Option (Nat × ByteArray))

def WsConn.sendText (conn : WsConn) (s : String) : IO Unit := do
  let _ ← conn.stream.sendAll (encodeWsFrame 1 s.toUTF8)

def WsConn.sendBinary (conn : WsConn) (data : ByteArray) : IO Unit := do
  let _ ← conn.stream.sendAll (encodeWsFrame 2 data)

/-- 讀下一則完整訊息（自動回 pong、組裝 fragment；close/EOF 回 none）。 -/
partial def WsConn.recvMessage (conn : WsConn) : IO (Option (Nat × ByteArray)) := do
  let buf ← conn.bufRef.get
  -- 資源上限：單 frame/組裝訊息 ≤ 16MB；client frame 必須遮罩（RFC 6455 §5.1）
  if buf.size > 16777216 + 14 then return none
  if buf.size >= 2 && buf[1]!.toNat &&& 0x80 == 0 then return none
  match parseWsFrame buf with
  | some (frame, consumed) =>
    conn.bufRef.set (buf.extract consumed buf.size)
    match frame.opcode with
    | 8 => -- close：回 close 後結束
      try let _ ← conn.stream.sendAll (encodeWsFrame 8 frame.payload)
      catch _ => pure ()
      return none
    | 9 => -- ping → pong
      let _ ← conn.stream.sendAll (encodeWsFrame 10 frame.payload)
      conn.recvMessage
    | 10 => conn.recvMessage
    | 0 => -- continuation
      match ← conn.fragRef.get with
      | some (op, acc) =>
        if acc.size + frame.payload.size > 16777216 then return none
        let acc := acc ++ frame.payload
        if frame.fin then
          conn.fragRef.set none
          return some (op, acc)
        else
          conn.fragRef.set (some (op, acc))
          conn.recvMessage
      | none => conn.recvMessage
    | op =>
      if frame.fin then return some (op, frame.payload)
      else
        conn.fragRef.set (some (op, frame.payload))
        conn.recvMessage
  | none =>
    let chunk ← conn.stream.recv 16384
    if chunk.isEmpty then return none
    conn.bufRef.set (buf ++ chunk)
    conn.recvMessage

def WsConn.recvText (conn : WsConn) : IO (Option String) := do
  match ← conn.recvMessage with
  | some (_, payload) => return String.fromUTF8? payload
  | none => return none

/-- 廣播 hub（聊天室用）：加入/離開/全體廣播。 -/
structure WsHub where
  membersRef : IO.Ref (List (Nat × Net.Stream))
  counterRef : IO.Ref Nat

def WsHub.new : IO WsHub := do
  return ⟨← IO.mkRef [], ← IO.mkRef 0⟩

def WsHub.join (hub : WsHub) (stream : Net.Stream) : IO Nat := do
  let id ← hub.counterRef.modifyGet fun n => (n + 1, n + 1)
  hub.membersRef.modify (fun ms => (id, stream) :: ms)
  return id

def WsHub.leave (hub : WsHub) (id : Nat) : IO Unit :=
  hub.membersRef.modify (fun ms => ms.filter (·.1 != id))

def WsHub.count (hub : WsHub) : IO Nat := do
  return (← hub.membersRef.get).length

/-- 廣播文字訊息（送失敗的成員自動移除）。 -/
def WsHub.broadcast (hub : WsHub) (s : String) : IO Unit := do
  let members ← hub.membersRef.get
  let frame := encodeWsFrame 1 s.toUTF8
  for (id, stream) in members do
    try let _ ← stream.sendAll frame
    catch _ => hub.leave id

abbrev WsHandler := Request → WsConn → IO Unit

/-- WS 路由宣告：`Web.ws "/chat" handler`。 -/
structure WsRoute where
  pattern : String
  handler : WsHandler

def ws (pattern : String) (h : WsHandler) : WsRoute := ⟨pattern, h⟩

/-! ## SSE -/

/-- SSE 事件格式化（data 多行自動拆）。 -/
def sseEvent (data : String) (event : String := "") : String :=
  (if event.isEmpty then "" else s!"event: {event}\n") ++
  String.join ((data.splitOn "\n").map fun line => s!"data: {line}\n") ++ "\n"

/-- SSE handler：emit 送一個事件（可多次、間隔 sleep 自行控制）。 -/
abbrev SseHandler := Request → (String → IO Unit) → IO Unit

structure SseRoute where
  pattern : String
  handler : SseHandler

def sse (pattern : String) (h : SseHandler) : SseRoute := ⟨pattern, h⟩

/-! ## serveFull：HTTP + WS + SSE 同 port -/

private def segList (path : String) : List String :=
  (path.splitOn "/").filter (!·.isEmpty)

private def matchRoute {α : Type} (routes : List (String × α)) (path : String) :
    Option (α × List (String × String)) :=
  routes.findSome? fun (pattern, h) =>
    (matchPath (segList pattern) (segList path)).map fun params => (h, params)

private partial def connLoop (app : App) (wsRoutes : List WsRoute)
    (sseRoutes : List SseRoute) (stream : Net.Stream) (buf : ByteArray) :
    IO Unit := do
  match Srv.parseRequest buf with
  | .needMore =>
    let chunk ← stream.recv 16384
    if chunk.isEmpty then stream.close
    else connLoop app wsRoutes sseRoutes stream (buf ++ chunk)
  | .error _ =>
    let _ ← stream.sendAll (Srv.renderResponse
      (Srv.Response.text 400 "400 Bad Request\n") false)
    stream.close
  | .ok srvReq consumed =>
    let rest := buf.extract consumed buf.size
    -- v1.8：填真實 peer IP（rate limit / access log 用）
    let req := { ofSrv srvReq with remoteAddr := peerIp (← stream.peerAddr) }
    let upgrade := (req.header "upgrade").toLower
    if Srv.containsStr upgrade "websocket" then
      match matchRoute (wsRoutes.map fun r => (r.pattern, r.handler)) req.path with
      | some (handler, params) =>
        let key := req.header "sec-websocket-key"
        let resp := "HTTP/1.1 101 Switching Protocols\r\n" ++
          "Upgrade: websocket\r\nConnection: Upgrade\r\n" ++
          s!"Sec-WebSocket-Accept: {wsAcceptKey key}\r\n\r\n"
        let _ ← stream.sendAll resp.toUTF8
        let conn : WsConn := ⟨stream, 0, ← IO.mkRef rest, ← IO.mkRef none⟩
        try handler { req with params } conn
        catch e => IO.eprintln s!"[web] ws handler 例外：{e}"
        try stream.close catch _ => pure ()
      | none =>
        let _ ← stream.sendAll (Srv.renderResponse
          (Srv.Response.text 404 "404 Not Found\n") false)
        stream.close
    else
      match matchRoute (sseRoutes.map fun r => (r.pattern, r.handler)) req.path with
      | some (handler, params) =>
        let head := "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n" ++
          "Cache-Control: no-cache\r\nConnection: close\r\n\r\n"
        let _ ← stream.sendAll head.toUTF8
        let emit : String → IO Unit := fun data => do
          let _ ← stream.sendAll (sseEvent data).toUTF8
        try handler { req with params } emit
        catch e => IO.eprintln s!"[web] sse handler 例外：{e}"
        try stream.close catch _ => pure ()
      | none =>
        let resp ← recover app req
        let srvResp : Srv.Response :=
          { status := resp.status, headers := resp.headers, body := resp.body }
        match resp.body with
        | .file path offset count =>
          -- serveFull 不做 sendfile：讀檔送出（子集）
          let data ← IO.FS.readFile path |>.map String.toUTF8
          let slice := data.extract offset (offset + count)
          let _ ← stream.sendAll (Srv.renderResponse
            { srvResp with body := .bytes slice } srvReq.keepAlive)
        | .bytes _ =>
          let _ ← stream.sendAll (Srv.renderResponse srvResp srvReq.keepAlive)
        if srvReq.keepAlive then
          connLoop app wsRoutes sseRoutes stream rest
        else stream.close

/-- 啟動完整 server（HTTP App + WS 路由 + SSE 路由，thread-per-connection）。 -/
def serveFull (port : Nat) (app : App) (wsRoutes : List WsRoute := [])
    (sseRoutes : List SseRoute := []) : IO Unit := do
  let listener ← Net.TcpListener.bind "127.0.0.1" port
  IO.println s!"leanux web (full) listening on http://127.0.0.1:{port}"
  while true do
    let stream ← listener.accept
    let _ ← IO.asTask (prio := .dedicated) do
      try connLoop app wsRoutes sseRoutes stream ByteArray.empty
      catch _ => try stream.close catch _ => pure ()

end Web
