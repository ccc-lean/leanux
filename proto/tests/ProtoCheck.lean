import Proto.Dhcp
import Proto.Dns
import Proto.Ntp
import Proto.Tftp
import Proto.Syslog
import Proto.Mqtt
/-! ProtoCheck：純函數測試 + serve 模式供 run.sh 本機 client 冒煙。
    用法：protocheck            純測試
          protocheck serve-<dhcp|dns|ntp|tftp|syslog|mqtt> <port> [msgs] -/
open Proto

def zone : Dns.Zone := [
  { name := "www.example.com", rtype := Dns.TYPE_A, rdata := Dns.aData "93.184.216.34" },
  { name := "www.example.com", rtype := Dns.TYPE_AAAA, rdata := Dns.aaaaData [0x2606,0x2800,0x220,1,0x248,0x1893,0x25c8,0x1946] },
  { name := "alias.example.com", rtype := Dns.TYPE_CNAME, rdata := Dns.nameData "www.example.com" },
  { name := "example.com", rtype := Dns.TYPE_MX, rdata := Dns.mxData 10 "mail.example.com" },
  { name := "example.com", rtype := Dns.TYPE_TXT, rdata := Dns.txtData "hello-leanux" } ]

def check (name : String) (cond : Bool) : IO Bool := do
  IO.println s!"{if cond then "PASS" else "FAIL"} {name}"
  return cond

def pureTests : IO UInt32 := do
  let mut results : List Bool := []
  -- DHCP DISCOVER→OFFER→REQUEST→ACK 流程
  let mac : ByteArray := ⟨#[0xaa,0xbb,0xcc,0xdd,0xee,0xff]⟩
  let disc : Dhcp.Msg := { xid := 42, chaddr := mac, options := [(53, ⟨#[1]⟩)] }
  let (l1, offer) := Dhcp.handle {} [] disc
  results := (← check "dhcp offer" (offer.map (fun r =>
    Dhcp.msgType r == some 2 && Dhcp.natToIp r.yiaddr == "192.168.1.100") == some true)) :: results
  let req : Dhcp.Msg := { xid := 42, chaddr := mac, options := [(53, ⟨#[3]⟩), (50, Dhcp.put32 (Dhcp.ipToNat "192.168.1.100"))] }
  let (l2, ack) := Dhcp.handle {} l1 req
  results := (← check "dhcp ack+lease" (ack.map (fun r => Dhcp.msgType r) == some (some 5)
    && l2.length == 1)) :: results
  results := (← check "dhcp encode/parse" ((Dhcp.parse (Dhcp.encode disc)).map
    (fun m => m.xid) == some 42)) :: results
  -- DNS
  let q : Dns.Message := { id := 7, flags := 0x0100, questions := [⟨"www.example.com", Dns.TYPE_A, 1⟩] }
  let resp := Dns.answerQuery zone q
  results := (← check "dns A answer" (resp.answers.length == 1 &&
    (Dns.parse (Dns.encode resp)).map (fun m => m.answers.length) == some 1)) :: results
  let q2 : Dns.Message := { id := 8, questions := [⟨"alias.example.com", Dns.TYPE_A, 1⟩] }
  results := (← check "dns CNAME chase" ((Dns.answerQuery zone q2).answers.length == 2)) :: results
  let q3 : Dns.Message := { id := 9, questions := [⟨"nope.example.com", Dns.TYPE_A, 1⟩] }
  results := (← check "dns NXDOMAIN" ((Dns.answerQuery zone q3).flags % 16 == 3)) :: results
  -- NTP
  results := (← check "ntp roundtrip" ((Ntp.parse (Ntp.encode
    { mode := 4, stratum := 2, txSecs := 3900000000 })).map
    (fun p => (p.mode, p.stratum)) == some (4, 2))) :: results
  -- TFTP
  results := (← check "tftp rrq" (match Tftp.parse (Tftp.encode (.rrq "f" "octet")) with
    | some (.rrq f _) => f == "f" | _ => false)) :: results
  -- Syslog
  results := (← check "syslog parse" ((Syslog.parse
    "<134>Dec 17 20:00:00 h app: hi").map (·.msg) == some "hi")) :: results
  -- MQTT
  results := (← check "mqtt topic match" (Mqtt.topicMatch "sensors/+/temp" "sensors/k/temp"
    && Mqtt.topicMatch "sensors/#" "sensors/k/temp/x"
    && !Mqtt.topicMatch "sensors/+" "sensors/k/temp")) :: results
  results := (← check "mqtt connect parse" (match Mqtt.parsePacket
      (Mqtt.encodePacket (.connect "cid1" 60 true)) with
    | some (.connect cid ka clean, _) => cid == "cid1" && ka == 60 && clean
    | _ => false)) :: results
  let passed := results.filter id |>.length
  IO.println s!"{passed}/{results.length} passed"
  return if passed == results.length then 0 else 1

def main (args : List String) : IO UInt32 := do
  match args with
  | ["serve-dhcp", port, msgs] =>
    let _ ← Dhcp.serveUdp {} "127.0.0.1" port.toNat! msgs.toNat!
    return 0
  | ["serve-dns", port, msgs] =>
    Dns.serveUdp zone "127.0.0.1" port.toNat! none msgs.toNat!
    return 0
  | ["serve-ntp", port, msgs] =>
    Ntp.serveUdp "127.0.0.1" port.toNat! msgs.toNat!
    return 0
  | ["serve-tftp", port, root] =>
    Tftp.serveUdp root "127.0.0.1" port.toNat! 2
    return 0
  | ["serve-syslog", port, file] =>
    let es ← Syslog.serveUdp "127.0.0.1" port.toNat! (some file) 1
    IO.println s!"syslog got {es.length}: {es.head?.map (·.msg)}"
    return 0
  | ["serve-mqtt", port] =>
    Mqtt.serve "127.0.0.1" port.toNat! 2
    IO.sleep 3000
    return 0
  | _ => pureTests
