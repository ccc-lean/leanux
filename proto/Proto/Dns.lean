import Net.Socket
import Proto.Dhcp
/-! # Proto.Dns — DNS server 子集（leanux v1.4）
    訊息編解碼（含名稱壓縮指標解析；編碼用壓縮指標指回 question 名稱）、
    靜態 zone 權威回答（A/AAAA/CNAME/MX/TXT）、遞迴轉發子集、UDP server。 -/
namespace Proto.Dns

def u16be (b : ByteArray) (i : Nat) : Nat := (b.get! i).toNat * 256 + (b.get! (i+1)).toNat
def put16 (n : Nat) : ByteArray := ⟨#[(n / 256).toUInt8, n.toUInt8]⟩
def put32 (n : Nat) : ByteArray :=
  ⟨#[(n / 16777216).toUInt8, (n / 65536).toUInt8, (n / 256).toUInt8, n.toUInt8]⟩

def TYPE_A : Nat := 1
def TYPE_CNAME : Nat := 5
def TYPE_MX : Nat := 15
def TYPE_TXT : Nat := 16
def TYPE_AAAA : Nat := 28

structure Question where
  name : String
  qtype : Nat
  qclass : Nat := 1
deriving Repr, DecidableEq

structure RR where
  name : String
  rtype : Nat
  ttl : Nat := 300
  rdata : ByteArray

structure Message where
  id : Nat := 0
  flags : Nat := 0
  questions : List Question := []
  answers : List RR := []

/-- 名稱編碼（labels，不壓縮）。 -/
def encodeName (name : String) : ByteArray :=
  ((name.splitOn ".").filter (· != "") |>.foldl
    (fun acc l => acc ++ ⟨#[l.length.toUInt8]⟩ ++ l.toUTF8) ByteArray.empty) ++ ⟨#[0]⟩

/-- 名稱解碼（含壓縮指標 0xC0）；回 (name, 下一個 offset)。fuel 防指標迴圈。 -/
partial def decodeName (b : ByteArray) (i : Nat) : Option (String × Nat) :=
  go b i 32 []
where
  go (b : ByteArray) (i : Nat) (fuel : Nat) (acc : List String) :
      Option (String × Nat) :=
    if fuel == 0 || i >= b.size then none
    else
      let len := (b.get! i).toNat
      if len == 0 then some (".".intercalate acc.reverse, i + 1)
      else if len >= 0xC0 then
        if i + 1 >= b.size then none
        else
          let ptr := (len % 64) * 256 + (b.get! (i + 1)).toNat
          match go b ptr (fuel - 1) acc with
          | some (name, _) => some (name, i + 2)
          | none => none
      else if i + 1 + len > b.size then none
      else go b (i + 1 + len) (fuel - 1)
        (String.fromUTF8! (b.extract (i + 1) (i + 1 + len)) :: acc)

def parseQuestion (b : ByteArray) (i : Nat) : Option (Question × Nat) := do
  let (name, j) ← decodeName b i
  if j + 4 > b.size then none
  else some (⟨name, u16be b j, u16be b (j + 2)⟩, j + 4)

def parseRR (b : ByteArray) (i : Nat) : Option (RR × Nat) := do
  let (name, j) ← decodeName b i
  if j + 10 > b.size then none
  else
    let rdlen := u16be b (j + 8)
    some (⟨name, u16be b j, Proto.Dhcp.u32be b (j + 4),
      b.extract (j + 10) (min b.size (j + 10 + rdlen))⟩, j + 10 + rdlen)

partial def parseList {α} (f : ByteArray → Nat → Option (α × Nat))
    (b : ByteArray) (i n : Nat) : Option (List α × Nat) :=
  if n == 0 then some ([], i)
  else match f b i with
    | some (x, j) => match parseList f b j (n - 1) with
      | some (xs, k) => some (x :: xs, k)
      | none => none
    | none => none

/-- 解析 DNS 訊息（header + questions + answers；authority/additional 略過）。 -/
def parse (b : ByteArray) : Option Message := do
  if b.size < 12 then none
  let qd := u16be b 4
  let an := u16be b 6
  let (qs, j) ← parseList parseQuestion b 12 qd
  let (ans, _) ← parseList parseRR b j an
  return { id := u16be b 0, flags := u16be b 2, questions := qs, answers := ans }

/-- 編碼：answer 名稱若與第一個 question 相同用壓縮指標 0xC00C。 -/
def encode (m : Message) : ByteArray :=
  let hdr := put16 m.id ++ put16 m.flags ++ put16 m.questions.length ++
    put16 m.answers.length ++ put16 0 ++ put16 0
  let qs := m.questions.foldl (fun acc q =>
    acc ++ encodeName q.name ++ put16 q.qtype ++ put16 q.qclass) ByteArray.empty
  let qname := (m.questions.head?.map Question.name).getD ""
  let ans := m.answers.foldl (fun acc r =>
    acc ++ (if r.name == qname && qname != "" then ⟨#[0xC0, 0x0C]⟩
            else encodeName r.name) ++
      put16 r.rtype ++ put16 1 ++ put32 r.ttl ++ put16 r.rdata.size ++ r.rdata)
    ByteArray.empty
  hdr ++ qs ++ ans

/-- rdata 助手。 -/
def aData (ip : String) : ByteArray := put32 (Proto.Dhcp.ipToNat ip)
def aaaaData (groups : List Nat) : ByteArray :=
  groups.foldl (fun acc g => acc ++ put16 g) ByteArray.empty
def nameData (name : String) : ByteArray := encodeName name
def mxData (pref : Nat) (name : String) : ByteArray := put16 pref ++ encodeName name
def txtData (s : String) : ByteArray := ⟨#[s.length.toUInt8]⟩ ++ s.toUTF8

/-- 靜態 zone。 -/
abbrev Zone := List RR

/-- 權威回答：找 name+type；CNAME 追蹤一層；名稱不存在 NXDOMAIN(3)，
    名稱存在但型別不存在 NODATA（rcode 0、空 answer）。 -/
def answerQuery (zone : Zone) (q : Message) : Message :=
  let base := { q with flags := 0x8400, answers := [] }  -- QR+AA
  match q.questions with
  | [] => { base with flags := 0x8402 }  -- FORMERR
  | qu :: _ =>
    let sameName := zone.filter (·.name == qu.name)
    if sameName.isEmpty then { base with flags := 0x8403 }  -- NXDOMAIN
    else
      let direct := sameName.filter (·.rtype == qu.qtype)
      if !direct.isEmpty then { base with answers := direct }
      else match sameName.find? (·.rtype == TYPE_CNAME) with
        | some cn =>
          -- 追蹤 CNAME 目標（rdata 為未壓縮名稱）
          let target := (decodeName cn.rdata 0).map Prod.fst |>.getD ""
          let chased := zone.filter (fun r => r.name == target && r.rtype == qu.qtype)
          { base with answers := cn :: chased }
        | none => base

/-- 遞迴轉發子集：原封送上游、回原封回應（connect+send 避 sendto）。 -/
def forward (upstream : String) (port : Nat) (raw : ByteArray) : IO ByteArray := do
  let s ← Net.UdpSocket.connect upstream port
  let _ ← s.send raw
  let resp ← s.recv
  s.close
  return resp

/-- UDP server：zone 回答；zone 查無且有 upstream 時轉發。maxMsgs 0=無限。 -/
def serveUdp (zone : Zone) (host : String := "127.0.0.1") (port : Nat := 53)
    (upstream : Option (String × Nat) := none) (maxMsgs : Nat := 0) : IO Unit := do
  let sock ← Net.UdpSocket.bind host port
  let mut n := 0
  while maxMsgs == 0 || n < maxMsgs do
    let (cip, cport, data) ← sock.recvFrom
    n := n + 1
    match parse data with
    | some q =>
      let resp := answerQuery zone q
      if resp.flags % 16 == 3 && upstream.isSome then
        let (uh, up) := upstream.get!
        let raw ← forward uh up data
        Proto.Dhcp.udpReply host port cport cip raw
      else
        Proto.Dhcp.udpReply host port cport cip (encode resp)
    | none => pure ()
  sock.close

theorem name_roundtrip_sample :
    (decodeName (encodeName "www.example.com") 0).map Prod.fst =
      some "www.example.com" := by native_decide
theorem compression_sample :
    -- question 名稱 + 指標 0xC00C 指向 offset 12
    let b := put16 1 ++ put16 0 ++ put16 1 ++ put16 1 ++ put16 0 ++ put16 0 ++
      encodeName "a.b" ++ put16 1 ++ put16 1 ++
      ⟨#[0xC0, 0x0C]⟩ ++ put16 1 ++ put16 1 ++ put32 60 ++ put16 4 ++ aData "1.2.3.4"
    (parse b).map (fun m => m.answers.map (·.name)) = some ["a.b"] := by native_decide

end Proto.Dns
