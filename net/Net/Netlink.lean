import Net.Socket

/-! # Net.Netlink — 介面與路由列舉（leanux v0.2 + v0.5）
    v0.2：/proc/net/dev + /proc/net/route + /sys/class/net 純 Lean 解析。
    v0.5：真 netlink socket（NETLINK_ROUTE）——C shim 只傳原始訊息 bytes，
    nlmsghdr/ifinfomsg/ifaddrmsg/rtmsg/rtattr 解析全在 Lean（純函數）：
    `nlLinks`（RTM_GETLINK）、`nlAddrs`（RTM_GETADDR，含 IPv6）、
    `nlRoutes`（RTM_GETROUTE）、`nlWaitEvents`（RTMGRP_LINK/ADDR 事件）。 -/
namespace Net

/-- 網路介面資訊（/proc/net/dev 流量 + /sys/class/net 屬性）。 -/
structure IfaceInfo where
  name : String
  mac : String := ""
  mtu : Nat := 0
  operState : String := ""
  rxBytes : Nat := 0
  txBytes : Nat := 0
deriving Repr, Inhabited

/-- 路由表一列（/proc/net/route）。位址為點分十進位字串。 -/
structure RouteInfo where
  iface : String
  destination : String
  gateway : String
  mask : String
  flags : Nat
  metric : Nat
deriving Repr, Inhabited

namespace RouteInfo
/-- 是否預設路由（destination 與 mask 皆 0.0.0.0）。 -/
def isDefault (r : RouteInfo) : Bool :=
  r.destination == "0.0.0.0" && r.mask == "0.0.0.0"
end RouteInfo

/-- /proc/net/route 的 hex 位址（little-endian）→ 點分十進位。
    例："010013C6" → "198.19.0.1"。格式不合回 none。 -/
def hexToIp (hex : String) : Option String := do
  let cs := hex.toList
  if cs.length != 8 then none
  let byte (i : Nat) : Option Nat := do
    let hi ← hexDigit (cs.getD (i * 2) '0')
    let lo ← hexDigit (cs.getD (i * 2 + 1) '0')
    return hi * 16 + lo
  let b0 ← byte 3
  let b1 ← byte 2
  let b2 ← byte 1
  let b3 ← byte 0
  return s!"{b0}.{b1}.{b2}.{b3}"
where
  hexDigit (c : Char) : Option Nat :=
    if '0' ≤ c && c ≤ '9' then some (c.toNat - '0'.toNat)
    else if 'A' ≤ c && c ≤ 'F' then some (c.toNat - 'A'.toNat + 10)
    else if 'a' ≤ c && c ≤ 'f' then some (c.toNat - 'a'.toNat + 10)
    else none

/-- 去掉頭尾空白（Lean 4.36 無 String.trim，比照 Proc.Parse）。 -/
private def trimWs (s : String) : String :=
  String.ofList ((s.toList.dropWhile Char.isWhitespace).reverse
    |>.dropWhile Char.isWhitespace |>.reverse)

private def fields (line : String) : List String :=
  (((line.replace "\t" " ").replace "\r" " ").splitOn " ").filter (· != "")

/-- 解析 /proc/net/dev：回 (介面名, rxBytes, txBytes) 陣列。 -/
def parseNetDev (content : String) : Array (String × Nat × Nat) := Id.run do
  let mut result : Array (String × Nat × Nat) := #[]
  for line in content.splitOn "\n" do
    match line.splitOn ":" with
    | [name, rest] =>
      let ns := (fields rest).filterMap (·.toNat?)
      if ns.length ≥ 16 then
        result := result.push (trimWs name, ns.getD 0 0, ns.getD 8 0)
    | _ => pure ()
  return result

/-- 解析 /proc/net/route 內容（跳過表頭）。 -/
def parseRoutes (content : String) : Array RouteInfo := Id.run do
  let mut result : Array RouteInfo := #[]
  for line in (content.splitOn "\n").drop 1 do
    match fields line with
    | iface :: dest :: gw :: flags :: _ :: _ :: metric :: mask :: _ =>
      match hexToIp dest, hexToIp gw, hexToIp mask with
      | some d, some g, some m =>
        result := result.push
          { iface, destination := d, gateway := g, mask := m,
            flags := flags.toNat?.getD 0, metric := metric.toNat?.getD 0 }
      | _, _, _ => pure ()
    | _ => pure ()
  return result

private def readTrim (path : String) : IO String := do
  try
    return trimWs (← IO.FS.readFile path)
  catch _ =>
    return ""

/-- 列舉介面：/proc/net/dev 流量 + /sys/class/net/<iface>/{address,mtu,operstate}。 -/
def listInterfaces : IO (Array IfaceInfo) := do
  let dev ← IO.FS.readFile "/proc/net/dev"
  let mut result : Array IfaceInfo := #[]
  for (name, rx, tx) in parseNetDev dev do
    let base := s!"/sys/class/net/{name}"
    let mac ← readTrim s!"{base}/address"
    let mtu ← readTrim s!"{base}/mtu"
    let oper ← readTrim s!"{base}/operstate"
    result := result.push
      { name, mac, mtu := mtu.toNat?.getD 0, operState := oper,
        rxBytes := rx, txBytes := tx }
  return result

/-- 列舉路由表（/proc/net/route）。 -/
def listRoutes : IO (Array RouteInfo) := do
  return parseRoutes (← IO.FS.readFile "/proc/net/route")

/-- 預設閘道（第一條預設路由的 gateway 與介面）；無則 none。 -/
def defaultGateway : IO (Option (String × String)) := do
  let routes ← listRoutes
  match routes.find? RouteInfo.isDefault with
  | some r => return some (r.gateway, r.iface)
  | none => return none

end Net

namespace Net

/-! ## v0.5 真 netlink（NETLINK_ROUTE）

    shim 只負責 socket/send/recv 原始 bytes；請求組裝與回應解析皆純 Lean。 -/

@[extern "leanux_net_nl_request"]
opaque nlRequestFF (req : @& ByteArray) (timeoutMs : Int32) : IO ByteArray
@[extern "leanux_net_nl_listen"]
opaque nlListenFF (groups : UInt32) (timeoutMs : Int32) : IO ByteArray

/-- rtnetlink 訊息型別常數。 -/
def RTM_NEWLINK : Nat := 16
def RTM_DELLINK : Nat := 17
def RTM_GETLINK : Nat := 18
def RTM_NEWADDR : Nat := 20
def RTM_DELADDR : Nat := 21
def RTM_GETADDR : Nat := 22
def RTM_NEWROUTE : Nat := 24
def RTM_DELROUTE : Nat := 25
def RTM_GETROUTE : Nat := 26
/-- multicast group 常數（nlWaitEvents 訂閱用）。 -/
def RTMGRP_LINK : Nat := 1
def RTMGRP_IPV4_IFADDR : Nat := 0x10
def RTMGRP_IPV6_IFADDR : Nat := 0x100

/-- 小端讀取（越界回 0）。 -/
def nlU8 (bs : ByteArray) (off : Nat) : Nat :=
  if h : off < bs.size then bs[off].toNat else 0
def nlU16 (bs : ByteArray) (off : Nat) : Nat :=
  nlU8 bs off + nlU8 bs (off + 1) * 256
def nlU32 (bs : ByteArray) (off : Nat) : Nat :=
  nlU16 bs off + nlU16 bs (off + 2) * 65536

private def pushU16 (bs : ByteArray) (v : Nat) : ByteArray :=
  (bs.push (v % 256).toUInt8).push ((v / 256) % 256).toUInt8
private def pushU32 (bs : ByteArray) (v : Nat) : ByteArray :=
  pushU16 (pushU16 bs (v % 65536)) (v / 65536)

/-- 組裝 dump 請求：nlmsghdr（NLM_F_REQUEST|NLM_F_DUMP）+ 對應 gen 訊息
    （ifinfomsg 16B / ifaddrmsg 8B / rtmsg 12B，首 byte 為 family）。
    family：0 = AF_UNSPEC（v4+v6 都回）、2 = AF_INET、10 = AF_INET6。 -/
def nlRequest (msgType : Nat) (family : Nat := 0) : ByteArray :=
  let payloadSize := if msgType == RTM_GETADDR then 8
    else if msgType == RTM_GETROUTE then 12 else 16
  let hdr := pushU32 (pushU16 (pushU16 (pushU32 ByteArray.empty (16 + payloadSize))
    msgType) 0x301) 1
  let hdr := pushU32 hdr 0
  (List.range payloadSize).foldl
    (fun bs i => bs.push (if i == 0 then family.toUInt8 else 0)) hdr

private def align4 (n : Nat) : Nat := (n + 3) / 4 * 4

private def parseNlMsgsAux : Nat → ByteArray → Nat → Array (Nat × ByteArray)
  | 0, _, _ => #[]
  | fuel + 1, bs, off =>
    if off + 16 > bs.size then #[]
    else
      let len := nlU32 bs off
      if len < 16 || off + len > bs.size then #[]
      else #[(nlU16 bs (off + 4), bs.extract (off + 16) (off + len))]
        ++ parseNlMsgsAux fuel bs (off + align4 len)

/-- 解析串接的 nlmsghdr 訊息串：回 (msgType, 訊息本體 bytes) 陣列。
    截斷或長度不合的尾段直接捨棄。 -/
def parseNlMsgs (bs : ByteArray) : Array (Nat × ByteArray) :=
  parseNlMsgsAux bs.size bs 0

private def parseAttrsAux : Nat → ByteArray → Nat → Array (Nat × ByteArray)
  | 0, _, _ => #[]
  | fuel + 1, bs, off =>
    if off + 4 > bs.size then #[]
    else
      let len := nlU16 bs off
      if len < 4 || off + len > bs.size then #[]
      else #[(nlU16 bs (off + 2), bs.extract (off + 4) (off + len))]
        ++ parseAttrsAux fuel bs (off + align4 len)

/-- 解析 rtattr 串（自 off 起）：回 (attrType, 值 bytes) 陣列。 -/
def parseAttrs (bs : ByteArray) (off : Nat) : Array (Nat × ByteArray) :=
  parseAttrsAux bs.size bs off

private def attrBytes (attrs : Array (Nat × ByteArray)) (t : Nat) : Option ByteArray :=
  (attrs.find? (·.1 == t)).map (·.2)
private def attrU32 (attrs : Array (Nat × ByteArray)) (t : Nat) : Nat :=
  match attrBytes attrs t with
  | some bs => nlU32 bs 0
  | none => 0
private def attrStr (attrs : Array (Nat × ByteArray)) (t : Nat) : String :=
  match attrBytes attrs t with
  | some bs =>
    -- 取到第一個 NUL 為止（字串結尾，之後是對齊填充）
    String.fromUTF8! ⟨(bs.data.toList.takeWhile (· != 0)).toArray⟩
  | none => ""

/-- 4 bytes → "a.b.c.d"。 -/
def formatIpv4 (bs : ByteArray) : String :=
  s!"{nlU8 bs 0}.{nlU8 bs 1}.{nlU8 bs 2}.{nlU8 bs 3}"

/-- 16 bytes → IPv6 字串（最長零段 ≥2 壓成 `::`，RFC 5952 精神）。 -/
def formatIpv6 (bs : ByteArray) : String :=
  let groups := (List.range 8).map fun i => nlU16 bs (i * 2) / 256
    + (nlU16 bs (i * 2) % 256) * 256
  -- 找最長連續零段（長度 ≥ 2）
  let rec best : List Nat → Nat → Nat → Nat → Nat → Nat × Nat
    | [], _, _start, len, bstart => if len > 0 && len ≥ 2 then (bstart, len) else (0, 0)
    | g :: rest, idx, start, len, bstart =>
      if g == 0 then
        let (s, l) := if len == 0 then (idx, 1) else (start, len + 1)
        let (bs', bl) := best rest (idx + 1) s l (if l > len then s else bstart)
        if bl ≥ l then (bs', bl) else (s, l)
      else
        let (bs', bl) := best rest (idx + 1) 0 0 bstart
        if len ≥ 2 && len ≥ bl then (start, len) else (bs', bl)
  let (zstart, zlen) := best groups 0 0 0 0
  let hex (g : Nat) : String :=
    let digits := "0123456789abcdef".toList
    if g == 0 then "0"
    else String.ofList ((List.range 4).foldl (fun acc i =>
      let d := (g / 16 ^ (3 - i)) % 16
      if acc.isEmpty && d == 0 then acc else acc ++ [digits.getD d '0']) [])
  if zlen < 2 then String.intercalate ":" (groups.map hex)
  else
    let before := (groups.take zstart).map hex
    let after := (groups.drop (zstart + zlen)).map hex
    String.intercalate ":" before ++ "::" ++ String.intercalate ":" after

/-- MAC bytes → "aa:bb:cc:dd:ee:ff"。 -/
def formatMac (bs : ByteArray) : String :=
  let hex2 (b : Nat) : String :=
    let digits := "0123456789abcdef".toList
    String.ofList [digits.getD (b / 16) '0', digits.getD (b % 16) '0']
  String.intercalate ":" ((List.range bs.size).map fun i => hex2 (nlU8 bs i))

/-- 依 family 格式化位址 bytes（2 = IPv4、10 = IPv6，其他回 hex 長度標示）。 -/
def formatAddr (family : Nat) (bs : ByteArray) : String :=
  if family == 2 then formatIpv4 bs
  else if family == 10 then formatIpv6 bs
  else s!"<family{family}:{bs.size}B>"

/-- netlink 介面（RTM_NEWLINK）。 -/
structure NlLink where
  index : Nat
  name : String
  mac : String
  mtu : Nat
  flags : Nat
  operState : Nat
deriving Repr, Inhabited

namespace NlLink
/-- IFF_UP（0x1）。 -/
def up (l : NlLink) : Bool := l.flags &&& 1 != 0
/-- IFF_RUNNING（0x40，實體 link up）。 -/
def running (l : NlLink) : Bool := l.flags &&& 0x40 != 0
end NlLink

/-- 解析 ifinfomsg 本體（16B 固定 + rtattr）。 -/
def parseNlLink (body : ByteArray) : Option NlLink :=
  if body.size < 16 then none
  else
    let attrs := parseAttrs body 16
    some { index := nlU32 body 4, name := attrStr attrs 3,
           mac := formatMac ((attrBytes attrs 1).getD ByteArray.empty),
           mtu := attrU32 attrs 4, flags := nlU32 body 8,
           operState := match attrBytes attrs 16 with
             | some bs => nlU8 bs 0 | none => 0 }

/-- netlink 位址（RTM_NEWADDR）。 -/
structure NlAddr where
  family : Nat
  index : Nat
  prefixLen : Nat
  scope : Nat
  address : String
  label : String
deriving Repr, Inhabited

/-- 解析 ifaddrmsg 本體（8B 固定 + rtattr；IFA_LOCAL 優先於 IFA_ADDRESS）。 -/
def parseNlAddr (body : ByteArray) : Option NlAddr :=
  if body.size < 8 then none
  else
    let family := nlU8 body 0
    let attrs := parseAttrs body 8
    let addrBs := ((attrBytes attrs 2).or (attrBytes attrs 1)).getD ByteArray.empty
    some { family, index := nlU32 body 4, prefixLen := nlU8 body 1,
           scope := nlU8 body 3, address := formatAddr family addrBs,
           label := attrStr attrs 3 }

/-- netlink 路由（RTM_NEWROUTE）。位址欄位空字串 = 未設定（如 default 的 dst）。 -/
structure NlRoute where
  family : Nat
  dstLen : Nat
  table : Nat
  protocol : Nat
  scope : Nat
  routeType : Nat
  dst : String
  gateway : String
  prefSrc : String
  devIndex : Nat
  metric : Nat
deriving Repr, Inhabited

namespace NlRoute
/-- 是否預設路由（dstLen = 0）。 -/
def isDefault (r : NlRoute) : Bool := r.dstLen == 0
/-- 以介面清單把 devIndex 換成介面名（找不到回空字串）。 -/
def devName (r : NlRoute) (links : Array NlLink) : String :=
  match links.find? (·.index == r.devIndex) with
  | some l => l.name
  | none => ""
end NlRoute

/-- 解析 rtmsg 本體（12B 固定 + rtattr）。 -/
def parseNlRoute (body : ByteArray) : Option NlRoute :=
  if body.size < 12 then none
  else
    let family := nlU8 body 0
    let attrs := parseAttrs body 12
    let fmt (t : Nat) : String := match attrBytes attrs t with
      | some bs => formatAddr family bs | none => ""
    some { family, dstLen := nlU8 body 1, table := nlU8 body 4,
           protocol := nlU8 body 5, scope := nlU8 body 6,
           routeType := nlU8 body 7, dst := fmt 1, gateway := fmt 5,
           prefSrc := fmt 7, devIndex := attrU32 attrs 4,
           metric := attrU32 attrs 6 }

private def nlDump (msgType : Nat) (family : Nat) : IO ByteArray := do
  let raw ← nlRequestFF (nlRequest msgType family) 2000
  if raw.isEmpty then throwLast s!"netlink dump(type={msgType})"
  return raw

/-- RTM_GETLINK：列全部介面（名稱/MAC/MTU/flags）。 -/
def nlLinks : IO (Array NlLink) := do
  let raw ← nlDump RTM_GETLINK 0
  return (parseNlMsgs raw).filterMap fun (t, body) =>
    if t == RTM_NEWLINK then parseNlLink body else none

/-- RTM_GETADDR：列位址（family 0 = v4+v6、2 = v4、10 = v6）。 -/
def nlAddrs (family : Nat := 0) : IO (Array NlAddr) := do
  let raw ← nlDump RTM_GETADDR family
  return (parseNlMsgs raw).filterMap fun (t, body) =>
    if t == RTM_NEWADDR then parseNlAddr body else none

/-- RTM_GETROUTE：列路由（family 0 = v4+v6、2 = v4、10 = v6）。 -/
def nlRoutes (family : Nat := 0) : IO (Array NlRoute) := do
  let raw ← nlDump RTM_GETROUTE family
  return (parseNlMsgs raw).filterMap fun (t, body) =>
    if t == RTM_NEWROUTE then parseNlRoute body else none

/-- netlink 事件（介面/位址變更通知）。 -/
structure NlEvent where
  msgType : Nat
  link : Option NlLink := none
  addr : Option NlAddr := none
deriving Repr, Inhabited

/-- 解析事件 datagram（純函數，樣本可測）。 -/
def parseNlEvents (raw : ByteArray) : Array NlEvent :=
  (parseNlMsgs raw).filterMap fun (t, body) =>
    if t == RTM_NEWLINK || t == RTM_DELLINK then
      (parseNlLink body).map fun l => { msgType := t, link := some l }
    else if t == RTM_NEWADDR || t == RTM_DELADDR then
      (parseNlAddr body).map fun a => { msgType := t, addr := some a }
    else none

/-- 訂閱介面/位址事件，等 timeoutMs 內的第一批；逾時回空陣列（非錯誤）。
    觸發事件需 CAP_NET_ADMIN（改位址/link 狀態），一般程式只訂閱接收。 -/
def nlWaitEvents (timeoutMs : Nat := 1000) : IO (Array NlEvent) := do
  let groups := RTMGRP_LINK ||| RTMGRP_IPV4_IFADDR ||| RTMGRP_IPV6_IFADDR
  let raw ← nlListenFF groups.toUInt32 timeoutMs.toInt32
  if raw.isEmpty then
    let err ← lastError
    if !err.isEmpty then throwLast "netlink listen"
    return #[]
  return parseNlEvents raw

/-! ### 解析層定理（樣本） -/

theorem parseAttrs_empty : parseAttrs ByteArray.empty 0 = #[] := rfl

theorem parseAttrs_sample :
    parseAttrs ⟨#[8, 0, 3, 0, 108, 111, 0, 0]⟩ 0
      = #[(3, ⟨#[108, 111, 0, 0]⟩)] := by native_decide

theorem formatIpv6_loopback :
    formatIpv6 ⟨#[0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,1]⟩ = "::1" := by native_decide

theorem formatIpv6_linklocal :
    formatIpv6 ⟨#[0xfe,0x80,0,0,0,0,0,0,0x70,0xdc,0x7c,0xff,0xfe,0x34,0x2f,0xfd]⟩
      = "fe80::70dc:7cff:fe34:2ffd" := by native_decide

theorem nlRequest_one_msg :
    (parseNlMsgs (nlRequest RTM_GETLINK 0)).map (·.1) = #[RTM_GETLINK] := by
  native_decide

end Net
