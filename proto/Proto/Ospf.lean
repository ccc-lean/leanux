import Proto.Bgp

/-!
# Proto.Ospf — OSPFv2 學習版（leanux v1.4）

Hello/DBD/LSR/LSU/LSAck 編解碼、LSA 解析（router/network/summary）、
SPF Dijkstra、鄰居狀態機純函數。封包 checksum（IP 風格）與 LSA
Fletcher checksum 皆實作。

限制：不接 raw socket（IP proto 89 需 CAP_NET_RAW，VM 未驗證）、
無 DR/BDR 選舉完整邏輯、無 LSA aging/refresh、area 單一骨幹。
-/

namespace Proto.Ospf

open Proto.Bgp (Ip ip ipToString)

-- ── 封包 ──────────────────────────────────────────────────────────

inductive PktType where
  | hello | dbd | lsr | lsu | lsAck
  deriving DecidableEq, Repr

def PktType.code : PktType → Nat
  | .hello => 1 | .dbd => 2 | .lsr => 3 | .lsu => 4 | .lsAck => 5

def PktType.ofCode : Nat → Option PktType
  | 1 => some .hello | 2 => some .dbd | 3 => some .lsr
  | 4 => some .lsu | 5 => some .lsAck | _ => none

structure Header where
  ty : PktType
  routerId : Ip
  areaId : Ip := 0
  deriving Repr

structure Hello where
  netmask : Ip
  helloInterval : Nat := 10
  options : Nat := 2
  priority : Nat := 1
  deadInterval : Nat := 40
  dr : Ip := 0
  bdr : Ip := 0
  neighbors : List Ip := []
  deriving Repr

structure LsaHeader where
  age : Nat
  options : Nat
  lsType : Nat        -- 1=router 2=network 3=summary
  linkStateId : Ip
  advRouter : Ip
  seq : Nat
  checksum : Nat
  length : Nat
  deriving DecidableEq, Repr

structure Dbd where
  mtu : Nat := 1500
  options : Nat := 2
  flags : Nat := 7    -- I|M|MS
  ddSeq : Nat := 0
  headers : List LsaHeader := []
  deriving Repr

structure LsRequest where
  lsType : Nat
  linkStateId : Ip
  advRouter : Ip
  deriving DecidableEq, Repr

inductive LsaBody where
  | router (flags : Nat) (links : List (Ip × Ip × Nat × Nat)) -- id,data,type,metric
  | network (netmask : Ip) (attached : List Ip)
  | summary (netmask : Ip) (metric : Nat)
  | raw (data : ByteArray)

structure Lsa where
  header : LsaHeader
  body : LsaBody

inductive Packet where
  | hello (h : Header) (hello : Hello)
  | dbd (h : Header) (dbd : Dbd)
  | lsr (h : Header) (reqs : List LsRequest)
  | lsu (h : Header) (lsas : List Lsa)
  | lsAck (h : Header) (headers : List LsaHeader)

-- ── checksum ──────────────────────────────────────────────────────

/-- IP 風格 checksum（16-bit ones' complement），checksum 欄位視為 0 計算時
    由呼叫端先清零。 -/
def ipChecksum (b : ByteArray) : Nat := Id.run do
  let mut sum : Nat := 0
  let mut i := 0
  while i + 1 < b.size do
    sum := sum + b[i]!.toNat * 256 + b[i+1]!.toNat
    i := i + 2
  if i < b.size then sum := sum + b[i]!.toNat * 256
  while sum >>> 16 != 0 do
    sum := (sum &&& 0xffff) + (sum >>> 16)
  return 0xffff - sum

/-- LSA Fletcher checksum（RFC 2328 附錄 C.1，略過 age 欄位）。 -/
def fletcher (b : ByteArray) : Nat × Nat := Id.run do
  let mut c0 : Nat := 0
  let mut c1 : Nat := 0
  for i in [2:b.size] do
    c0 := (c0 + b[i]!.toNat) % 255
    c1 := (c1 + c0) % 255
  return (c0, c1)

-- ── 編碼 ──────────────────────────────────────────────────────────

private def put16 (b : ByteArray) (v : Nat) : ByteArray :=
  b.push (v >>> 8).toUInt8 |>.push v.toUInt8

private def put32 (b : ByteArray) (v : Nat) : ByteArray :=
  b.push (v >>> 24).toUInt8 |>.push (v >>> 16).toUInt8
   |>.push (v >>> 8).toUInt8 |>.push v.toUInt8

private def get16 (b : ByteArray) (i : Nat) : Nat :=
  b[i]!.toNat * 256 + b[i+1]!.toNat

private def get32 (b : ByteArray) (i : Nat) : Nat :=
  b[i]!.toNat * 16777216 + b[i+1]!.toNat * 65536 + b[i+2]!.toNat * 256 + b[i+3]!.toNat

def encodeLsaHeader (h : LsaHeader) : ByteArray :=
  put16 ByteArray.empty h.age |>.push h.options.toUInt8
    |>.push h.lsType.toUInt8 |> (put32 · h.linkStateId.toNat)
    |> (put32 · h.advRouter.toNat) |> (put32 · h.seq)
    |> (put16 · h.checksum) |> (put16 · h.length)

def encodeLsa (lsa : Lsa) : ByteArray :=
  let body : ByteArray := match lsa.body with
    | .router flags links => Id.run do
      let mut b := ByteArray.empty.push flags.toUInt8 |>.push 0
      b := put16 b links.length
      for (lid, data, ty, metric) in links do
        b := put32 b lid.toNat |> (put32 · data.toNat)
          |>.push ty.toUInt8 |>.push 0 |> (put16 · metric)
      return b
    | .network mask attached => Id.run do
      let mut b := put32 ByteArray.empty mask.toNat
      for r in attached do b := put32 b r.toNat
      return b
    | .summary mask metric =>
      put32 ByteArray.empty mask.toNat |>.push 0
        |> (put16 · (metric >>> 8)) |>.push metric.toUInt8
    | .raw data => data
  let hdr := { lsa.header with length := 20 + body.size, checksum := 0 }
  let raw := encodeLsaHeader hdr ++ body
  -- Fletcher 修正位元組寫入 checksum 欄位（offset 16,17）
  let (c0, c1) := fletcher raw
  let len := raw.size
  let x := ((len - 17) * c0 - c1) % 255
  let y := (c1 - (len - 16) * c0) % 255
  raw.set! 16 x.toUInt8 |>.set! 17 y.toUInt8

private def encodeBody : Packet → ByteArray
  | .hello _ h => Id.run do
    let mut b := put32 ByteArray.empty h.netmask.toNat
    b := put16 b h.helloInterval |>.push h.options.toUInt8
      |>.push h.priority.toUInt8 |> (put32 · h.deadInterval)
      |> (put32 · h.dr.toNat) |> (put32 · h.bdr.toNat)
    for n in h.neighbors do b := put32 b n.toNat
    return b
  | .dbd _ d => Id.run do
    let mut b := put16 ByteArray.empty d.mtu |>.push d.options.toUInt8
      |>.push d.flags.toUInt8 |> (put32 · d.ddSeq)
    for h in d.headers do b := b ++ encodeLsaHeader h
    return b
  | .lsr _ reqs => Id.run do
    let mut b := ByteArray.empty
    for r in reqs do
      b := put32 b r.lsType |> (put32 · r.linkStateId.toNat)
        |> (put32 · r.advRouter.toNat)
    return b
  | .lsu _ lsas => Id.run do
    let mut b := put32 ByteArray.empty lsas.length
    for l in lsas do b := b ++ encodeLsa l
    return b
  | .lsAck _ headers => Id.run do
    let mut b := ByteArray.empty
    for h in headers do b := b ++ encodeLsaHeader h
    return b

def Packet.header : Packet → Header
  | .hello h _ | .dbd h _ | .lsr h _ | .lsu h _ | .lsAck h _ => h

/-- 編碼完整 OSPF 封包（24-byte header + body，含 checksum）。 -/
def encode (p : Packet) : ByteArray :=
  let h := p.header
  let body := encodeBody p
  let ty := match p with
    | .hello .. => PktType.hello | .dbd .. => .dbd | .lsr .. => .lsr
    | .lsu .. => .lsu | .lsAck .. => .lsAck
  Id.run do
    let mut b := ByteArray.empty.push 2 |>.push ty.code.toUInt8
    b := put16 b (24 + body.size) |> (put32 · h.routerId.toNat)
      |> (put32 · h.areaId.toNat) |> (put16 · 0)
      |> (put16 · 0) |> (put32 · 0) |> (put32 · 0)
    let raw := b ++ body
    let cks := ipChecksum raw
    return raw.set! 12 (cks >>> 8).toUInt8 |>.set! 13 cks.toUInt8

-- ── 解碼 ──────────────────────────────────────────────────────────

def decodeLsaHeader (b : ByteArray) (i : Nat) : Except String LsaHeader := do
  if i + 20 > b.size then throw "lsa header truncated"
  return ⟨get16 b i, b[i+2]!.toNat, b[i+3]!.toNat, (get32 b (i+4)).toUInt32,
    (get32 b (i+8)).toUInt32, get32 b (i+12), get16 b (i+16), get16 b (i+18)⟩

def decodeLsa (b : ByteArray) (i : Nat) : Except String (Lsa × Nat) := do
  let h ← decodeLsaHeader b i
  if i + h.length > b.size then throw "lsa truncated"
  let body := b.extract (i + 20) (i + h.length)
  let parsed : LsaBody := match h.lsType with
    | 1 => Id.run do
      if body.size < 4 then return .raw body
      let cnt := get16 body 2
      let mut links := []
      for j in [0:cnt] do
        let o := 4 + 12 * j
        if o + 12 <= body.size then
          links := links ++ [((get32 body o).toUInt32,
            (get32 body (o+4)).toUInt32, body[o+8]!.toNat, get16 body (o+10))]
      return .router body[0]!.toNat links
    | 2 => Id.run do
      if body.size < 4 then return .raw body
      let mut attached := []
      let mut o := 4
      while o + 4 <= body.size do
        attached := attached ++ [(get32 body o).toUInt32]
        o := o + 4
      return .network (get32 body 0).toUInt32 attached
    | 3 =>
      if body.size >= 8 then
        .summary (get32 body 0).toUInt32
          (body[5]!.toNat * 65536 + body[6]!.toNat * 256 + body[7]!.toNat)
      else .raw body
    | _ => .raw body
  return (⟨h, parsed⟩, h.length)

def decode (b : ByteArray) : Except String Packet := do
  if b.size < 24 then throw "packet too short"
  if b[0]! != 2 then throw s!"bad version {b[0]!.toNat}"
  let len := get16 b 2
  if len < 24 || b.size < len then throw "bad length"
  let some ty := PktType.ofCode b[1]!.toNat | throw "unknown type"
  let h : Header := ⟨ty, (get32 b 4).toUInt32, (get32 b 8).toUInt32⟩
  let body := b.extract 24 len
  match ty with
  | .hello =>
    if body.size < 20 then throw "hello too short"
    let mut neighbors : List Ip := []
    let mut o := 20
    while o + 4 <= body.size do
      neighbors := neighbors ++ [(get32 body o).toUInt32]
      o := o + 4
    return .hello h ⟨(get32 body 0).toUInt32, get16 body 4, body[6]!.toNat,
      body[7]!.toNat, get32 body 8, (get32 body 12).toUInt32,
      (get32 body 16).toUInt32, neighbors⟩
  | .dbd =>
    if body.size < 8 then throw "dbd too short"
    let mut headers := []
    let mut o := 8
    while o + 20 <= body.size do
      headers := headers ++ [← decodeLsaHeader body o]
      o := o + 20
    return .dbd h ⟨get16 body 0, body[2]!.toNat, body[3]!.toNat,
      get32 body 4, headers⟩
  | .lsr =>
    let mut reqs := []
    let mut o := 0
    while o + 12 <= body.size do
      reqs := reqs ++ [⟨get32 body o, (get32 body (o+4)).toUInt32,
        (get32 body (o+8)).toUInt32⟩]
      o := o + 12
    return .lsr h reqs
  | .lsu =>
    if body.size < 4 then throw "lsu too short"
    let cnt := get32 body 0
    let mut lsas := []
    let mut o := 4
    for _ in [0:cnt] do
      let (lsa, n) ← decodeLsa body o
      lsas := lsas ++ [lsa]
      o := o + n
    return .lsu h lsas
  | .lsAck =>
    let mut headers := []
    let mut o := 0
    while o + 20 <= body.size do
      headers := headers ++ [← decodeLsaHeader body o]
      o := o + 20
    return .lsAck h headers

/-- 驗證封包 checksum（清零後重算比對）。 -/
def verifyChecksum (b : ByteArray) : Bool :=
  b.size >= 24 &&
  ipChecksum (b.set! 12 0 |>.set! 13 0) == get16 b 12

-- ── 鄰居狀態機（純函數，RFC 2328 §10.3 簡化） ────────────────────

inductive NbrState where
  | down | attempt | init | twoWay | exStart | exchange | loading | full
  deriving DecidableEq, Repr, Inhabited

inductive NbrEvent where
  | helloReceived | twoWayReceived | negotiationDone | exchangeDone
  | loadingDone | adjacencyOk | inactivityTimer | killNbr
  deriving DecidableEq, Repr

def nbrStep : NbrState → NbrEvent → NbrState
  | .down, .helloReceived => .init
  | .init, .twoWayReceived => .twoWay
  | .twoWay, .adjacencyOk => .exStart
  | .exStart, .negotiationDone => .exchange
  | .exchange, .exchangeDone => .loading
  | .loading, .loadingDone => .full
  | _, .inactivityTimer => .down
  | _, .killNbr => .down
  | s, _ => s

theorem nbr_full_path :
    nbrStep (nbrStep (nbrStep (nbrStep (nbrStep (nbrStep .down
      .helloReceived) .twoWayReceived) .adjacencyOk) .negotiationDone)
      .exchangeDone) .loadingDone = .full := rfl

-- ── SPF Dijkstra ──────────────────────────────────────────────────

/-- 圖：節點 id → (鄰居, cost) 列表。 -/
abbrev Graph := List (Nat × List (Nat × Nat))

/-- Dijkstra：回傳各節點最短距離（不可達不列入）。學習版 O(n²)。 -/
def spf (g : Graph) (src : Nat) : List (Nat × Nat) := Id.run do
  let nodes := g.map Prod.fst
  let mut dist : List (Nat × Nat) := [(src, 0)]
  let mut done : List Nat := []
  for _ in [0:nodes.length + 1] do
    -- 取未完成中距離最小者
    let cand := dist.filter (fun (n, _) => !done.contains n)
    if cand.isEmpty then break
    let (u, du) := cand.foldl (fun a b => if b.2 < a.2 then b else a) cand.head!
    done := done ++ [u]
    let nbrs := (g.find? (·.1 == u)).map Prod.snd |>.getD []
    for (v, w) in nbrs do
      let nd := du + w
      match dist.find? (·.1 == v) with
      | some (_, old) =>
        if nd < old then
          dist := dist.map (fun (n, d) => if n == v then (n, nd) else (n, d))
      | none => dist := dist ++ [(v, nd)]
  return dist

/-- 從 router LSA 集合建圖（type 1 link 為 router 連結）。 -/
def graphOf (lsas : List Lsa) : Graph :=
  lsas.filterMap fun lsa => match lsa.body with
    | .router _ links =>
      some (lsa.header.advRouter.toNat,
        links.filterMap fun (lid, _, ty, metric) =>
          if ty == 1 then some (lid.toNat, metric) else none)
    | _ => none

theorem spf_sample :
    (spf [(1, [(2, 10), (3, 30)]), (2, [(3, 5)]), (3, [])] 1).lookup 3
      = some 15 := by native_decide

theorem spf_unreachable :
    (spf [(1, [(2, 10)]), (2, []), (3, [])] 1).lookup 3 = none := by
  native_decide

end Proto.Ospf
