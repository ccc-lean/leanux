import Srv.Cache
import Srv.Proxy

/-! ProxyCacheCheck：無參數跑 RESP/store 單元測試；
    `cache <port>` / `echo <port>` / `proxy <port> <upstreamPort>...`
    起 server 供 run-proxycache.sh 以 python socket 實測。 -/

open Srv.Cache

private def ba (s : String) : ByteArray := s.toUTF8

private def respEq (a b : Resp) : Bool := a == b

private def parseOk (s : String) (expected : Resp) : Bool :=
  match parse s.toUTF8 with
  | .ok r next => respEq r expected && next == s.toUTF8.size
  | _ => false

private def execResp (store : Store) (now : Nat) (args : Array String) : Resp :=
  (exec store now (args.map ba)).2

private def unitTests : Array (String × Bool) := Id.run do
  let empty : Store := ∅
  let (s1, _) := exec empty 1000 #[ba "SET", ba "k", ba "v"]
  let (s2, _) := exec s1 1000 #[ba "SET", ba "n", ba "41"]
  let (s3, _) := exec s2 1000 #[ba "INCR", ba "n"]
  let (s4, _) := exec s3 1000 #[ba "SET", ba "tmp", ba "x", ba "PX", ba "500"]
  let cmdBytes := Resp.encodeCommand #[ba "SET", ba "a", ba "b c"]
  let pipelined := Resp.encodeCommand #[ba "PING"] ++ Resp.encodeCommand #[ba "GET", ba "k"]
  let pipeOk := match parse pipelined with
    | .ok _ next =>
        match parse (pipelined.extract next pipelined.size) with
        | .ok r _ => (commandArgs r) == some #[ba "GET", ba "k"]
        | _ => false
    | _ => false
  return #[
    ("resp simple", parseOk "+OK\r\n" (.simple "OK")),
    ("resp error", parseOk "-ERR bad\r\n" (.error "ERR bad")),
    ("resp integer", parseOk ":42\r\n" (.integer 42)),
    ("resp bulk", parseOk "$3\r\nfoo\r\n" (.bulk (some (ba "foo")))),
    ("resp bulk null", parseOk "$-1\r\n" (.bulk none)),
    ("resp array", parseOk "*2\r\n$3\r\nGET\r\n$1\r\nk\r\n"
      (.array (some #[.bulk (some (ba "GET")), .bulk (some (ba "k"))]))),
    ("resp incomplete", match parse (ba "$5\r\nfo") with | .incomplete => true | _ => false),
    ("resp bad tag", match parse (ba "?x\r\n") with | .error _ => true | _ => false),
    ("encodeCommand roundtrip",
      match parse cmdBytes with
      | .ok r next => next == cmdBytes.size &&
          (commandArgs r) == some #[ba "SET", ba "a", ba "b c"]
      | _ => false),
    ("resp pipelining", pipeOk),
    ("ping", respEq (execResp empty 0 #["PING"]) (.simple "PONG")),
    ("ping msg", respEq (execResp empty 0 #["ping", "hi"]) (.bulk (some (ba "hi")))),
    ("set/get", respEq (execResp s1 1000 #["GET", "k"]) (.bulk (some (ba "v")))),
    ("get missing", respEq (execResp s1 1000 #["GET", "nope"]) (.bulk none)),
    ("incr", respEq (execResp s3 1000 #["GET", "n"]) (.bulk (some (ba "42")))),
    ("incr new", respEq (execResp empty 0 #["INCR", "c"]) (.integer 1)),
    ("incr non-int", match execResp s1 1000 #["INCR", "k"] with
      | .error _ => true | _ => false),
    ("del count", respEq (execResp s3 1000 #["DEL", "k", "nope", "n"]) (.integer 2)),
    ("expire alive", respEq (execResp s4 1200 #["GET", "tmp"]) (.bulk (some (ba "x")))),
    ("expire gone", respEq (execResp s4 1600 #["GET", "tmp"]) (.bulk none)),
    ("ttl no expire", respEq (execResp s1 1000 #["TTL", "k"]) (.integer (-1))),
    ("ttl missing", respEq (execResp s1 1000 #["TTL", "nope"]) (.integer (-2))),
    ("ttl positive", match execResp s4 1000 #["TTL", "tmp"] with
      | .integer n => n == 1 | _ => false),
    ("unknown cmd", match execResp empty 0 #["FLUSHALL"] with
      | .error _ => true | _ => false),
    ("arity", match execResp empty 0 #["GET"] with
      | .error _ => true | _ => false)
  ]

private def echoServer (port : Nat) : IO Unit := do
  let listener ← Net.TcpListener.bind "127.0.0.1" port
  while true do
    let conn ← listener.accept
    let mut done := false
    while !done do
      let chunk ← conn.recv 16384
      if chunk.isEmpty then done := true
      else let _ ← conn.sendAll chunk
    try conn.close catch _ => pure ()

def main (args : List String) : IO UInt32 := do
  match args with
  | ["cache", port] => Srv.Cache.serve "127.0.0.1" port.toNat!; return 0
  | ["echo", port] => echoServer port.toNat!; return 0
  | "proxy" :: port :: upstreams =>
      Srv.Proxy.serve "127.0.0.1" port.toNat!
        (upstreams.toArray.map fun p => ⟨"127.0.0.1", p.toNat!⟩)
      return 0
  | _ =>
      let mut passed := 0
      for (name, ok) in unitTests do
        if ok then passed := passed + 1
        IO.println s!"{if ok then "PASS" else "FAIL"} {name}"
      IO.println s!"{passed}/{unitTests.size} passed"
      return if passed == unitTests.size then 0 else 1
