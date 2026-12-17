import Proto.Bgp
import Proto.Ospf

open Proto.Bgp Proto.Ospf

def check (name : String) (cond : Bool) : IO Bool := do
  IO.println s!"{if cond then "PASS" else "FAIL"} {name}"
  return cond

def main (args : List String) : IO UInt32 := do
  if args.head? == some "serve" then
    let port := (args[1]?.bind (·.toNat?)).getD 18179
    let summary ← Proto.Bgp.serveOnce port 65001 (ip 1 1 1 1) ⟨ip 10 0 0 0, 8⟩
    IO.println s!"SESSION {summary}"
    return 0
  let mut results : List Bool := []
  -- BGP 編解碼往返
  let openMsg : Proto.Bgp.Msg := .open 4 65001 180 (ip 1 1 1 1)
  results := results ++ [← check "bgp open roundtrip"
    (match Proto.Bgp.decode (Proto.Bgp.encode openMsg) with
     | .ok (.open 4 65001 180 rid _, n) => rid == ip 1 1 1 1 && n == 29
     | _ => false)]
  let upd : Proto.Bgp.Update := ⟨[⟨ip 192 168 0 0, 16⟩],
    [.origin 0, .asPath [65001, 65002], .nextHop (ip 10 0 0 1),
     .med 50, .localPref 200],
    [⟨ip 10 0 0 0, 8⟩, ⟨ip 172 16 0 0, 12⟩]⟩
  results := results ++ [← check "bgp update roundtrip"
    (match Proto.Bgp.decode (Proto.Bgp.encode (.update upd)) with
     | .ok (.update u, _) =>
       u.withdrawn.length == 1 && u.nlri.length == 2 &&
       (u.attrs.findSome? (fun | .localPref v => some v | _ => none)) == some 200 &&
       (u.attrs.findSome? (fun | .asPath a => some a | _ => none))
         == some [65001, 65002]
     | _ => false)]
  results := results ++ [← check "bgp keepalive"
    (match Proto.Bgp.decode (Proto.Bgp.encode .keepalive) with
     | .ok (.keepalive, 19) => true | _ => false)]
  results := results ++ [← check "bgp notification"
    (match Proto.Bgp.decode (Proto.Bgp.encode (.notification 2 2)) with
     | .ok (.notification 2 2 _, _) => true | _ => false)]
  results := results ++ [← check "bgp bad marker rejected"
    (match Proto.Bgp.decode (ByteArray.mk (Array.replicate 19 0)) with
     | .error _ => true | _ => false)]
  -- FSM
  results := results ++ [← check "bgp fsm path"
    ((fsmStep (fsmStep (fsmStep .idle .start).1 .tcpUp).1 .openReceived).1
      == .openConfirm)]
  results := results ++ [← check "bgp fsm established"
    ((fsmStep .openConfirm .keepaliveReceived).1 == .established)]
  -- best path
  let p1 : BgpPath := ⟨⟨ip 10 0 0 0, 8⟩,
    [.localPref 100, .asPath [1], .origin 0, .med 10], ip 1 1 1 1⟩
  let p2 : BgpPath := ⟨⟨ip 10 0 0 0, 8⟩,
    [.localPref 100, .asPath [1, 2], .origin 0, .med 0], ip 2 2 2 2⟩
  results := results ++ [← check "bgp bestPath aspath"
    ((bestPath [p2, p1]).map BgpPath.asPathLen == some 1)]
  -- netlink 骨架
  results := results ++ [← check "route install encode"
    ((encodeRouteInstall ⟨ip 10 0 0 0, 8⟩ (ip 192 168 1 1)).size == 16 + 12 + 16)]
  match ← installRoute ⟨⟨ip 10 0 0 0, 8⟩, [.nextHop (ip 192 168 1 1)], 0⟩ with
  | .error e => results := results ++ [← check "route install needs cap"
      (e.startsWith "CAP_NET_ADMIN")]
  | .ok _ => results := results ++ [← check "route install needs cap" false]
  -- OSPF 編解碼
  let hello : Packet := .hello ⟨.hello, ip 1 1 1 1, 0⟩
    ⟨ip 255 255 255 0, 10, 2, 1, 40, 0, 0, [ip 2 2 2 2]⟩
  let helloBytes := Proto.Ospf.encode hello
  results := results ++ [← check "ospf hello roundtrip+checksum"
    (verifyChecksum helloBytes &&
     match Proto.Ospf.decode helloBytes with
     | .ok (.hello h he) => h.routerId == ip 1 1 1 1 &&
         he.neighbors == [ip 2 2 2 2] && he.deadInterval == 40
     | _ => false)]
  let lsa : Lsa := ⟨⟨0, 2, 1, ip 1 1 1 1, ip 1 1 1 1, 0x80000001, 0, 0⟩,
    .router 0 [(ip 2 2 2 2, ip 10 0 0 2, 1, 10), (ip 10 0 0 0, ip 255 255 255 0, 3, 1)]⟩
  let lsu : Packet := .lsu ⟨.lsu, ip 1 1 1 1, 0⟩ [lsa]
  results := results ++ [← check "ospf lsu router lsa roundtrip"
    (match Proto.Ospf.decode (Proto.Ospf.encode lsu) with
     | .ok (.lsu _ [l]) => match l.body with
       | .router _ links => links.length == 2 && l.header.seq == 0x80000001
       | _ => false
     | _ => false)]
  let netLsa : Lsa := ⟨⟨0, 2, 2, ip 10 0 0 1, ip 1 1 1 1, 0x80000001, 0, 0⟩,
    .network (ip 255 255 255 0) [ip 1 1 1 1, ip 2 2 2 2]⟩
  let sumLsa : Lsa := ⟨⟨0, 2, 3, ip 172 16 0 0, ip 1 1 1 1, 0x80000001, 0, 0⟩,
    .summary (ip 255 240 0 0) 20⟩
  results := results ++ [← check "ospf network+summary lsa"
    (match Proto.Ospf.decode (Proto.Ospf.encode
        (.lsu ⟨.lsu, ip 1 1 1 1, 0⟩ [netLsa, sumLsa])) with
     | .ok (.lsu _ [a, b]) =>
       (match a.body with | .network _ att => att.length == 2 | _ => false) &&
       (match b.body with | .summary _ m => m == 20 | _ => false)
     | _ => false)]
  let dbd : Packet := .dbd ⟨.dbd, ip 1 1 1 1, 0⟩
    ⟨1500, 2, 7, 42, [lsa.header]⟩
  results := results ++ [← check "ospf dbd roundtrip"
    (match Proto.Ospf.decode (Proto.Ospf.encode dbd) with
     | .ok (.dbd _ d) => d.ddSeq == 42 && d.headers.length == 1
     | _ => false)]
  let lsr : Packet := .lsr ⟨.lsr, ip 1 1 1 1, 0⟩ [⟨1, ip 1 1 1 1, ip 1 1 1 1⟩]
  results := results ++ [← check "ospf lsr roundtrip"
    (match Proto.Ospf.decode (Proto.Ospf.encode lsr) with
     | .ok (.lsr _ [r]) => r.lsType == 1 | _ => false)]
  let ack : Packet := .lsAck ⟨.lsAck, ip 1 1 1 1, 0⟩ [lsa.header]
  results := results ++ [← check "ospf lsack roundtrip"
    (match Proto.Ospf.decode (Proto.Ospf.encode ack) with
     | .ok (.lsAck _ [h]) => h.lsType == 1 | _ => false)]
  -- 鄰居 FSM + SPF
  results := results ++ [← check "ospf nbr fsm"
    (nbrStep (nbrStep (nbrStep .down .helloReceived) .twoWayReceived)
      .adjacencyOk == .exStart)]
  let topo : Graph := [(1, [(2, 10), (3, 30)]), (2, [(3, 5), (4, 20)]),
    (3, [(4, 5)]), (4, [])]
  results := results ++ [← check "ospf spf known topology"
    ((spf topo 1).lookup 4 == some 20 && (spf topo 1).lookup 3 == some 15)]
  let passed := results.filter id |>.length
  IO.println s!"{passed}/{results.length} passed"
  return if passed == results.length then 0 else 1
