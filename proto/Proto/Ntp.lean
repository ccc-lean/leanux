import Net.Socket
import Proto.Dhcp
/-! # Proto.Ntp — NTP server/client 子集（leanux v1.4）
    48-byte 封包純 Lean 編解碼；時間戳為 1900 epoch 秒 + 32-bit 小數。 -/
namespace Proto.Ntp

/-- NTP epoch（1900）與 Unix epoch 差。 -/
def EPOCH_OFFSET : Nat := 2208988800

structure Packet where
  leap : Nat := 0
  version : Nat := 4
  mode : Nat := 3          -- 3=client、4=server
  stratum : Nat := 0
  poll : Nat := 6
  precision : Nat := 0     -- 以 signed byte 原始值存（0xEC = -20）
  refId : ByteArray := ByteArray.mk (Array.replicate 4 0)
  refSecs : Nat := 0
  origSecs : Nat := 0
  recvSecs : Nat := 0
  recvFrac : Nat := 0
  txSecs : Nat := 0
  txFrac : Nat := 0

def parse (b : ByteArray) : Option Packet :=
  if b.size < 48 then none
  else
    let b0 := (b.get! 0).toNat
    some { leap := b0 / 64, version := b0 / 8 % 8, mode := b0 % 8, stratum := (b.get! 1).toNat, poll := (b.get! 2).toNat, precision := (b.get! 3).toNat, refId := b.extract 12 16, refSecs := Proto.Dhcp.u32be b 16, origSecs := Proto.Dhcp.u32be b 24, recvSecs := Proto.Dhcp.u32be b 32, recvFrac := Proto.Dhcp.u32be b 36, txSecs := Proto.Dhcp.u32be b 40, txFrac := Proto.Dhcp.u32be b 44 }

def encode (p : Packet) : ByteArray :=
  ⟨#[(p.leap * 64 + p.version * 8 + p.mode).toUInt8, p.stratum.toUInt8,
     p.poll.toUInt8, p.precision.toUInt8]⟩ ++
  ByteArray.mk (Array.replicate 8 0) ++ p.refId ++
  Proto.Dhcp.put32 p.refSecs ++ Proto.Dhcp.put32 0 ++
  Proto.Dhcp.put32 p.origSecs ++ Proto.Dhcp.put32 0 ++
  Proto.Dhcp.put32 p.recvSecs ++ Proto.Dhcp.put32 p.recvFrac ++
  Proto.Dhcp.put32 p.txSecs ++ Proto.Dhcp.put32 p.txFrac

/-- 目前時間（NTP 秒, 小數）。 -/
def nowNtp : IO (Nat × Nat) := do
  let ms ← IO.monoMsNow  -- 僅單調；牆鐘用 IO.Process 讀 date 不可靠，改用下行
  let _ := ms
  let out ← IO.Process.output { cmd := "date", args := #["+%s.%N"] }
  match out.stdout.trimAscii.toString.splitOn "." with
  | [s, ns] =>
    let secs := s.toNat! + EPOCH_OFFSET
    let frac := (ns.toNat! * 4294967296) / 1000000000
    return (secs, frac)
  | _ => return (EPOCH_OFFSET, 0)

/-- 由 client 請求組 server 回應（stratum 2、refId "LOCL"）。 -/
def serverReply (req : Packet) (recv tx : Nat × Nat) : Packet :=
  { leap := 0, version := req.version, mode := 4, stratum := 2, poll := req.poll, precision := 0xEC, refId := "LOCL".toUTF8, refSecs := tx.1, origSecs := req.txSecs, recvSecs := recv.1, recvFrac := recv.2, txSecs := tx.1, txFrac := tx.2 }

def serveUdp (host : String := "127.0.0.1") (port : Nat := 123)
    (maxMsgs : Nat := 0) : IO Unit := do
  let sock ← Net.UdpSocket.bind host port
  let mut n := 0
  while maxMsgs == 0 || n < maxMsgs do
    let (cip, cport, data) ← sock.recvFrom
    n := n + 1
    match parse data with
    | some req =>
      let recv ← nowNtp
      let tx ← nowNtp
      Proto.Dhcp.udpReply host port cport cip (encode (serverReply req recv tx))
    | none => pure ()
  sock.close

/-- Client 查詢：回 (server tx Unix 秒, stratum, mode)。 -/
def query (host : String) (port : Nat := 123) : IO (Nat × Nat × Nat) := do
  let s ← Net.UdpSocket.connect host port
  let (secs, frac) ← nowNtp
  let _ ← s.send (encode { mode := 3, txSecs := secs, txFrac := frac })
  let resp ← s.recv
  s.close
  match parse resp with
  | some p => return (p.txSecs - EPOCH_OFFSET, p.stratum, p.mode)
  | none => throw (IO.userError "NTP 回應解析失敗")

theorem roundtrip_sample :
    (parse (encode { mode := 4, stratum := 2, txSecs := 3900000000 })).map
      (fun p => (p.mode, p.stratum, p.txSecs)) = some (4, 2, 3900000000) := by
  native_decide
theorem encode_size : (encode {}).size = 48 := by native_decide

end Proto.Ntp
