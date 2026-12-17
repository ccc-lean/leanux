import Net.Socket
import Net.Epoll
import Std.Data.HashMap

/-! # Srv.Cache — Redis 風格 KV cache server（leanux v0.2.5）

    RESP 協定子集（PING/SET/GET/DEL/EXPIRE/TTL/INCR）：
    - 純 Lean RESP 解析/編碼 + 純函數 store 執行（可單元測試、可證明）
    - epoll 單執行緒事件迴圈 server（Net.Epoll，edge-triggered，
      比照 Redis 單執行緒模型；連線狀態含 in/out buffer，
      out 未送完時註冊 EPOLLOUT）
    key 以 String 存（UTF-8），value 為任意 ByteArray。 -/

namespace Srv.Cache

/-- RESP 值。bulk/array 的 none = null（`$-1` / `*-1`）。 -/
inductive Resp where
  | simple (s : String)
  | error (s : String)
  | integer (n : Int)
  | bulk (b : Option ByteArray)
  | array (a : Option (Array Resp))
deriving Inhabited, BEq

namespace Resp

def encode : Resp → ByteArray
  | .simple s => s!"+{s}\r\n".toUTF8
  | .error s => s!"-{s}\r\n".toUTF8
  | .integer n => s!":{n}\r\n".toUTF8
  | .bulk none => "$-1\r\n".toUTF8
  | .bulk (some b) => s!"${b.size}\r\n".toUTF8 ++ b ++ "\r\n".toUTF8
  | .array none => "*-1\r\n".toUTF8
  | .array (some a) =>
      a.foldl (fun acc r => acc ++ encode r) s!"*{a.size}\r\n".toUTF8

/-- 把命令參數編成 RESP array of bulk strings（client 用）。 -/
def encodeCommand (args : Array ByteArray) : ByteArray :=
  encode (.array (some (args.map fun b => .bulk (some b))))

end Resp

/-- 解析結果：ok（值 + 下一個未消費位置）/ 資料不足 / 格式錯誤。 -/
inductive ParseResult where
  | ok (r : Resp) (next : Nat)
  | incomplete
  | error (msg : String)
deriving Inhabited

/-- 從 i 找 CRLF，回 CRLF 起始位置。 -/
private def findCRLF (b : ByteArray) (i : Nat) : Option Nat := Id.run do
  let mut j := i
  while j + 1 < b.size do
    if b.get! j == 13 && b.get! (j + 1) == 10 then return some j
    j := j + 1
  return none

/-- RESP 資源上限（比照 Redis proto-max-bulk-len 512MB，array 另設上限）。 -/
def maxBulkBytes : Nat := 536870912
def maxArrayLen : Nat := 1048576
/-- 單行（simple/error/integer/長度行）上限。 -/
def maxLineBytes : Nat := 65536

private def parseIntBytes (b : ByteArray) (i j : Nat) : Option Int :=
  (String.fromUTF8? (b.extract i j)).bind (·.toInt?)

/-- RESP 解析（fuel 保證終止；巢狀 array 遞迴消耗 fuel）。 -/
def parseFuel : Nat → ByteArray → Nat → ParseResult
  | 0, _, _ => .error "RESP 巢狀過深"
  | fuel + 1, b, i =>
    if i >= b.size then .incomplete
    else
      let tag := b.get! i
      match findCRLF b (i + 1) with
      | none =>
        if b.size - i > maxLineBytes then .error "RESP 行過長" else .incomplete
      | some j =>
        if j - i > maxLineBytes then .error "RESP 行過長"
        else
        let line := b.extract (i + 1) j
        let after := j + 2
        if tag == 43 then
          match String.fromUTF8? line with
          | some t => .ok (.simple t) after
          | none => .error "RESP simple 非 UTF-8"
        else if tag == 45 then
          match String.fromUTF8? line with
          | some t => .ok (.error t) after
          | none => .error "RESP error 非 UTF-8"
        else if tag == 58 then                                                -- :
          match parseIntBytes b (i + 1) j with
          | some n => .ok (.integer n) after
          | none => .error "RESP integer 格式錯誤"
        else if tag == 36 then                                                -- $
          match parseIntBytes b (i + 1) j with
          | none => .error "RESP bulk 長度格式錯誤"
          | some len =>
            if len < -1 then .error "RESP bulk 長度無效"
            else if len == -1 then .ok (.bulk none) after
            else if len.toNat > maxBulkBytes then .error "RESP bulk 過大"
            else
              let n := len.toNat
              if after + n + 2 > b.size then .incomplete
              else if b.get! (after + n) != 13 || b.get! (after + n + 1) != 10 then
                .error "RESP bulk 結尾缺 CRLF"
              else .ok (.bulk (some (b.extract after (after + n)))) (after + n + 2)
        else if tag == 42 then                                                -- *
          match parseIntBytes b (i + 1) j with
          | none => .error "RESP array 長度格式錯誤"
          | some len =>
            if len < -1 then .error "RESP array 長度無效"
            else if len == -1 then .ok (.array none) after
            else if len.toNat > maxArrayLen then .error "RESP array 過大"
            else
              Id.run do
                let mut elems : Array Resp := #[]
                let mut pos := after
                let mut result : ParseResult := .incomplete
                let mut done := false
                let mut remaining := len.toNat
                while remaining > 0 && !done do
                  remaining := remaining - 1
                  match parseFuel fuel b pos with
                  | .ok r next => elems := elems.push r; pos := next
                  | .incomplete => result := .incomplete; done := true
                  | .error m => result := .error m; done := true
                if done then return result
                return .ok (.array (some elems)) pos
        else .error s!"RESP 未知型別標籤 {tag}"

/-- 解析一筆 RESP（可為串流中的前綴；next 指出消費長度，支援 pipelining）。 -/
def parse (b : ByteArray) : ParseResult := parseFuel (b.size + 1) b 0

/-- RESP array of bulk → 命令參數；格式不符回 none。 -/
def commandArgs : Resp → Option (Array ByteArray)
  | .array (some elems) =>
      elems.foldl (fun acc r => match acc, r with
        | some args, .bulk (some b) => some (args.push b)
        | _, _ => none) (some #[])
  | _ => none

/-! ## KV store（純函數） -/

structure Entry where
  value : ByteArray
  /-- 到期時間（monotonic ms）；none = 不到期。 -/
  expireAtMs : Option Nat
deriving Inhabited

abbrev Store := Std.HashMap String Entry

def Entry.alive (e : Entry) (nowMs : Nat) : Bool :=
  match e.expireAtMs with
  | none => true
  | some t => nowMs < t

/-- 取存活中的值（已到期視為不存在）。 -/
def getValue (store : Store) (nowMs : Nat) (key : String) : Option ByteArray :=
  match store[key]? with
  | some e => if e.alive nowMs then some e.value else none
  | none => none

/-- 定理：SET（無到期）後立刻 GET 必得原值。 -/
theorem getValue_set (store : Store) (nowMs : Nat) (key : String) (v : ByteArray) :
    getValue (store.insert key ⟨v, none⟩) nowMs key = some v := by
  simp [getValue, Entry.alive]

/-- 定理：到期是單調的——已到期者之後永遠到期。 -/
theorem expired_mono (e : Entry) {t₁ t₂ : Nat} (h : t₁ ≤ t₂)
    (hexp : e.alive t₁ = false) : e.alive t₂ = false := by
  unfold Entry.alive at *
  match h' : e.expireAtMs with
  | none => simp [h'] at hexp
  | some t =>
    simp only [h'] at hexp ⊢
    simp only [decide_eq_false_iff_not, Nat.not_lt] at hexp ⊢
    omega

/-- bytes → String（latin1 對映，永不 panic 且保持 byte 區別性）。 -/
private def bytesToString (b : ByteArray) : String :=
  String.ofList (b.toList.map fun c => Char.ofNat c.toNat)

private def upperAscii (b : ByteArray) : String :=
  bytesToString ⟨b.data.map fun c => if 97 ≤ c && c ≤ 122 then c - 32 else c⟩

private def arityError (cmd : String) : Resp :=
  .error s!"ERR wrong number of arguments for '{cmd}' command"

/-- 執行一筆命令（純函數；nowMs 為 monotonic 毫秒，由 server 注入）。
    支援 PING/SET（EX/PX）/GET/DEL/EXPIRE/TTL/INCR。 -/
def exec (store : Store) (nowMs : Nat) (args : Array ByteArray) : Store × Resp :=
  if h : args.size = 0 then (store, .error "ERR empty command")
  else
    let cmd := upperAscii args[0]
    let keyOf (i : Nat) : String := bytesToString args[i]!
    match cmd with
    | "PING" =>
        if args.size == 1 then (store, .simple "PONG")
        else if args.size == 2 then (store, .bulk (some args[1]!))
        else (store, arityError "ping")
    | "SET" =>
        if args.size < 3 then (store, arityError "set")
        else
          -- 選項：EX 秒 / PX 毫秒
          let opts := (args.extract 3 args.size).toList
          let rec parseOpts : List ByteArray → Option (Option Nat) → Option (Option Nat)
            | [], acc => acc
            | o :: n :: rest, _ =>
                match upperAscii o, ((String.fromUTF8? n).getD "").toNat? with
                | "EX", some sec => parseOpts rest (some (some (nowMs + sec * 1000)))
                | "PX", some ms => parseOpts rest (some (some (nowMs + ms)))
                | _, _ => none
            | _, _ => none
          match parseOpts opts (some none) with
          | none => (store, .error "ERR syntax error")
          | some expire =>
              (store.insert (keyOf 1) ⟨args[2]!, expire⟩, .simple "OK")
    | "GET" =>
        if args.size != 2 then (store, arityError "get")
        else (store, .bulk (getValue store nowMs (keyOf 1)))
    | "DEL" =>
        if args.size < 2 then (store, arityError "del")
        else
          let (store', count) := (args.extract 1 args.size).foldl
            (fun (st : Store × Nat) k =>
              let ks := (String.fromUTF8? k).getD ""
              match getValue st.1 nowMs ks with
              | some _ => (st.1.erase ks, st.2 + 1)
              | none => (st.1.erase ks, st.2)) (store, 0)
          (store', .integer count)
    | "EXPIRE" =>
        if args.size != 3 then (store, arityError "expire")
        else
          match ((String.fromUTF8? args[2]!).getD "").toInt? with
          | none => (store, .error "ERR value is not an integer or out of range")
          | some sec =>
              match store[keyOf 1]? with
              | some e =>
                  if e.alive nowMs then
                    if sec ≤ 0 then (store.erase (keyOf 1), .integer 1)
                    else (store.insert (keyOf 1)
                      ⟨e.value, some (nowMs + sec.toNat * 1000)⟩, .integer 1)
                  else (store, .integer 0)
              | none => (store, .integer 0)
    | "TTL" =>
        if args.size != 2 then (store, arityError "ttl")
        else
          match store[keyOf 1]? with
          | some e =>
              if !e.alive nowMs then (store, .integer (-2))
              else match e.expireAtMs with
                | none => (store, .integer (-1))
                | some t => (store, .integer ((t - nowMs + 999) / 1000))
          | none => (store, .integer (-2))
    | "INCR" =>
        if args.size != 2 then (store, arityError "incr")
        else
          match getValue store nowMs (keyOf 1) with
          | none =>
              (store.insert (keyOf 1) ⟨"1".toUTF8, none⟩, .integer 1)
          | some v =>
              match ((String.fromUTF8? v).getD "").toInt? with
              | none => (store, .error "ERR value is not an integer or out of range")
              | some n =>
                  let expire := (store[keyOf 1]?).bind (·.expireAtMs)
                  (store.insert (keyOf 1) ⟨s!"{n + 1}".toUTF8, expire⟩,
                    .integer (n + 1))
    | _ => (store, .error s!"ERR unknown command '{cmd}'")

/-! ## epoll 單執行緒 server -/

private structure Client where
  stream : Net.Stream
  inBuf : ByteArray := ByteArray.empty
  outBuf : ByteArray := ByteArray.empty
  closeAfterFlush : Bool := false

structure Server where
  listener : Net.TcpListener
  epoll : Net.Epoll
  store : IO.Ref Store
  clients : IO.Ref (Std.HashMap Int32 Client)

private def ignoreErr (act : IO α) : IO Unit := do
  try let _ ← act catch _ => pure ()

namespace Server

def start (host : String := "127.0.0.1") (port : Nat := 6379) : IO Server := do
  let listener ← Net.TcpListener.bind host port
  listener.setNonblock
  let epoll ← Net.Epoll.create
  epoll.add listener.fd (Net.EPOLLIN ||| Net.EPOLLET)
  return ⟨listener, epoll, ← IO.mkRef (∅ : Store), ← IO.mkRef ∅⟩

def port (srv : Server) : IO Nat := srv.listener.localPort

private def closeClient (srv : Server) (fd : Int32) : IO Unit := do
  let clients ← srv.clients.get
  if let some c := clients[fd]? then
    ignoreErr (srv.epoll.remove fd)
    ignoreErr c.stream.close
    srv.clients.set (clients.erase fd)

/-- 盡力送出 outBuf；未送完註冊 EPOLLOUT，送完且標記關閉則關連線。 -/
private def flush (srv : Server) (fd : Int32) : IO Unit := do
  let mut done := false
  while !done do
    let clients ← srv.clients.get
    match clients[fd]? with
    | none => done := true
    | some c =>
      if c.outBuf.isEmpty then
        if c.closeAfterFlush then srv.closeClient fd
        done := true
      else
        let n ← Net.sendFF fd c.outBuf
        if n > 0 then
          let rest := c.outBuf.extract n.toNatClampNeg c.outBuf.size
          srv.clients.set (clients.insert fd { c with outBuf := rest })
          if rest.isEmpty then
            ignoreErr (srv.epoll.modify fd
              (Net.EPOLLIN ||| Net.EPOLLRDHUP ||| Net.EPOLLET))
            if c.closeAfterFlush then srv.closeClient fd
            done := true
          -- rest 非空：迴圈繼續送
        else if n == 0 then
          srv.closeClient fd; done := true
        else
          let err ← Net.lastError
          if err.contains "temporarily" || err.contains "would block" then
            ignoreErr (srv.epoll.modify fd
              (Net.EPOLLIN ||| Net.EPOLLOUT ||| Net.EPOLLRDHUP ||| Net.EPOLLET))
          else srv.closeClient fd
          done := true

/-- cache server 連線上限與單連線輸入緩衝上限。 -/
def maxClients : Nat := 10000
def maxInBufBytes : Nat := 67108864

private def acceptLoop (srv : Server) : IO Unit := do
  let mut done := false
  while !done do
    try
      let stream ← srv.listener.accept
      if (← srv.clients.get).size >= maxClients then
        ignoreErr stream.close
        continue
      stream.setNonblock
      ignoreErr (stream.setNodelay)
      srv.epoll.add stream.fd (Net.EPOLLIN ||| Net.EPOLLRDHUP ||| Net.EPOLLET)
      let clients ← srv.clients.get
      srv.clients.set (clients.insert stream.fd { stream := stream })
    catch _ => done := true   -- EAGAIN：ET 模式讀乾了

private def handleReadable (srv : Server) (fd : Int32) : IO Unit := do
  let mut eof := false
  let mut done := false
  while !done do
    let chunk ← Net.recvFF fd 16384
    if chunk.isEmpty then done := true   -- EAGAIN 或 EOF，由 RDHUP/HUP 事件收尾
    else
      let clients ← srv.clients.get
      match clients[fd]? with
      | none => done := true; eof := true
      | some c =>
          let newBuf := c.inBuf ++ chunk
          if newBuf.size > maxInBufBytes then
            srv.clients.set (clients.insert fd
              { c with inBuf := ByteArray.empty,
                       outBuf := c.outBuf ++ (Resp.error "ERR input buffer too large").encode,
                       closeAfterFlush := true })
            done := true
          else
            srv.clients.set (clients.insert fd { c with inBuf := newBuf })
  if !eof then
    -- 逐筆解析 inBuf（支援 pipelining）
    let mut parsing := true
    while parsing do
      let clients ← srv.clients.get
      match clients[fd]? with
      | none => parsing := false
      | some c =>
          if c.inBuf.isEmpty then parsing := false
          else
            match parse c.inBuf with
            | .incomplete => parsing := false
            | .error msg =>
                srv.clients.set (clients.insert fd
                  { c with inBuf := ByteArray.empty,
                           outBuf := c.outBuf ++ (Resp.error msg).encode,
                           closeAfterFlush := true })
                parsing := false
            | .ok resp next =>
                let rest := c.inBuf.extract next c.inBuf.size
                let reply ← match commandArgs resp with
                  | none => pure (Resp.error "ERR Protocol error: expected array of bulk strings")
                  | some args => do
                      let now ← IO.monoMsNow
                      let store ← srv.store.get
                      let (store', r) := exec store now args
                      srv.store.set store'
                      pure r
                let clients' ← srv.clients.get
                if let some c' := clients'[fd]? then
                  srv.clients.set (clients'.insert fd
                    { c' with inBuf := rest, outBuf := c'.outBuf ++ reply.encode })
                else parsing := false
    srv.flush fd

/-- 處理一輪 epoll 事件（timeoutMs -1 = 阻塞等）。 -/
def step (srv : Server) (timeoutMs : Int32 := -1) : IO Unit := do
  let evs ← srv.epoll.wait timeoutMs
  for ev in evs do
    if ev.fd == srv.listener.fd then srv.acceptLoop
    else
      if ev.readable then srv.handleReadable ev.fd
      if ev.writable then srv.flush ev.fd
      if ev.events &&& (Net.EPOLLRDHUP ||| Net.EPOLLHUP ||| Net.EPOLLERR) != 0 then
        -- 對端關閉：先把已讀資料的回覆送出再關
        srv.flush ev.fd
        let clients ← srv.clients.get
        match clients[ev.fd]? with
        | some c => if c.outBuf.isEmpty then srv.closeClient ev.fd
                    else srv.clients.set (clients.insert ev.fd
                           { c with closeAfterFlush := true })
        | none => pure ()

/-- 事件迴圈（阻塞）。 -/
def run (srv : Server) : IO Unit := do
  while true do srv.step

def close (srv : Server) : IO Unit := do
  let clients ← srv.clients.get
  for (fd, _) in clients.toList do srv.closeClient fd
  ignoreErr srv.listener.close
  ignoreErr srv.epoll.close

end Server

/-- 起 cache server 並阻塞跑事件迴圈。 -/
def serve (host : String := "127.0.0.1") (port : Nat := 6379) : IO Unit := do
  let srv ← Server.start host port
  srv.run

end Srv.Cache
