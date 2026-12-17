import Net.Socket

/-!
# Proto.Bgp — BGP-4 學習版（leanux v1.4）

訊息編解碼（OPEN/UPDATE/KEEPALIVE/NOTIFICATION）、path attributes
（ORIGIN/AS_PATH/NEXT_HOP/MED/LOCAL_PREF）、FSM 純函數、best path
選路子集、與假 peer 建立 session 交換 UPDATE 的冒煙 server。

限制：4-byte AS（RFC 6793）只解析不協商、無 route refresh/ORF、
無 RIB 持久化、選路為簡化版（無 weight/eBGP>iBGP/IGP metric）。
-/

namespace Proto.Bgp

/-- IPv4 位址以 UInt32 表示（網路序數值）。 -/
abbrev Ip := UInt32

def ip (a b c d : Nat) : Ip :=
  (a.toUInt32 <<< 24) ||| (b.toUInt32 <<< 16) ||| (c.toUInt32 <<< 8) ||| d.toUInt32

def ipToString (x : Ip) : String :=
  s!"{(x >>> 24).toNat}.{(x >>> 16 &&& 0xff).toNat}.{(x >>> 8 &&& 0xff).toNat}.{(x &&& 0xff).toNat}"

def parseIp (s : String) : Option Ip := do
  let parts := s.splitOn "."
  guard (parts.length == 4)
  let ns ← parts.mapM (·.toNat?)
  guard (ns.all (· < 256))
  return ip ns[0]! ns[1]! ns[2]! ns[3]!

structure Prefix where
  addr : Ip
  len : Nat
  deriving DecidableEq, Repr, Inhabited

def Prefix.toString (p : Prefix) : String := s!"{ipToString p.addr}/{p.len}"
instance : ToString Prefix := ⟨Prefix.toString⟩

/-- prefix 位元組數（ceil(len/8)）。 -/
def Prefix.byteLen (p : Prefix) : Nat := (p.len + 7) / 8

inductive Attr where
  | origin (v : Nat)              -- 0=IGP 1=EGP 2=incomplete
  | asPath (ases : List Nat)      -- AS_SEQUENCE（2-byte AS）
  | nextHop (addr : Ip)
  | med (v : Nat)
  | localPref (v : Nat)
  | unknown (code : Nat) (flags : Nat) (data : ByteArray)

structure Update where
  withdrawn : List Prefix := []
  attrs : List Attr := []
  nlri : List Prefix := []

inductive Msg where
  | open (version : Nat) (myAs : Nat) (holdTime : Nat) (routerId : Ip)
      (params : ByteArray := ByteArray.empty)
  | update (u : Update)
  | keepalive
  | notification (code : Nat) (subcode : Nat) (data : ByteArray := ByteArray.empty)

-- ── 編碼 ──────────────────────────────────────────────────────────

private def put16 (b : ByteArray) (v : Nat) : ByteArray :=
  b.push (v >>> 8).toUInt8 |>.push v.toUInt8

private def put32 (b : ByteArray) (v : Nat) : ByteArray :=
  b.push (v >>> 24).toUInt8 |>.push (v >>> 16).toUInt8
   |>.push (v >>> 8).toUInt8 |>.push v.toUInt8

private def putPrefix (b : ByteArray) (p : Prefix) : ByteArray := Id.run do
  let mut b := b.push p.len.toUInt8
  for i in [0:p.byteLen] do
    b := b.push ((p.addr >>> (24 - 8 * i).toUInt32) &&& 0xff).toUInt8
  return b

private def encodeAttr (a : Attr) : ByteArray :=
  let (flags, code, data) : Nat × Nat × ByteArray := match a with
    | .origin v => (0x40, 1, ByteArray.empty.push v.toUInt8)
    | .asPath ases => (0x40, 2, Id.run do
      let mut d := ByteArray.empty.push 2 |>.push ases.length.toUInt8
      for x in ases do d := put16 d x
      return d)
    | .nextHop addr => (0x40, 3, put32 ByteArray.empty addr.toNat)
    | .med v => (0x80, 4, put32 ByteArray.empty v)
    | .localPref v => (0x40, 5, put32 ByteArray.empty v)
    | .unknown code flags data => (flags, code, data)
  if data.size < 256 then
    (ByteArray.empty.push flags.toUInt8 |>.push code.toUInt8
      |>.push data.size.toUInt8) ++ data
  else
    put16 (ByteArray.empty.push (flags ||| 0x10).toUInt8 |>.push code.toUInt8)
      data.size ++ data

private def encodeUpdateBody (u : Update) : ByteArray := Id.run do
  let mut w := ByteArray.empty
  for p in u.withdrawn do w := putPrefix w p
  let mut atb := ByteArray.empty
  for a in u.attrs do atb := atb ++ encodeAttr a
  let mut b := put16 ByteArray.empty w.size ++ w
  b := put16 b atb.size ++ atb
  for p in u.nlri do b := putPrefix b p
  return b

/-- 編碼完整 BGP 訊息（16-byte marker + length + type + body）。 -/
def encode (m : Msg) : ByteArray :=
  let (ty, body) : Nat × ByteArray := match m with
    | .open v myAs hold rid params =>
      (1, (ByteArray.empty.push v.toUInt8 |> (put16 · myAs) |> (put16 · hold)
        |> (put32 · rid.toNat) |>.push params.size.toUInt8) ++ params)
    | .update u => (2, encodeUpdateBody u)
    | .keepalive => (4, ByteArray.empty)
    | .notification code sub data =>
      (3, (ByteArray.empty.push code.toUInt8 |>.push sub.toUInt8) ++ data)
  Id.run do
    let mut b := ByteArray.empty
    for _ in [0:16] do b := b.push 0xff
    return (put16 b (19 + body.size) |>.push ty.toUInt8) ++ body

-- ── 解碼 ──────────────────────────────────────────────────────────

private def get16 (b : ByteArray) (i : Nat) : Nat :=
  b[i]!.toNat * 256 + b[i+1]!.toNat

private def get32 (b : ByteArray) (i : Nat) : Nat :=
  b[i]!.toNat * 16777216 + b[i+1]!.toNat * 65536 + b[i+2]!.toNat * 256 + b[i+3]!.toNat

private def parsePrefixes (b : ByteArray) (start stop : Nat) :
    Except String (List Prefix) := do
  let mut i := start
  let mut acc : List Prefix := []
  while i < stop do
    let len := b[i]!.toNat
    if len > 32 then throw s!"prefix len {len} > 32"
    let n := (len + 7) / 8
    if i + 1 + n > stop then throw "prefix truncated"
    let mut addr : Nat := 0
    for j in [0:n] do addr := addr * 256 + b[i+1+j]!.toNat
    addr := addr * 2 ^ (8 * (4 - n))
    acc := acc ++ [⟨addr.toUInt32, len⟩]
    i := i + 1 + n
  return acc

private def parseAttr (flags code : Nat) (data : ByteArray) : Attr :=
  match code with
  | 1 => .origin (if data.size > 0 then data[0]!.toNat else 0)
  | 2 => Id.run do
    -- AS_SEQUENCE/AS_SET segments 合併（學習版不分 set/sequence）
    let mut i := 0
    let mut ases : List Nat := []
    while i + 1 < data.size do
      let cnt := data[i+1]!.toNat
      for j in [0:cnt] do
        if i + 2 + 2 * j + 1 < data.size then
          ases := ases ++ [get16 data (i + 2 + 2 * j)]
      i := i + 2 + 2 * cnt
    return .asPath ases
  | 3 => .nextHop (if data.size >= 4 then (get32 data 0).toUInt32 else 0)
  | 4 => .med (if data.size >= 4 then get32 data 0 else 0)
  | 5 => .localPref (if data.size >= 4 then get32 data 0 else 0)
  | _ => .unknown code flags data

private def parseAttrs (b : ByteArray) (start stop : Nat) :
    Except String (List Attr) := do
  let mut i := start
  let mut acc : List Attr := []
  while i < stop do
    if i + 3 > stop then throw "attr truncated"
    let flags := b[i]!.toNat
    let code := b[i+1]!.toNat
    let (len, hdr) := if flags &&& 0x10 != 0 then (get16 b (i+2), 4)
                      else (b[i+2]!.toNat, 3)
    if i + hdr + len > stop then throw "attr data truncated"
    acc := acc ++ [parseAttr flags code (b.extract (i+hdr) (i+hdr+len))]
    i := i + hdr + len
  return acc

/-- 解碼一則 BGP 訊息；回傳 (訊息, 消耗位元組數)。 -/
def decode (b : ByteArray) : Except String (Msg × Nat) := do
  if b.size < 19 then throw "message too short"
  for i in [0:16] do
    if b[i]! != 0xff then throw "bad marker"
  let len := get16 b 16
  if len < 19 || len > 4096 then throw s!"bad length {len}"
  if b.size < len then throw "incomplete message"
  let ty := b[18]!.toNat
  let body := b.extract 19 len
  let msg ← match ty with
    | 1 =>
      if body.size < 10 then throw "open too short"
      let plen := body[9]!.toNat
      pure (.open body[0]!.toNat (get16 body 1) (get16 body 3)
        (get32 body 5).toUInt32 (body.extract 10 (10 + plen)))
    | 2 => do
      if body.size < 4 then throw "update too short"
      let wlen := get16 body 0
      let withdrawn ← parsePrefixes body 2 (2 + wlen)
      let alen := get16 body (2 + wlen)
      let attrs ← parseAttrs body (4 + wlen) (4 + wlen + alen)
      let nlri ← parsePrefixes body (4 + wlen + alen) body.size
      pure (.update ⟨withdrawn, attrs, nlri⟩)
    | 3 =>
      if body.size < 2 then throw "notification too short"
      pure (.notification body[0]!.toNat body[1]!.toNat (body.extract 2 body.size))
    | 4 => pure .keepalive
    | _ => throw s!"unknown type {ty}"
  return (msg, len)

-- ── FSM（純函數，RFC 4271 §8 簡化） ──────────────────────────────

inductive State where
  | idle | connect | active | openSent | openConfirm | established
  deriving DecidableEq, Repr, Inhabited

inductive Event where
  | start | tcpUp | tcpDown | openReceived | keepaliveReceived
  | updateReceived | notificationReceived | holdTimerExpired | stop
  deriving DecidableEq, Repr

/-- FSM 轉移；回傳 (新狀態, 要送出的訊息種類)。 -/
def fsmStep : State → Event → State × List String
  | .idle, .start => (.connect, [])
  | .connect, .tcpUp => (.openSent, ["open"])
  | .connect, .tcpDown => (.active, [])
  | .active, .tcpUp => (.openSent, ["open"])
  | .active, .stop => (.idle, [])
  | .openSent, .openReceived => (.openConfirm, ["keepalive"])
  | .openSent, .notificationReceived => (.idle, [])
  | .openConfirm, .keepaliveReceived => (.established, [])
  | .openConfirm, .notificationReceived => (.idle, [])
  | .established, .updateReceived => (.established, [])
  | .established, .keepaliveReceived => (.established, [])
  | .established, .holdTimerExpired => (.idle, ["notification"])
  | .established, .notificationReceived => (.idle, [])
  | s, .stop => (.idle, if s == .established then ["notification"] else [])
  | s, _ => (s, [])

theorem fsm_established_path :
    (fsmStep .openConfirm .keepaliveReceived).1 = .established := rfl

theorem fsm_hold_expired :
    fsmStep .established .holdTimerExpired = (.idle, ["notification"]) := rfl

-- ── Best path 選路子集 ────────────────────────────────────────────

structure BgpPath where
  pfx : Prefix
  attrs : List Attr
  peer : Ip := 0

def BgpPath.localPref (p : BgpPath) : Nat :=
  p.attrs.findSome? (fun | .localPref v => some v | _ => none) |>.getD 100

def BgpPath.asPathLen (p : BgpPath) : Nat :=
  p.attrs.findSome? (fun | .asPath a => some a.length | _ => none) |>.getD 0

def BgpPath.origin (p : BgpPath) : Nat :=
  p.attrs.findSome? (fun | .origin v => some v | _ => none) |>.getD 2

def BgpPath.med (p : BgpPath) : Nat :=
  p.attrs.findSome? (fun | .med v => some v | _ => none) |>.getD 0

/-- a 是否優於 b：LOCAL_PREF 高 > AS_PATH 短 > ORIGIN 小 > MED 小 > peer 小。 -/
def better (a b : BgpPath) : Bool :=
  if a.localPref != b.localPref then a.localPref > b.localPref
  else if a.asPathLen != b.asPathLen then a.asPathLen < b.asPathLen
  else if a.origin != b.origin then a.origin < b.origin
  else if a.med != b.med then a.med < b.med
  else a.peer < b.peer

/-- 從候選路徑選最佳（同 prefix）。 -/
def bestPath (ps : List BgpPath) : Option BgpPath :=
  ps.foldl (fun acc p => match acc with
    | none => some p
    | some cur => if better p cur then some p else some cur) none

theorem bestPath_singleton (p : BgpPath) : bestPath [p] = some p := rfl

theorem bestPath_localPref :
    (bestPath [⟨⟨ip 10 0 0 0, 8⟩, [.localPref 100], ip 1 1 1 1⟩,
               ⟨⟨ip 10 0 0 0, 8⟩, [.localPref 200], ip 2 2 2 2⟩]).map BgpPath.localPref
      = some 200 := by native_decide

-- ── Session 冒煙 server（假 peer 對接） ──────────────────────────

private def recvExact (s : Net.Stream) (n : Nat) : IO ByteArray := do
  let mut buf := ByteArray.empty
  while buf.size < n do
    let chunk ← s.recv (n - buf.size)
    if chunk.isEmpty then throw (IO.userError "peer closed")
    buf := buf ++ chunk
  return buf

private def recvMsg (s : Net.Stream) : IO Msg := do
  let hdr ← recvExact s 19
  let len := hdr[16]!.toNat * 256 + hdr[17]!.toNat
  let rest ← recvExact s (len - 19)
  match decode (hdr ++ rest) with
  | .ok (m, _) => return m
  | .error e => throw (IO.userError e)

/-- 在 port 上接受一個 peer：收 OPEN → 回 OPEN+KEEPALIVE → 收 KEEPALIVE
    → 送 UPDATE 宣告 announce → 收 peer UPDATE。回傳摘要字串。
    供測試假 peer 冒煙；非完整 BGP daemon（單 peer、無 hold timer）。 -/
def serveOnce (port myAs : Nat) (routerId : Ip) (announce : Prefix) :
    IO String := do
  let listener ← Net.TcpListener.bind "127.0.0.1" port
  let conn ← listener.accept
  let mut log : List String := []
  match ← recvMsg conn with
  | .open _ peerAs _ peerId _ =>
    log := log ++ [s!"open as={peerAs} id={ipToString peerId}"]
  | _ => throw (IO.userError "expected OPEN")
  let _ ← conn.sendAll (encode (.open 4 myAs 180 routerId))
  let _ ← conn.sendAll (encode .keepalive)
  match ← recvMsg conn with
  | .keepalive => log := log ++ ["keepalive"]
  | _ => throw (IO.userError "expected KEEPALIVE")
  let upd : Update := ⟨[], [.origin 0, .asPath [myAs], .nextHop routerId,
    .localPref 100], [announce]⟩
  let _ ← conn.sendAll (encode (.update upd))
  match ← recvMsg conn with
  | .update u =>
    log := log ++ [s!"update nlri={u.nlri.map Prefix.toString}"]
  | _ => throw (IO.userError "expected UPDATE")
  conn.close
  listener.close
  return String.intercalate " " log

-- ── 路由表整合骨架（netlink RTM_NEWROUTE） ───────────────────────

/-- 把選路結果編碼為 rtnetlink RTM_NEWROUTE 請求（nlmsghdr + rtmsg +
    RTA_DST/RTA_GATEWAY 屬性）。純函數，可離線驗證位元組佈局。 -/
def encodeRouteInstall (pfx : Prefix) (gateway : Ip) (metric : Nat := 0) :
    ByteArray := Id.run do
  -- rtmsg: family=AF_INET, dst_len, src_len=0, tos=0, table=RT_TABLE_MAIN(254),
  -- protocol=RTPROT_BGP(186), scope=RT_SCOPE_UNIVERSE(0), type=RTN_UNICAST(1), flags
  let mut rt := ByteArray.empty.push 2 |>.push pfx.len.toUInt8
    |>.push 0 |>.push 0 |>.push 254 |>.push 186 |>.push 0 |>.push 1
  rt := put32 rt 0
  let attr := fun (ty : Nat) (data : ByteArray) =>
    let padded := data ++ ByteArray.mk (Array.replicate ((4 - data.size % 4) % 4) 0)
    (put16 ByteArray.empty (4 + data.size) |> (put16 · ty)) ++ padded
  let attrs := attr 1 (put32 ByteArray.empty pfx.addr.toNat)
    ++ attr 5 (put32 ByteArray.empty gateway.toNat)
    ++ (if metric == 0 then ByteArray.empty
        else attr 6 (put32 ByteArray.empty metric))
  let total := 16 + rt.size + attrs.size
  -- nlmsghdr: len, type=RTM_NEWROUTE(24), flags=NLM_F_REQUEST|CREATE|ACK(0x405), seq, pid
  let hdr := put32 ByteArray.empty total |> (put16 · 24) |> (put16 · 0x405)
    |> (put32 · 1) |> (put32 · 0)
  return hdr ++ rt ++ attrs

/-- 嘗試把路徑寫入核心路由表。需要 CAP_NET_ADMIN；VM 無此權限時
    回傳 error 並附已編碼請求大小（骨架：實際 netlink 送出待權限環境接上
    Net.Netlink 寫入端）。 -/
def installRoute (path : BgpPath) : IO (Except String Nat) := do
  let gw := path.attrs.findSome? (fun | .nextHop a => some a | _ => none)
  match gw with
  | none => return .error "no NEXT_HOP"
  | some g =>
    let req := encodeRouteInstall path.pfx g
    return .error s!"CAP_NET_ADMIN required (encoded {req.size} bytes, not sent)"

end Proto.Bgp
