import Net.Socket
import Proto.Dns
import Proto.Dhcp
/-! # Proto.Tftp — TFTP server 子集（leanux v1.4，RFC 1350）
    RRQ/WRQ/DATA/ACK/ERROR 純 Lean 編解碼；octet 模式、512-byte block。
    每傳輸用新 socket（TID port）connect 對端，避 sendto 限制。 -/
namespace Proto.Tftp

def BLOCK : Nat := 512

inductive Packet where
  | rrq (filename mode : String)
  | wrq (filename mode : String)
  | data (block : Nat) (payload : ByteArray)
  | ack (block : Nat)
  | error (code : Nat) (msg : String)

partial def cstr (b : ByteArray) (i : Nat) : Option (String × Nat) :=
  let rec go (j : Nat) (fuel : Nat) : Option Nat :=
    if fuel == 0 || j >= b.size then none
    else if b.get! j == 0 then some j else go (j + 1) (fuel - 1)
  match go i (b.size + 1) with
  | some j => some (String.fromUTF8! (b.extract i j), j + 1)
  | none => none

def parse (b : ByteArray) : Option Packet :=
  if b.size < 2 then none
  else match Proto.Dns.u16be b 0 with
    | 1 => do let (f, j) ← cstr b 2; let (m, _) ← cstr b j; return .rrq f m
    | 2 => do let (f, j) ← cstr b 2; let (m, _) ← cstr b j; return .wrq f m
    | 3 => if b.size < 4 then none
           else some (.data (Proto.Dns.u16be b 2) (b.extract 4 b.size))
    | 4 => if b.size < 4 then none else some (.ack (Proto.Dns.u16be b 2))
    | 5 => do let (m, _) ← cstr b 4
              if b.size < 4 then none else return .error (Proto.Dns.u16be b 2) m
    | _ => none

def encode : Packet → ByteArray
  | .rrq f m => Proto.Dns.put16 1 ++ f.toUTF8 ++ ⟨#[0]⟩ ++ m.toUTF8 ++ ⟨#[0]⟩
  | .wrq f m => Proto.Dns.put16 2 ++ f.toUTF8 ++ ⟨#[0]⟩ ++ m.toUTF8 ++ ⟨#[0]⟩
  | .data blk p => Proto.Dns.put16 3 ++ Proto.Dns.put16 blk ++ p
  | .ack blk => Proto.Dns.put16 4 ++ Proto.Dns.put16 blk
  | .error c m => Proto.Dns.put16 5 ++ Proto.Dns.put16 c ++ m.toUTF8 ++ ⟨#[0]⟩

/-- 安全路徑：拒絕 .. 與絕對路徑。 -/
def safeName (f : String) : Bool :=
  !(f.splitOn "/").contains ".." && !f.startsWith "/"

/-- 處理一個傳輸：由主 socket 回覆（TID = 主 port；sandbox 擋 sendto 且
    connected client 會過濾 TID 換 port 的封包，故採此相容做法）。 -/
def transfer (root : String) (host : String) (port : Nat)
    (sock : Net.UdpSocket) (cip : String) (cport : Nat) (pkt : Packet) : IO Unit := do
  let sendPkt := fun (p : Packet) => Proto.Dhcp.udpReply host port cport cip (encode p)
  match pkt with
  | .rrq f _ =>
    if !safeName f then sendPkt (.error 2 "access violation")
    else
      try
        let content ← IO.FS.readBinFile (root ++ "/" ++ f)
        let mut blk := 1
        let mut off := 0
        let mut done := false
        while !done do
          let chunk := content.extract off (min content.size (off + BLOCK))
          sendPkt (.data blk chunk)
          let (_, _, resp) ← sock.recvFrom
          match parse resp with
          | some (.ack b) =>
            if b != blk then done := true
            else if chunk.size < BLOCK then done := true
            else blk := blk + 1; off := off + BLOCK
          | _ => done := true
      catch _ => sendPkt (.error 1 "file not found")
  | .wrq f _ =>
    if !safeName f then sendPkt (.error 2 "access violation")
    else
      sendPkt (.ack 0)
      let mut acc := ByteArray.empty
      let mut expect := 1
      let mut done := false
      while !done do
        let (_, _, resp) ← sock.recvFrom
        match parse resp with
        | some (.data b payload) =>
          if b == expect then
            acc := acc ++ payload
            sendPkt (.ack b)
            expect := expect + 1
            if payload.size < BLOCK then done := true
          else done := true
        | _ => done := true
      IO.FS.writeBinFile (root ++ "/" ++ f) acc
  | _ => pure ()

/-- UDP server。maxMsgs = 傳輸數（0=無限）。 -/
def serveUdp (root : String) (host : String := "127.0.0.1") (port : Nat := 69)
    (maxMsgs : Nat := 0) : IO Unit := do
  let sock ← Net.UdpSocket.bind host port
  let mut n := 0
  while maxMsgs == 0 || n < maxMsgs do
    let (cip, cport, data) ← sock.recvFrom
    n := n + 1
    match parse data with
    | some pkt => transfer root host port sock cip cport pkt
    | none => pure ()
  sock.close

theorem rrq_roundtrip :
    (match parse (encode (.rrq "a.txt" "octet")) with
     | some (.rrq f m) => (f, m) | _ => ("", "")) = ("a.txt", "octet") := by
  native_decide
theorem data_roundtrip :
    (match parse (encode (.data 7 ⟨#[1,2,3]⟩)) with
     | some (.data b p) => (b, p.size) | _ => (0, 0)) = (7, 3) := by native_decide
theorem safe_name : safeName "../etc/passwd" = false ∧ safeName "a/b.txt" = true := by
  native_decide

end Proto.Tftp
