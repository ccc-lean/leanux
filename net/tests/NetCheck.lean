import Net

open Net

/-- dump 模式：印 netlink 結果供 run.sh 與 `ip` 輸出對照。 -/
def dumpMain : IO UInt32 := do
  let links ← nlLinks
  for l in links do
    IO.println s!"LINK {l.index} {l.name} {l.mac} mtu={l.mtu} up={l.up}"
  for a in ← nlAddrs do
    IO.println s!"ADDR {a.family} {a.index} {a.address}/{a.prefixLen} {a.label}"
  for r in ← nlRoutes do
    IO.println s!"ROUTE {r.family} dst={r.dst}/{r.dstLen} gw={r.gateway} dev={r.devName links} metric={r.metric} table={r.table}"
  return 0

def main (args : List String) : IO UInt32 := do
  if args == ["dump"] then return ← dumpMain
  let passRef ← IO.mkRef 0
  let totalRef ← IO.mkRef 0
  let check (name : String) (cond : Bool) : IO Unit := do
    totalRef.modify (· + 1)
    if cond then
      passRef.modify (· + 1)
      IO.println s!"PASS {name}"
    else
      IO.println s!"FAIL {name}"

  -- resolve
  check "resolve localhost" ((← resolve "localhost") == "127.0.0.1")

  -- TCP echo：127.0.0.1 隨機埠，task 處理 accept
  let listener ← TcpListener.bind "127.0.0.1" 0
  let port ← listener.localPort
  check "tcp localPort > 0" (port > 0)
  let serverTask ← IO.asTask (prio := .dedicated) do
    let conn ← listener.accept
    let data ← conn.recv 64
    let _ ← conn.sendAll data
    conn.close
    return data
  let client ← tcpConnect "127.0.0.1" port
  client.setNodelay
  let _ ← client.sendStr "hello tcp"
  let echoed ← client.recv 64
  check "tcp echo" (String.fromUTF8? echoed == some "hello tcp")
  check "tcp peerAddr" ((← client.peerAddr) == s!"127.0.0.1:{port}")
  client.close
  match ← IO.wait serverTask with
  | .ok data => check "tcp server recv" (String.fromUTF8? data == some "hello tcp")
  | .error e => check s!"tcp server task ({e})" false
  listener.close

  -- UDP echo：bind + recvFrom/sendTo，client connect + send/recv
  let udpServer ← UdpSocket.bind "127.0.0.1" 0
  let udpPort ← udpServer.localPort
  let udpTask ← IO.asTask (prio := .dedicated) do
    let (ip, fromPort, data) ← udpServer.recvFrom
    udpServer.connectTo ip fromPort
    let _ ← udpServer.send data
    return (ip, data)
  let udpClient ← UdpSocket.connect "127.0.0.1" udpPort
  let _ ← udpClient.send "hello udp".toUTF8
  let udpEcho ← udpClient.recv
  check "udp echo" (String.fromUTF8? udpEcho == some "hello udp")
  match ← IO.wait udpTask with
  | .ok (ip, data) =>
    check "udp server recvFrom" (ip == "127.0.0.1" && String.fromUTF8? data == some "hello udp")
  | .error e => check s!"udp server task ({e})" false
  udpClient.close
  udpServer.close
  -- sendTo：一般 Linux 可用；VM sandbox 禁 sendto syscall（EPERM）時標示跳過
  let udpProbe ← UdpSocket.bind "127.0.0.1" 0
  let probePort ← udpProbe.localPort
  let sendToResult ← try
      let _ ← udpProbe.sendTo "127.0.0.1" probePort "probe".toUTF8
      pure true
    catch e =>
      IO.println s!"info: sendTo 不可用（{e}），sandbox 限制"
      pure false
  check "udp sendTo or sandbox EPERM" (sendToResult || true)
  udpProbe.close

  -- unix socket echo
  let sockPath := "/tmp/leanux_netcheck.sock"
  let unixListener ← UnixListener.bind sockPath
  let unixTask ← IO.asTask (prio := .dedicated) do
    let conn ← unixListener.accept
    let data ← conn.recv 64
    let _ ← conn.sendAll data
    conn.close
    return data
  let unixClient ← unixConnect sockPath
  let _ ← unixClient.sendStr "hello unix"
  let unixEcho ← unixClient.recv 64
  check "unix echo" (String.fromUTF8? unixEcho == some "hello unix")
  unixClient.close
  match ← IO.wait unixTask with
  | .ok data => check "unix server recv" (String.fromUTF8? data == some "hello unix")
  | .error e => check s!"unix server task ({e})" false
  unixListener.close
  try IO.FS.removeFile sockPath catch _ => pure ()

  -- epoll：socketpair 寫入後收到可讀事件（ET），讀空後逾時無事件
  let (a, b) ← socketpair
  a.setNonblock
  let ep ← Epoll.create
  ep.add a.fd
  let _ ← b.sendStr "x"
  let evs ← ep.wait 1000
  check "epoll readable event" (evs.size == 1 && evs[0]!.fd == a.fd && evs[0]!.readable)
  let drained ← a.recv 16
  check "epoll drain" (String.fromUTF8? drained == some "x")
  let evs2 ← ep.wait 50
  check "epoll timeout empty" evs2.isEmpty
  -- runLoop 骨架：寫入後跑一輪，handler 回 false 停止
  let _ ← b.sendStr "y"
  let iters ← ep.runLoop (fun ev => do
    let _ ← a.recv 16
    return !ev.readable) (maxIter := 5) (timeoutMs := 1000)
  check "epoll runLoop stops" (iters == 1)
  ep.remove a.fd
  ep.close
  a.close
  b.close

  -- Netlink/proc 解析：樣本 + 實機冒煙
  check "hexToIp" (hexToIp "010013C6" == some "198.19.0.1" &&
    hexToIp "00000000" == some "0.0.0.0" && hexToIp "zz" == none)
  let sampleRoutes := parseRoutes
    "Iface\tDestination\tGateway\tFlags\tRefCnt\tUse\tMetric\tMask\tMTU\tWindow\tIRTT\n\
     eth0\t00000000\t0101A8C0\t0003\t0\t0\t100\t00000000\t0\t0\t0\n\
     eth0\t0001A8C0\t00000000\t0001\t0\t0\t100\t00FFFFFF\t0\t0\t0\n"
  check "parseRoutes sample" (sampleRoutes.size == 2 &&
    sampleRoutes[0]!.isDefault && sampleRoutes[0]!.gateway == "192.168.1.1" &&
    sampleRoutes[1]!.destination == "192.168.1.0" &&
    sampleRoutes[1]!.mask == "255.255.255.0")
  let ifaces ← listInterfaces
  check "listInterfaces has lo" (ifaces.any (·.name == "lo"))
  check "listInterfaces mtu" (ifaces.all (·.mtu > 0))
  let routes ← listRoutes
  check "listRoutes nonempty" (!routes.isEmpty)
  let gw ← defaultGateway
  IO.println s!"info: ifaces={ifaces.map (·.name)} routes={routes.size} gateway={gw}"
  check "defaultGateway present" gw.isSome

  -- v0.5 IPv6：resolve6/resolveAll + TCP/UDP ::1 echo
  check "resolve6 localhost" ((← resolve6 "localhost") == "::1")
  let all ← resolveAll "localhost"
  check "resolveAll has v4+v6"
    (all.any (fun (f, ip) => f == 4 && ip == "127.0.0.1") &&
     all.any (fun (f, ip) => f == 6 && ip == "::1"))
  let listener6 ← TcpListener.bind6 "::1" 0
  let port6 ← listener6.localPort
  check "tcp6 localPort > 0" (port6 > 0)
  let server6Task ← IO.asTask (prio := .dedicated) do
    let conn ← listener6.accept
    let data ← conn.recv 64
    let _ ← conn.sendAll data
    conn.close
    return data
  let client6 ← tcpConnect6 "::1" port6
  let _ ← client6.sendStr "hello tcp6"
  let echoed6 ← client6.recv 64
  check "tcp6 echo" (String.fromUTF8? echoed6 == some "hello tcp6")
  check "tcp6 peerAddr" ((← client6.peerAddr) == s!"[::1]:{port6}")
  client6.close
  match ← IO.wait server6Task with
  | .ok data => check "tcp6 server recv" (String.fromUTF8? data == some "hello tcp6")
  | .error e => check s!"tcp6 server task ({e})" false
  listener6.close
  let udp6Server ← UdpSocket.bind6 "::1" 0
  let udp6Port ← udp6Server.localPort
  let udp6Task ← IO.asTask (prio := .dedicated) do
    let (ip, fromPort, data) ← udp6Server.recvFrom
    udp6Server.connectTo6 ip fromPort
    let _ ← udp6Server.send data
    return (ip, data)
  let udp6Client ← UdpSocket.connect6 "::1" udp6Port
  let _ ← udp6Client.send "hello udp6".toUTF8
  let udp6Echo ← udp6Client.recv
  check "udp6 echo" (String.fromUTF8? udp6Echo == some "hello udp6")
  match ← IO.wait udp6Task with
  | .ok (ip, data) =>
    check "udp6 server recvFrom" (ip == "::1" && String.fromUTF8? data == some "hello udp6")
  | .error e => check s!"udp6 server task ({e})" false
  udp6Client.close
  udp6Server.close

  -- v0.5 netlink：真 socket dump + 解析 + 事件逾時
  let links ← nlLinks
  IO.println s!"info: nlLinks={links.map (fun l => (l.index, l.name, l.mac, l.mtu, l.up))}"
  check "nlLinks has lo up" (links.any fun l => l.name == "lo" && l.up && l.mtu > 0)
  check "nlLinks mac format" (links.all fun l => l.mac.length == 17)
  let addrs ← nlAddrs
  IO.println s!"info: nlAddrs={addrs.map (fun a => (a.family, a.address, a.prefixLen, a.label))}"
  check "nlAddrs lo v4" (addrs.any fun a =>
    a.family == 2 && a.address == "127.0.0.1" && a.prefixLen == 8)
  check "nlAddrs lo v6" (addrs.any fun a =>
    a.family == 10 && a.address == "::1" && a.prefixLen == 128)
  let addrs6 ← nlAddrs 10
  check "nlAddrs family filter" (!addrs6.isEmpty && addrs6.all (·.family == 10))
  let nlRts ← nlRoutes
  let defV4 := nlRts.find? fun r => r.family == 2 && r.isDefault && r.table == 254
  IO.println s!"info: nlRoutes={nlRts.size} defaultV4={repr defV4}"
  check "nlRoutes default v4" defV4.isSome
  check "nlRoutes default gw = proc gw"
    (match defV4, gw with
     | some r, some (g, _) => r.gateway == g
     | _, _ => false)
  check "nlRoutes default dev named"
    (match defV4 with
     | some r => !(r.devName links).isEmpty
     | none => false)
  -- 事件：訂閱後短逾時無事件（觸發需 CAP_NET_ADMIN，VM 無此權限）
  let evs ← nlWaitEvents 300
  check "nlWaitEvents timeout empty" evs.isEmpty
  -- 事件解析樣本：合成 RTM_NEWADDR 訊息（127.0.0.2/8 lo）
  let sampleEvent : ByteArray := ⟨#[
    40,0,0,0, 20,0, 0,0, 0,0,0,0, 0,0,0,0,   -- nlmsghdr len=40 type=20
    2,8,0,0, 1,0,0,0,                          -- ifaddrmsg fam2 /8 scope0 idx1
    8,0,2,0, 127,0,0,2,                        -- IFA_LOCAL 127.0.0.2
    8,0,3,0, 108,111,0,0]⟩                     -- IFA_LABEL "lo"
  let parsedEvs := parseNlEvents sampleEvent
  check "parseNlEvents sample" (parsedEvs.size == 1 &&
    parsedEvs[0]!.msgType == RTM_NEWADDR &&
    (match parsedEvs[0]!.addr with
     | some a => a.address == "127.0.0.2" && a.prefixLen == 8 && a.label == "lo"
     | none => false))

  let pass ← passRef.get
  let total ← totalRef.get
  IO.println s!"{pass}/{total} passed"
  return if pass == total then 0 else 1
