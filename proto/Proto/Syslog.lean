import Net.Socket
import Proto.Dhcp
/-! # Proto.Syslog — syslog server 子集（leanux v1.4）
    RFC 3164（<PRI>Mmm dd hh:mm:ss host app: msg）與 RFC 5424 子集解析，
    UDP server 落地檔案。 -/
namespace Proto.Syslog

structure Entry where
  facility : Nat := 0
  severity : Nat := 0
  timestamp : String := ""
  host : String := ""
  app : String := ""
  msg : String := ""
deriving Repr, DecidableEq

def severityName : Nat → String
  | 0 => "emerg" | 1 => "alert" | 2 => "crit" | 3 => "err"
  | 4 => "warning" | 5 => "notice" | 6 => "info" | _ => "debug"

/-- 解析 <PRI> 前綴，回 (pri, rest)。 -/
def parsePri (s : String) : Option (Nat × String) :=
  if s.startsWith "<" then
    match (s.drop 1).toString.splitOn ">" with
    | pri :: rest => pri.toNat?.map fun p => (p, ">".intercalate rest)
    | _ => none
  else none

/-- 解析一則 syslog（3164 為主；5424 的 version+timestamp+host+app 子集）。 -/
def parse (s : String) : Option Entry := do
  let (pri, rest) ← parsePri s.trimAscii.toString
  let facility := pri / 8
  let severity := pri % 8
  -- RFC5424: "1 2026-12-17T20:00:00Z host app pid msgid - msg"
  if rest.startsWith "1 " then
    match (rest.drop 2).toString.splitOn " " with
    | ts :: host :: app :: _pid :: _msgid :: "-" :: msgParts =>
      return { facility, severity, timestamp := ts, host, app, msg := " ".intercalate msgParts }
    | _ => return { facility, severity, msg := rest }
  else
    -- RFC3164: "Dec 17 20:00:00 host app[pid]: msg"（日期欄寬不一，取前 15 字元）
    if rest.length >= 16 then
      let ts := (rest.take 15).toString
      let after := (rest.drop 16).trimAscii.toString
      match after.splitOn " " with
      | host :: appMsg =>
        let joined := " ".intercalate appMsg
        match joined.splitOn ": " with
        | app :: msgParts =>
          return { facility, severity, timestamp := ts.trimAscii.toString, host, app := (app.splitOn "[").head!, msg := ": ".intercalate msgParts }
        | _ => return { facility, severity, timestamp := ts.trimAscii.toString, host, msg := joined }
      | _ => return { facility, severity, msg := rest }
    else return { facility, severity, msg := rest }

def format (e : Entry) : String :=
  s!"<{e.facility * 8 + e.severity}>{e.timestamp} {e.host} {e.app}: {e.msg}"

/-- UDP server：收 maxMsgs 則，append 到檔案（若給），回 entries。 -/
def serveUdp (host : String := "127.0.0.1") (port : Nat := 514)
    (file : Option String := none) (maxMsgs : Nat := 0) : IO (List Entry) := do
  let sock ← Net.UdpSocket.bind host port
  let mut entries : List Entry := []
  let mut n := 0
  while maxMsgs == 0 || n < maxMsgs do
    let (_, _, data) ← sock.recvFrom
    n := n + 1
    match parse (String.fromUTF8! data) with
    | some e =>
      entries := entries ++ [e]
      if let some f := file then
        IO.FS.withFile f .append fun h => h.putStrLn (format e)
    | none => pure ()
  sock.close
  return entries

theorem parse_3164_sample :
    (parse "<134>Dec 17 20:00:00 myhost myapp[123]: hello world").map
      (fun e => (e.facility, e.severity, e.host, e.app, e.msg)) =
      some (16, 6, "myhost", "myapp", "hello world") := by native_decide
theorem parse_5424_sample :
    (parse "<13>1 2026-12-17T20:00:00Z host1 app1 42 - - hi there").map
      (fun e => (e.facility, e.severity, e.app, e.msg)) =
      some (1, 5, "app1", "hi there") := by native_decide

end Proto.Syslog
