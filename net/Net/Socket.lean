/-! # Net.Socket — TCP/UDP/unix socket 基本 API（leanux v0.2）
    同步阻塞模型；非阻塞 + epoll 見 `Net.Epoll`。
    底層 C shim：net/c/leanux_net_shim.c，建置 `sh net/build.sh`。
    IPv4 為主（主機名經 getaddrinfo 解析取第一個 IPv4）；
    v0.5 加 IPv6：bind6/connect6/udp*6/resolve6/resolveAll，
    peerAddr 對 IPv6 回 "[ip]:port"，recvFrom 回裸 ip（不含括號）。 -/
namespace Net

/-- 最近一次 shim 錯誤訊息（失敗後讀取）。 -/
@[extern "leanux_net_last_error"] opaque lastError : IO String

@[extern "leanux_net_tcp_listen"]
opaque tcpListenFF (host : @& String) (port : UInt32) (backlog : Int32)
  (reusePort : Bool) : IO Int32
@[extern "leanux_net_tcp_connect"]
opaque tcpConnectFF (host : @& String) (port : UInt32) : IO Int32
@[extern "leanux_net_accept"] opaque acceptFF (fd : Int32) : IO Int32
@[extern "leanux_net_udp_bind"]
opaque udpBindFF (host : @& String) (port : UInt32) : IO Int32
@[extern "leanux_net_udp_connect"]
opaque udpConnectFF (host : @& String) (port : UInt32) : IO Int32
@[extern "leanux_net_udp_connect_fd"]
opaque udpConnectFdFF (fd : Int32) (host : @& String) (port : UInt32) : IO Bool
@[extern "leanux_net_send"]
opaque sendFF (fd : Int32) (data : @& ByteArray) : IO Int64
@[extern "leanux_net_recv"] opaque recvFF (fd : Int32) (n : UInt32) : IO ByteArray
@[extern "leanux_net_sendto"]
opaque sendtoFF (fd : Int32) (host : @& String) (port : UInt32)
  (data : @& ByteArray) : IO Int64
@[extern "leanux_net_recvfrom"]
opaque recvfromFF (fd : Int32) (n : UInt32) : IO ByteArray
@[extern "leanux_net_close"] opaque closeFF (fd : Int32) : IO Bool
@[extern "leanux_net_shutdown"] opaque shutdownFF (fd : Int32) (how : Int32) : IO Bool
@[extern "leanux_net_set_nonblock"]
opaque setNonblockFF (fd : Int32) (on : Bool) : IO Bool
@[extern "leanux_net_set_opt"]
opaque setOptFF (fd : Int32) (level : Int32) (name : Int32) (val : Int32) : IO Bool
@[extern "leanux_net_local_port"] opaque localPortFF (fd : Int32) : IO Int32
@[extern "leanux_net_peer_addr"] opaque peerAddrFF (fd : Int32) : IO String
@[extern "leanux_net_resolve"] opaque resolveFF (host : @& String) : IO String
@[extern "leanux_net_unix_listen"]
opaque unixListenFF (path : @& String) (backlog : Int32) : IO Int32
@[extern "leanux_net_unix_connect"]
opaque unixConnectFF (path : @& String) : IO Int32
@[extern "leanux_net_socketpair"] opaque socketpairFF : IO Int64
@[extern "leanux_net_tcp_listen6"]
opaque tcpListen6FF (host : @& String) (port : UInt32) (backlog : Int32)
  (reusePort : Bool) : IO Int32
@[extern "leanux_net_tcp_connect6"]
opaque tcpConnect6FF (host : @& String) (port : UInt32) : IO Int32
@[extern "leanux_net_udp_bind6"]
opaque udpBind6FF (host : @& String) (port : UInt32) : IO Int32
@[extern "leanux_net_udp_connect6"]
opaque udpConnect6FF (host : @& String) (port : UInt32) : IO Int32
@[extern "leanux_net_udp_connect_fd6"]
opaque udpConnectFd6FF (fd : Int32) (host : @& String) (port : UInt32) : IO Bool
@[extern "leanux_net_resolve6"] opaque resolve6FF (host : @& String) : IO String
@[extern "leanux_net_resolve_all"] opaque resolveAllFF (host : @& String) : IO String

/-- 失敗時擲含 shim 錯誤訊息的 IO 例外。 -/
def throwLast (what : String) : IO α := do
  throw (IO.userError s!"{what} 失敗：{← lastError}")

/-- setsockopt 常數（Linux）。 -/
def SOL_SOCKET : Int32 := 1
def IPPROTO_TCP : Int32 := 6
def SO_REUSEADDR : Int32 := 2
def SO_REUSEPORT : Int32 := 15
def TCP_NODELAY : Int32 := 1

/-- shutdown how 常數。 -/
def SHUT_RD : Int32 := 0
def SHUT_WR : Int32 := 1
def SHUT_RDWR : Int32 := 2

/-- 主機名 → IPv4 字串（getaddrinfo）；失敗擲例外。 -/
def resolve (host : String) : IO String := do
  let ip ← resolveFF host
  if ip.isEmpty then throwLast s!"resolve({host})"
  return ip

/-- 主機名 → 第一個 IPv6 字串（getaddrinfo AF_INET6）；失敗擲例外。 -/
def resolve6 (host : String) : IO String := do
  let ip ← resolve6FF host
  if ip.isEmpty then throwLast s!"resolve6({host})"
  return ip

/-- 主機名 → 全部位址（去重），每項 (family, ip)，family 為 4 或 6。 -/
def resolveAll (host : String) : IO (Array (Nat × String)) := do
  let raw ← resolveAllFF host
  if raw.isEmpty then throwLast s!"resolveAll({host})"
  let entries : List (Nat × String) := (raw.splitOn "\n").filterMap fun line =>
    match line.splitOn " " with
    | [fam, ip] => fam.toNat?.map (·, ip)
    | _ => none
  return entries.toArray

/-- 已連線的串流 socket（TCP 或 unix 共用底層操作）。 -/
structure Stream where
  fd : Int32
deriving Repr

namespace Stream

/-- 送出全部 bytes（迴圈處理 partial send），回送出總數。 -/
def sendAll (s : Stream) (data : ByteArray) : IO Nat := do
  let mut off := 0
  while off < data.size do
    let n ← sendFF s.fd (data.extract off data.size)
    if n < 0 then throwLast "send"
    if n == 0 then break
    off := off + n.toNatClampNeg
  return off

def sendStr (s : Stream) (str : String) : IO Nat := s.sendAll str.toUTF8

/-- 讀至多 n bytes；空 ByteArray = EOF（或非阻塞 EAGAIN）。 -/
def recv (s : Stream) (n : Nat := 8192) : IO ByteArray := recvFF s.fd n.toUInt32

/-- 讀到 EOF 為止（阻塞模式）。 -/
def recvAll (s : Stream) : IO ByteArray := do
  let mut acc := ByteArray.empty
  let mut done := false
  while !done do
    let chunk ← s.recv 8192
    if chunk.isEmpty then done := true else acc := acc ++ chunk
  return acc

def setNonblock (s : Stream) (on : Bool := true) : IO Unit := do
  unless ← setNonblockFF s.fd on do throwLast "setNonblock"

def setNodelay (s : Stream) (on : Bool := true) : IO Unit := do
  unless ← setOptFF s.fd IPPROTO_TCP TCP_NODELAY (if on then 1 else 0) do
    throwLast "setsockopt(TCP_NODELAY)"

def shutdown (s : Stream) (how : Int32 := SHUT_RDWR) : IO Unit := do
  unless ← shutdownFF s.fd how do throwLast "shutdown"

/-- 對端位址 "ip:port"（unix 回路徑或空）。 -/
def peerAddr (s : Stream) : IO String := peerAddrFF s.fd

def close (s : Stream) : IO Unit := do
  unless ← closeFF s.fd do throwLast "close"

end Stream

/-- TCP listener。 -/
structure TcpListener where
  fd : Int32
deriving Repr

namespace TcpListener

/-- bind+listen。host "" = 0.0.0.0；port 0 = 系統指派（用 localPort 查）。
    SO_REUSEADDR 預設開；reusePort 開 SO_REUSEPORT（多 worker 分攤）。 -/
def bind (host : String := "127.0.0.1") (port : Nat := 0) (backlog : Nat := 128)
    (reusePort : Bool := false) : IO TcpListener := do
  let fd ← tcpListenFF host port.toUInt32 backlog.toInt32 reusePort
  if fd < 0 then throwLast s!"tcpListen({host}:{port})"
  return ⟨fd⟩

def accept (l : TcpListener) : IO Stream := do
  let fd ← acceptFF l.fd
  if fd < 0 then throwLast "accept"
  return ⟨fd⟩

/-- IPv6 bind+listen。host "" = ::；其餘同 `bind`。 -/
def bind6 (host : String := "::1") (port : Nat := 0) (backlog : Nat := 128)
    (reusePort : Bool := false) : IO TcpListener := do
  let fd ← tcpListen6FF host port.toUInt32 backlog.toInt32 reusePort
  if fd < 0 then throwLast s!"tcpListen6([{host}]:{port})"
  return ⟨fd⟩

def localPort (l : TcpListener) : IO Nat := do
  let p ← localPortFF l.fd
  if p < 0 then throwLast "localPort"
  return p.toNatClampNeg

def setNonblock (l : TcpListener) (on : Bool := true) : IO Unit := do
  unless ← setNonblockFF l.fd on do throwLast "setNonblock"

def close (l : TcpListener) : IO Unit := do
  unless ← closeFF l.fd do throwLast "close"

end TcpListener

/-- TCP 連線（Stream 的別名語意，建構子在此）。 -/
def tcpConnect (host : String) (port : Nat) : IO Stream := do
  let fd ← tcpConnectFF host port.toUInt32
  if fd < 0 then throwLast s!"tcpConnect({host}:{port})"
  return ⟨fd⟩

/-- IPv6 TCP 連線。 -/
def tcpConnect6 (host : String) (port : Nat) : IO Stream := do
  let fd ← tcpConnect6FF host port.toUInt32
  if fd < 0 then throwLast s!"tcpConnect6([{host}]:{port})"
  return ⟨fd⟩

/-- UDP socket。 -/
structure UdpSocket where
  fd : Int32
deriving Repr

namespace UdpSocket

/-- bind 到 host:port（port 0 = 系統指派）。 -/
def bind (host : String := "127.0.0.1") (port : Nat := 0) : IO UdpSocket := do
  let fd ← udpBindFF host port.toUInt32
  if fd < 0 then throwLast s!"udpBind({host}:{port})"
  return ⟨fd⟩

/-- 建立並 connect 到對端（之後用 send/recv）。 -/
def connect (host : String) (port : Nat) : IO UdpSocket := do
  let fd ← udpConnectFF host port.toUInt32
  if fd < 0 then throwLast s!"udpConnect({host}:{port})"
  return ⟨fd⟩

/-- 把既有 socket connect 到對端（recvFrom 後回覆可用；之後用 send/recv）。 -/
def connectTo (s : UdpSocket) (host : String) (port : Nat) : IO Unit := do
  unless ← udpConnectFdFF s.fd host port.toUInt32 do
    throwLast s!"udpConnectTo({host}:{port})"

/-- IPv6 bind（host "" = ::）。 -/
def bind6 (host : String := "::1") (port : Nat := 0) : IO UdpSocket := do
  let fd ← udpBind6FF host port.toUInt32
  if fd < 0 then throwLast s!"udpBind6([{host}]:{port})"
  return ⟨fd⟩

/-- 建立 IPv6 UDP 並 connect 到對端（之後用 send/recv）。 -/
def connect6 (host : String) (port : Nat) : IO UdpSocket := do
  let fd ← udpConnect6FF host port.toUInt32
  if fd < 0 then throwLast s!"udpConnect6([{host}]:{port})"
  return ⟨fd⟩

/-- 把既有 IPv6 UDP socket connect 到對端（recvFrom 後回覆可用）。 -/
def connectTo6 (s : UdpSocket) (host : String) (port : Nat) : IO Unit := do
  unless ← udpConnectFd6FF s.fd host port.toUInt32 do
    throwLast s!"udpConnectTo6([{host}]:{port})"

def localPort (s : UdpSocket) : IO Nat := do
  let p ← localPortFF s.fd
  if p < 0 then throwLast "localPort"
  return p.toNatClampNeg

/-- connect 後送出一個 datagram。 -/
def send (s : UdpSocket) (data : ByteArray) : IO Nat := do
  let n ← sendFF s.fd data
  if n < 0 then throwLast "send"
  return n.toNatClampNeg

/-- connect 後接收一個 datagram。 -/
def recv (s : UdpSocket) (n : Nat := 65536) : IO ByteArray := recvFF s.fd n.toUInt32

def sendTo (s : UdpSocket) (host : String) (port : Nat) (data : ByteArray) : IO Nat := do
  let n ← sendtoFF s.fd host port.toUInt32 data
  if n < 0 then throwLast s!"sendto({host}:{port})"
  return n.toNatClampNeg

/-- 接收 datagram，回 (來源 ip, 來源 port, payload)。 -/
def recvFrom (s : UdpSocket) (n : Nat := 65536) : IO (String × Nat × ByteArray) := do
  let raw ← recvfromFF s.fd n.toUInt32
  if raw.isEmpty then throwLast "recvfrom"
  -- 格式："ip port\0" ++ payload（IPv6 ip 不含括號）
  let mut i := 0
  while i < raw.size && raw.get! i != 0 do i := i + 1
  let hdr := String.fromUTF8! (raw.extract 0 i)
  let payload := raw.extract (i + 1) raw.size
  match hdr.splitOn " " with
  | [ip, portStr] => return (ip, portStr.toNat!, payload)
  | _ => throw (IO.userError s!"recvfrom 標頭格式錯誤：{hdr}")

def setNonblock (s : UdpSocket) (on : Bool := true) : IO Unit := do
  unless ← setNonblockFF s.fd on do throwLast "setNonblock"

def close (s : UdpSocket) : IO Unit := do
  unless ← closeFF s.fd do throwLast "close"

end UdpSocket

/-- Unix domain socket listener（路徑式）。 -/
structure UnixListener where
  fd : Int32
  path : String
deriving Repr

namespace UnixListener

/-- bind+listen（會先 unlink 同路徑舊 socket 檔）。 -/
def bind (path : String) (backlog : Nat := 128) : IO UnixListener := do
  let fd ← unixListenFF path backlog.toInt32
  if fd < 0 then throwLast s!"unixListen({path})"
  return ⟨fd, path⟩

def accept (l : UnixListener) : IO Stream := do
  let fd ← acceptFF l.fd
  if fd < 0 then throwLast "accept"
  return ⟨fd⟩

def close (l : UnixListener) : IO Unit := do
  unless ← closeFF l.fd do throwLast "close"

end UnixListener

/-- 連到 unix socket 路徑。 -/
def unixConnect (path : String) : IO Stream := do
  let fd ← unixConnectFF path
  if fd < 0 then throwLast s!"unixConnect({path})"
  return ⟨fd⟩

/-- socketpair（本機雙向串流一對；測試與 epoll 常用）。 -/
def socketpair : IO (Stream × Stream) := do
  let v ← socketpairFF
  if v < 0 then throwLast "socketpair"
  return (⟨(v >>> 32).toInt32⟩, ⟨(v &&& 0xffffffff).toInt32⟩)

end Net
