import Srv.Cache
import Net.Socket

/-! # Data.Redis — Redis client（leanux v1.1）

    RESP2 client，複用 `Srv.Cache.Resp` 解析/編碼（與 leanux 自家
    Srv.Cache server 共用同一套 RESP 實作，互通測試同時驗兩邊）。
    同步阻塞 API：每命令送出後讀一筆回覆；pipeline 一次送多筆；
    pub/sub 訂閱後逐筆讀訊息。 -/

namespace Data.Redis

open Srv.Cache

/-- 一條 Redis 連線（含未消費的回覆 buffer，支援 pipeline/pubsub）。 -/
structure Conn where
  stream : Net.Stream
  buf : IO.Ref ByteArray

namespace Conn

/-- 從 buffer 讀一筆完整 RESP 回覆（不足時 recv 補齊）。 -/
partial def readResp (c : Conn) : IO Resp := do
  let buf ← c.buf.get
  match parse buf with
  | .ok r next =>
      c.buf.set (buf.extract next buf.size)
      return r
  | .error msg => throw (IO.userError s!"Redis RESP 解析錯誤：{msg}")
  | .incomplete =>
      let chunk ← c.stream.recv 65536
      if chunk.isEmpty then
        throw (IO.userError "Redis 連線被對端關閉")
      c.buf.set (buf ++ chunk)
      c.readResp

/-- 送一筆命令（字串參數），回原始 Resp；error 回覆拋例外。 -/
def command (c : Conn) (args : Array String) : IO Resp := do
  let _ ← c.stream.sendAll (Resp.encodeCommand (args.map String.toUTF8))
  let r ← c.readResp
  match r with
  | .error msg => throw (IO.userError s!"Redis error: {msg}")
  | _ => return r

/-- 送一筆命令（ByteArray 參數，binary-safe）。 -/
def commandBytes (c : Conn) (args : Array ByteArray) : IO Resp := do
  let _ ← c.stream.sendAll (Resp.encodeCommand args)
  let r ← c.readResp
  match r with
  | .error msg => throw (IO.userError s!"Redis error: {msg}")
  | _ => return r

/-- Pipeline：一次送出多筆命令，依序讀回全部回覆。 -/
def pipeline (c : Conn) (cmds : Array (Array String)) : IO (Array Resp) := do
  let payload := cmds.foldl
    (fun acc args => acc ++ Resp.encodeCommand (args.map String.toUTF8))
    ByteArray.empty
  let _ ← c.stream.sendAll payload
  let mut out : Array Resp := #[]
  for _ in cmds do
    out := out.push (← c.readResp)
  return out

end Conn

/-- 連線（預設 127.0.0.1:6379）。auth 非空時送 AUTH；db 非 0 時送 SELECT。 -/
def connect (host : String := "127.0.0.1") (port : Nat := 6379)
    (auth : String := "") (db : Nat := 0) : IO Conn := do
  let stream ← Net.tcpConnect host port
  let conn : Conn := ⟨stream, ← IO.mkRef ByteArray.empty⟩
  unless auth.isEmpty do
    let _ ← conn.command #["AUTH", auth]
  unless db == 0 do
    let _ ← conn.command #["SELECT", toString db]
  return conn

namespace Conn

def close (c : Conn) : IO Unit := c.stream.close

end Conn

/-! ## 回覆萃取助手 -/

def respStr : Resp → Option String
  | .simple s => some s
  | .bulk (some b) => String.fromUTF8? b
  | _ => none

def respInt : Resp → Option Int
  | .integer n => some n
  | _ => none

def respArr : Resp → Option (Array Resp)
  | .array (some a) => some a
  | _ => none

/-- array of bulk → Array (Option String)（LRANGE/SMEMBERS 用）。 -/
def respStrs : Resp → Array (Option String)
  | .array (some a) => a.map fun
      | .bulk (some b) => String.fromUTF8? b
      | .simple s => some s
      | _ => none
  | _ => #[]

/-! ## 命令（型別化包裝） -/

namespace Conn

def ping (c : Conn) : IO String := do
  return (respStr (← c.command #["PING"])).getD ""

def set (c : Conn) (key value : String) (expireSec : Nat := 0) : IO Unit := do
  let args := if expireSec == 0 then #["SET", key, value]
    else #["SET", key, value, "EX", toString expireSec]
  let _ ← c.command args

def get (c : Conn) (key : String) : IO (Option String) := do
  return respStr (← c.command #["GET", key])

def del (c : Conn) (keys : Array String) : IO Int := do
  return (respInt (← c.command (#["DEL"] ++ keys))).getD 0

def expire (c : Conn) (key : String) (sec : Nat) : IO Bool := do
  return (respInt (← c.command #["EXPIRE", key, toString sec])).getD 0 == 1

def ttl (c : Conn) (key : String) : IO Int := do
  return (respInt (← c.command #["TTL", key])).getD (-2)

def incr (c : Conn) (key : String) : IO Int := do
  return (respInt (← c.command #["INCR", key])).getD 0

def hset (c : Conn) (key field value : String) : IO Int := do
  return (respInt (← c.command #["HSET", key, field, value])).getD 0

/-- HGETALL → (field, value) 陣列。 -/
def hgetall (c : Conn) (key : String) : IO (Array (String × String)) := do
  let flat := respStrs (← c.command #["HGETALL", key])
  let mut out : Array (String × String) := #[]
  let mut i := 0
  while i + 1 < flat.size do
    out := out.push (flat[i]!.getD "", flat[i + 1]!.getD "")
    i := i + 2
  return out

def lpush (c : Conn) (key : String) (values : Array String) : IO Int := do
  return (respInt (← c.command (#["LPUSH", key] ++ values))).getD 0

def lrange (c : Conn) (key : String) (start stop : Int) :
    IO (Array (Option String)) := do
  return respStrs (← c.command #["LRANGE", key, toString start, toString stop])

def sadd (c : Conn) (key : String) (members : Array String) : IO Int := do
  return (respInt (← c.command (#["SADD", key] ++ members))).getD 0

def smembers (c : Conn) (key : String) : IO (Array (Option String)) := do
  return respStrs (← c.command #["SMEMBERS", key])

def publish (c : Conn) (channel message : String) : IO Int := do
  return (respInt (← c.command #["PUBLISH", channel, message])).getD 0

/-! ## Pub/Sub

    訂閱後連線進入 pub/sub 模式：用 `nextMessage` 逐筆讀
    （阻塞）。同一連線不可再送一般命令（Redis 限制）。 -/

/-- 訂閱頻道；回目前訂閱數。 -/
def subscribe (c : Conn) (channels : Array String) : IO Int := do
  let _ ← c.stream.sendAll
    (Resp.encodeCommand ((#["SUBSCRIBE"] ++ channels).map String.toUTF8))
  let mut count : Int := 0
  for _ in channels do
    let r ← c.readResp
    -- 回覆形如 [subscribe, channel, count]
    match respArr r with
    | some a => count := (a[2]?.bind respInt).getD count
    | none => pure ()
  return count

/-- 讀下一筆 pub/sub 訊息 → (channel, payload)；非 message 幀跳過重讀。 -/
partial def nextMessage (c : Conn) : IO (String × String) := do
  let r ← c.readResp
  match respStrs r with
  | #[some "message", some channel, some payload] => return (channel, payload)
  | _ => c.nextMessage

end Conn

end Data.Redis
