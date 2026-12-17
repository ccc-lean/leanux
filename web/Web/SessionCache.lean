import Web.Core
import Srv.Cache
import Net.Socket

/-! # Web.SessionCache — session 接 Srv.Cache 後端（leanux v0.9）
    RESP client 子集：每次 get/set 開一條短連線（簡單、無共享狀態；
    高頻場景應改連線池）。key = `sess:{sid}:{key}`，TTL 3600 秒。 -/
namespace Web

/-- 對 cache server 送一個命令、讀回應（短連線）。 -/
def cacheCmd (host : String) (port : Nat) (args : Array ByteArray) :
    IO (Option Srv.Cache.Resp) := do
  try
    let stream ← Net.tcpConnect host port
    let _ ← stream.sendAll (Srv.Cache.Resp.encodeCommand args)
    let mut buf := ByteArray.empty
    let mut result : Option Srv.Cache.Resp := none
    while result.isNone do
      let chunk ← stream.recv 8192
      if chunk.isEmpty then break
      buf := buf ++ chunk
      match Srv.Cache.parse buf with
      | .ok resp _ => result := some resp
      | .incomplete => pure ()
      | .error _ => break
    try stream.close catch _ => pure ()
    return result
  catch _ => return none

/-- session middleware（Cache 後端版）：介面同 Web.session，
    資料存 Srv.Cache（或相容 RESP 的 Redis 子集），多 process 可共享。 -/
def sessionCache (host : String := "127.0.0.1") (port : Nat := 6379)
    (ttlSec : Nat := 3600) : IO Middleware := do
  let counter ← IO.mkRef 0
  return fun app req => do
    let existing := req.cookie "sid"
    -- 格式不符我方 sid 者重新發放（fixation 防護；cache 後端無法列舉已知 sid）
    let pair : String × Bool ←
      if existing.isEmpty || !validSessionId existing then
        pure (← newSessionId counter, true)
      else pure (existing, false)
    let sid := pair.1
    let sess : Session :=
      { get := fun key => do
          match ← cacheCmd host port
              #["GET".toUTF8, s!"sess:{sid}:{key}".toUTF8] with
          | some (.bulk (some data)) => return (String.fromUTF8? data)
          | _ => return none,
        set := fun key value => do
          let _ ← cacheCmd host port
            #["SET".toUTF8, s!"sess:{sid}:{key}".toUTF8, value.toUTF8,
              "EX".toUTF8, (toString ttlSec).toUTF8]
          pure () }
    let resp ← app { req with session := sess }
    if pair.2 then return resp.withCookie "sid" sid else return resp

end Web
