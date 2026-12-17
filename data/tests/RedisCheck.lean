import Data.Redis
import Srv.Cache

/-! RedisCheck：同一組命令對真 redis-server 與 leanux Srv.Cache 各跑一遍
    （互通驗證）；hash/list/set/pipeline/pubsub 對真 redis 驗
    （Srv.Cache 只支援 PING/SET/GET/DEL/EXPIRE/TTL/INCR）。
    用法：RedisCheck <redisPort> <cachePort>
    cache server 由本程式以 Srv.Cache.Server 背景啟動（IO.asTask）。 -/

open Data.Redis

def check (name : String) (ok : Bool) : IO Bool := do
  IO.println s!"{if ok then "PASS" else "FAIL"} {name}"
  (← IO.getStdout).flush
  return ok

/-- 互通命令組：兩邊都必須通過。 -/
def interopSuite (label : String) (port : Nat) : IO (Array Bool) := do
  let c ← connect "127.0.0.1" port
  let mut rs : Array Bool := #[]
  rs := rs.push (← check s!"{label} PING" ((← c.ping) == "PONG"))
  c.set "leanux:k1" "v1"
  rs := rs.push (← check s!"{label} SET/GET" ((← c.get "leanux:k1") == some "v1"))
  rs := rs.push (← check s!"{label} GET missing" ((← c.get "leanux:nope") == none))
  rs := rs.push (← check s!"{label} INCR" ((← c.incr "leanux:cnt") == 1))
  rs := rs.push (← check s!"{label} INCR 2" ((← c.incr "leanux:cnt") == 2))
  rs := rs.push (← check s!"{label} EXPIRE" (← c.expire "leanux:k1" 100))
  let t ← c.ttl "leanux:k1"
  rs := rs.push (← check s!"{label} TTL range" (0 < t && t ≤ 100))
  c.set "leanux:tmp" "x" 1
  IO.sleep 1200
  rs := rs.push (← check s!"{label} expiry" ((← c.get "leanux:tmp") == none))
  rs := rs.push (← check s!"{label} DEL" ((← c.del #["leanux:k1", "leanux:cnt"]) == 2))
  -- binary-safe value
  let bin : ByteArray := ⟨#[0, 1, 2, 255, 10, 13]⟩
  let _ ← c.commandBytes #["SET".toUTF8, "leanux:bin".toUTF8, bin]
  let got ← c.commandBytes #["GET".toUTF8, "leanux:bin".toUTF8]
  rs := rs.push (← check s!"{label} binary value"
    (match got with | .bulk (some b) => b == bin | _ => false))
  let _ ← c.del #["leanux:bin"]
  c.close
  return rs

/-- 真 redis 專屬：hash/list/set/pipeline/pubsub。 -/
def redisOnlySuite (port : Nat) : IO (Array Bool) := do
  let c ← connect "127.0.0.1" port
  let mut rs : Array Bool := #[]
  let _ ← c.del #["leanux:h", "leanux:l", "leanux:s"]
  let _ ← c.hset "leanux:h" "name" "lean"
  let _ ← c.hset "leanux:h" "ver" "4.36"
  let h ← c.hgetall "leanux:h"
  rs := rs.push (← check "redis HSET/HGETALL"
    (h.contains ("name", "lean") && h.contains ("ver", "4.36") && h.size == 2))
  let _ ← c.lpush "leanux:l" #["a", "b", "c"]
  rs := rs.push (← check "redis LPUSH/LRANGE"
    ((← c.lrange "leanux:l" 0 (-1)) == #[some "c", some "b", some "a"]))
  let _ ← c.sadd "leanux:s" #["x", "y", "x"]
  let sm ← c.smembers "leanux:s"
  rs := rs.push (← check "redis SADD/SMEMBERS"
    (sm.size == 2 && sm.contains (some "x") && sm.contains (some "y")))
  -- pipeline：一次送 4 筆
  let replies ← c.pipeline #[
    #["SET", "leanux:p", "1"], #["INCR", "leanux:p"],
    #["INCR", "leanux:p"], #["GET", "leanux:p"]]
  rs := rs.push (← check "redis pipeline"
    (replies.size == 4 && respStr replies[3]! == some "3"))
  -- pub/sub：訂閱連線 + 另一連線 publish
  let sub ← connect "127.0.0.1" port
  let n ← sub.subscribe #["leanux:chan"]
  rs := rs.push (← check "redis SUBSCRIBE" (n == 1))
  let receivers ← c.publish "leanux:chan" "hello-pubsub"
  rs := rs.push (← check "redis PUBLISH receivers" (receivers == 1))
  let (chan, payload) ← sub.nextMessage
  rs := rs.push (← check "redis pub/sub message"
    (chan == "leanux:chan" && payload == "hello-pubsub"))
  sub.close
  let _ ← c.del #["leanux:h", "leanux:l", "leanux:s", "leanux:p"]
  c.close
  return rs

def main (args : List String) : IO UInt32 := do
  let redisPort := (args[0]?.bind (·.toNat?)).getD 16380
  let cachePort := (args[1]?.bind (·.toNat?)).getD 16381
  -- 背景啟動 leanux Srv.Cache
  let srv ← Srv.Cache.Server.start "127.0.0.1" cachePort
  let _ ← IO.asTask (Srv.Cache.Server.run srv)
  IO.sleep 200
  let mut all : Array Bool := #[]
  all := all ++ (← interopSuite "redis" redisPort)
  all := all ++ (← interopSuite "cache" cachePort)
  all := all ++ (← redisOnlySuite redisPort)
  let passed := all.filter id |>.size
  IO.println s!"{passed}/{all.size} passed"
  (← IO.getStdout).flush
  -- cache server 背景 task 會讓 runtime 不退出，直接 exit
  IO.Process.exit (if passed == all.size then 0 else 1)
