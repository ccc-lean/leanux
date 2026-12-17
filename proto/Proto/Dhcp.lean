import Net.Socket
/-! # Proto.Dhcp — DHCP server 子集（leanux v1.4）
    BOOTP/DHCP 訊息純 Lean 編解碼 + 租約表 + UDP server。
    VM sandbox 擋 sendto：回覆用「REUSEADDR 重綁同 port + connect + send」
    技巧（來源 port 維持 server port，connected client 可收到）。 -/
namespace Proto.Dhcp

def u16be (b : ByteArray) (i : Nat) : Nat := (b.get! i).toNat * 256 + (b.get! (i+1)).toNat
def u32be (b : ByteArray) (i : Nat) : Nat :=
  (b.get! i).toNat * 16777216 + (b.get! (i+1)).toNat * 65536 +
  (b.get! (i+2)).toNat * 256 + (b.get! (i+3)).toNat
def put16 (n : Nat) : ByteArray := ⟨#[(n / 256).toUInt8, n.toUInt8]⟩
def put32 (n : Nat) : ByteArray :=
  ⟨#[(n / 16777216).toUInt8, (n / 65536).toUInt8, (n / 256).toUInt8, n.toUInt8]⟩

/-- IPv4 字串 → 32-bit Nat；失敗 0。 -/
def ipToNat (s : String) : Nat :=
  match (s.splitOn ".").map String.toNat? with
  | [some a, some b, some c, some d] => a * 16777216 + b * 65536 + c * 256 + d
  | _ => 0
def natToIp (n : Nat) : String :=
  s!"{n / 16777216 % 256}.{n / 65536 % 256}.{n / 256 % 256}.{n % 256}"

/-- DHCP 訊息（子集欄位 + 原始 options）。 -/
structure Msg where
  opcode : Nat := 1
  xid : Nat := 0
  ciaddr : Nat := 0
  yiaddr : Nat := 0
  siaddr : Nat := 0
  chaddr : ByteArray := ByteArray.empty  -- 6 bytes MAC
  options : List (Nat × ByteArray) := []

def macStr (m : ByteArray) : String :=
  ":".intercalate ((List.range (min m.size 6)).map fun i =>
    let h := Nat.toDigits 16 (m.get! i).toNat
    String.ofList (if h.length == 1 then '0' :: h else h))

/-- 解析 options 區（TLV，0=pad、255=end）。 -/
partial def parseOptions (b : ByteArray) (i : Nat) : List (Nat × ByteArray) :=
  if i >= b.size then []
  else
    let code := (b.get! i).toNat
    if code == 0 then parseOptions b (i + 1)
    else if code == 255 then []
    else if i + 1 >= b.size then []
    else
      let len := (b.get! (i + 1)).toNat
      (code, b.extract (i + 2) (min b.size (i + 2 + len))) ::
        parseOptions b (i + 2 + len)

def encodeOptions (opts : List (Nat × ByteArray)) : ByteArray :=
  opts.foldl (fun acc (c, v) => acc ++ ⟨#[c.toUInt8, v.size.toUInt8]⟩ ++ v)
    ByteArray.empty ++ ⟨#[255]⟩

/-- 解析 DHCP 訊息（需 ≥240 bytes 且 magic cookie 正確）。 -/
def parse (b : ByteArray) : Option Msg :=
  if b.size < 240 then none
  else if u32be b 236 != 0x63825363 then none
  else some {
    opcode := (b.get! 0).toNat, xid := u32be b 4,
    ciaddr := u32be b 12, yiaddr := u32be b 16, siaddr := u32be b 20,
    chaddr := b.extract 28 34, options := parseOptions b 240 }

def encode (m : Msg) : ByteArray :=
  let hdr := ⟨#[m.opcode.toUInt8, 1, 6, 0]⟩ ++ put32 m.xid ++ put16 0 ++ put16 0x8000 ++
    put32 m.ciaddr ++ put32 m.yiaddr ++ put32 m.siaddr ++ put32 0 ++
    m.chaddr ++ ByteArray.mk (Array.replicate 10 0) ++
    ByteArray.mk (Array.replicate 64 0) ++ ByteArray.mk (Array.replicate 128 0) ++
    put32 0x63825363
  hdr ++ encodeOptions m.options

def msgType (m : Msg) : Option Nat :=
  (m.options.lookup 53).bind fun v => if v.size > 0 then some (v.get! 0).toNat else none
def requestedIp (m : Msg) : Option Nat :=
  (m.options.lookup 50).bind fun v => if v.size == 4 then some (u32be v 0) else none

/-- Server 設定：位址池 [poolStart, poolEnd]（Nat IP）。 -/
structure Config where
  serverIp : String := "192.168.1.1"
  poolStart : String := "192.168.1.100"
  poolEnd : String := "192.168.1.199"
  subnet : String := "255.255.255.0"
  router : String := "192.168.1.1"
  dns : String := "192.168.1.1"
  leaseSecs : Nat := 3600

/-- 租約表 MAC 字串 → IP Nat。 -/
abbrev Leases := List (String × Nat)

/-- 配置：已有租約沿用，否則池中第一個未用。 -/
def allocate (cfg : Config) (leases : Leases) (mac : String) : Option Nat :=
  match leases.lookup mac with
  | some ip => some ip
  | none =>
    let used := leases.map Prod.snd
    (List.range (ipToNat cfg.poolEnd - ipToNat cfg.poolStart + 1)).findSome? fun i =>
      let ip := ipToNat cfg.poolStart + i
      if used.contains ip then none else some ip

def replyOptions (cfg : Config) (typ : Nat) : List (Nat × ByteArray) :=
  [(53, ⟨#[typ.toUInt8]⟩), (54, put32 (ipToNat cfg.serverIp)),
   (51, put32 cfg.leaseSecs), (1, put32 (ipToNat cfg.subnet)),
   (3, put32 (ipToNat cfg.router)), (6, put32 (ipToNat cfg.dns))]

/-- 處理一則訊息：回 (新租約表, 回覆訊息?)。
    DISCOVER(1)→OFFER(2)、REQUEST(3)→ACK(5)/NAK(6)、RELEASE(7)→刪除。 -/
def handle (cfg : Config) (leases : Leases) (m : Msg) : Leases × Option Msg :=
  let mac := macStr m.chaddr
  match msgType m with
  | some 1 =>
    match allocate cfg leases mac with
    | some ip => (leases, some ({ m with opcode := 2, yiaddr := ip, siaddr := ipToNat cfg.serverIp, options := replyOptions cfg 2 }))
    | none => (leases, none)
  | some 3 =>
    let want := requestedIp m |>.or (leases.lookup mac) |>.or (allocate cfg leases mac)
    match want with
    | some ip =>
      if ip >= ipToNat cfg.poolStart && ip <= ipToNat cfg.poolEnd then
        ((mac, ip) :: leases.filter (·.1 != mac),
         some ({ m with opcode := 2, yiaddr := ip, siaddr := ipToNat cfg.serverIp, options := replyOptions cfg 5 }))
      else (leases, some ({ m with opcode := 2, yiaddr := 0, options := [(53, ⟨#[6]⟩), (54, put32 (ipToNat cfg.serverIp))] }))
    | none => (leases, none)
  | some 7 => (leases.filter (·.1 != mac), none)
  | _ => (leases, none)

/-- UDP 回覆（sendto 被擋時的技巧）：重綁同 port、connect 對端、send。 -/
def udpReply (host : String) (port clientPort : Nat) (clientIp : String)
    (data : ByteArray) : IO Unit := do
  let s ← Net.UdpSocket.bind host port
  s.connectTo clientIp clientPort
  let _ ← s.send data
  s.close

/-- 跑 UDP server，處理 maxMsgs 則後結束（0 = 無限）。回最終租約表。 -/
def serveUdp (cfg : Config) (host : String := "127.0.0.1") (port : Nat := 67)
    (maxMsgs : Nat := 0) : IO Leases := do
  let sock ← Net.UdpSocket.bind host port
  let mut leases : Leases := []
  let mut n := 0
  while maxMsgs == 0 || n < maxMsgs do
    let (cip, cport, data) ← sock.recvFrom
    n := n + 1
    match parse data with
    | some m =>
      let (leases', reply) := handle cfg leases m
      leases := leases'
      if let some r := reply then udpReply host port cport cip (encode r)
    | none => pure ()
  sock.close
  return leases

-- 定理：options 編解碼往返（樣本）、IP 往返（樣本）
theorem options_roundtrip_sample :
    parseOptions (encodeOptions [(53, ⟨#[1]⟩), (51, put32 3600)]) 0 =
      [(53, ⟨#[1]⟩), (51, put32 3600)] := by native_decide
theorem ip_roundtrip_sample : natToIp (ipToNat "192.168.1.100") = "192.168.1.100" := by
  native_decide
theorem discover_offer_sample :
    (handle {} [] ({ chaddr := ⟨#[0xaa,0xbb,0xcc,0xdd,0xee,0xff]⟩, options := [(53, ⟨#[1]⟩)] } : Msg)).2.map (fun r => (msgType r, natToIp r.yiaddr)) =
      some (some 2, "192.168.1.100") := by native_decide

end Proto.Dhcp
