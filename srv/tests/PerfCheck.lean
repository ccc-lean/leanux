import Srv.Http
import Srv.Server
import Srv.Static
import Srv.Proxy
import Net.Socket

/-! PerfCheck（v0.5）：供 run-perf.sh 以 shell/python 驅動。
    workers <port> <n> <root>：serveWorkers 多 worker
    single <port> <root>：單 worker serve（wrk 對照）
    proxy <port> <upstreamPort>：splice proxy（連線池預設開）
    echo-id <port>：echo server，每連線編號，首包回 "conn<id>:" 前綴
      （驗證連線池重用：兩次 client 經 proxy 應看到同一 conn id） -/

open Srv

def handler (root : String) : Request → IO Response := fun req =>
  if req.target == "/hello" then pure (Response.text 200 "hello leanux\n")
  else if req.target.startsWith "/static/" then
    staticHandler root { req with target := (req.target.drop 7).toString }
  else pure Response.notFound

private def echoId (port : Nat) : IO Unit := do
  let listener ← Net.TcpListener.bind "127.0.0.1" port
  let counter ← IO.mkRef 0
  while true do
    let conn ← listener.accept
    counter.modify (· + 1)
    let id ← counter.get
    let task ← IO.asTask (prio := .dedicated) do
      let mut first := true
      let mut done := false
      while !done do
        let chunk ← conn.recv 65536
        if chunk.isEmpty then done := true
        else
          if first then
            let _ ← conn.sendAll (s!"conn{id}:".toUTF8 ++ chunk)
            first := false
          else let _ ← conn.sendAll chunk
      try conn.close catch _ => pure ()
    let _ := task

def main (args : List String) : IO UInt32 := do
  match args with
  | ["workers", port, n, root] =>
      IO.println "READY"
      (← IO.getStdout).flush
      serveWorkers { port := port.toNat!, backlog := 512 } n.toNat! (handler root)
      IO.println "STOPPED"
      return 0
  | ["single", port, root] =>
      IO.println "READY"
      (← IO.getStdout).flush
      let _ ← serve { port := port.toNat!, backlog := 512 } (handler root)
      return 0
  | ["proxy", port, upstream] =>
      Srv.Proxy.serve "127.0.0.1" port.toNat! #[⟨"127.0.0.1", upstream.toNat!⟩]
      return 0
  | ["echo-id", port] => echoId port.toNat!; return 0
  | _ => IO.eprintln "usage: PerfCheck workers|single|proxy|echo-id ..."; return 2
