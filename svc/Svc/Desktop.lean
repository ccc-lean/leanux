import Svc.Dbus

/-!
# Svc.Desktop — 桌面系統服務 dbus client 群（leanux v1.6）

視窗介面排除，系統服務保留。複用 `Svc.Dbus`（v0.6）：

- 桌面通知 `org.freedesktop.Notifications`：Notify / CloseNotification /
  GetCapabilities / GetServerInformation。
- Secret Service `org.freedesktop.secrets`：OpenSession / SearchItems /
  ReadAlias 子集。
- Avahi mDNS：dbus 介面骨架（GetVersionString 等，system bus）+
  純 Lean mDNS/DNS-SD 封包組裝與解析（名稱壓縮、A/AAAA/PTR/SRV/TXT）。
- NetworkManager `org.freedesktop.NetworkManager`：狀態/裝置骨架 + 探測。
- CUPS：IPP（RFC 8010）請求組裝與回應解析子集（CUPS 本身走 IPP/HTTP，
  非 dbus）。

VM 無 system bus、無真實通知/鑰匙圈服務：測試以自起 session bus +
python 假服務冒煙（見 svc/README-desktop.md），真實服務未驗證。
-/

namespace Svc.Desktop

open Svc.Dbus

/-- 探測 bus 上是否有某 well-known name（NameHasOwner）。 -/
def probeName (c : Conn) (name : String) : IO Bool := do
  try
    let reply ← c.callRaw "org.freedesktop.DBus" "/org/freedesktop/DBus"
      "org.freedesktop.DBus" "NameHasOwner" [.string name]
    return match reply.head? with
      | some (.bool b) => b
      | _ => false
  catch _ => return false

/-! ## 桌面通知 org.freedesktop.Notifications -/

namespace Notify

def dest : String := "org.freedesktop.Notifications"
def path : String := "/org/freedesktop/Notifications"
def iface : String := "org.freedesktop.Notifications"

/-- 一則通知（freedesktop Notifications 規格）。 -/
structure Notification where
  appName : String := "leanux"
  replacesId : Nat := 0
  appIcon : String := ""
  summary : String
  body : String := ""
  actions : List String := []
  hints : List (String × Value) := []
  expireTimeout : Int := -1
deriving Repr, Inhabited

/-- Notify(susssasa{sv}i) → u（通知 id）。 -/
def notify (c : Conn) (n : Notification) : IO Nat := do
  let hints : Value := .array (.dictEntry .string .variant)
    (n.hints.map fun (k, v) => .dictEntry (.string k) (.variant v.sig v))
  let reply ← c.callRaw dest path iface "Notify"
    [.string n.appName, .uint32 n.replacesId, .string n.appIcon,
     .string n.summary, .string n.body,
     .array .string (n.actions.map .string), hints, .int32 n.expireTimeout]
  match reply.head? with
  | some (.uint32 id) => return id
  | _ => throw (IO.userError "desktop: Notify bad reply")

/-- CloseNotification(u)。 -/
def closeNotification (c : Conn) (id : Nat) : IO Unit := do
  let _ ← c.callRaw dest path iface "CloseNotification" [.uint32 id]
  return

/-- GetCapabilities() → as。 -/
def getCapabilities (c : Conn) : IO (List String) := do
  let reply ← c.callRaw dest path iface "GetCapabilities" []
  match reply.head?.bind Value.asArray with
  | some items => return items.filterMap Value.asString
  | none => throw (IO.userError "desktop: GetCapabilities bad reply")

/-- GetServerInformation() → (name, vendor, version, specVersion)。 -/
def getServerInformation (c : Conn) : IO (String × String × String × String) := do
  let reply ← c.callRaw dest path iface "GetServerInformation" []
  match reply.map Value.asString with
  | [some a, some b, some d, some e] => return (a, b, d, e)
  | _ => throw (IO.userError "desktop: GetServerInformation bad reply")

end Notify

/-! ## Secret Service org.freedesktop.secrets -/

namespace Secrets

def dest : String := "org.freedesktop.secrets"
def path : String := "/org/freedesktop/secrets"
def iface : String := "org.freedesktop.secrets.Service"

/-- OpenSession(algorithm s, input v) → (output v, result o)。
    plain 演算法 input 為空字串 variant。 -/
def openSession (c : Conn) (algorithm : String := "plain")
    (input : Value := .string "") : IO (Value × String) := do
  let reply ← c.callRaw dest path iface "OpenSession"
    [.string algorithm, .variant input.sig input]
  match reply with
  | [.variant _ out, .objectPath session] => return (out, session)
  | _ => throw (IO.userError "desktop: OpenSession bad reply")

/-- SearchItems(attributes a{ss}) → (unlocked ao, locked ao)。 -/
def searchItems (c : Conn) (attrs : List (String × String)) :
    IO (List String × List String) := do
  let dict : Value := .array (.dictEntry .string .string)
    (attrs.map fun (k, v) => .dictEntry (.string k) (.string v))
  let reply ← c.callRaw dest path iface "SearchItems" [dict]
  let paths (v : Value) : List String :=
    (v.asArray.getD []).filterMap Value.asString
  match reply with
  | [unlocked, locked] => return (paths unlocked, paths locked)
  | _ => throw (IO.userError "desktop: SearchItems bad reply")

/-- ReadAlias(name s) → o（無此 alias 回 "/"）。 -/
def readAlias (c : Conn) (name : String) : IO String := do
  let reply ← c.callRaw dest path iface "ReadAlias" [.string name]
  match reply.head?.bind Value.asString with
  | some p => return p
  | none => throw (IO.userError "desktop: ReadAlias bad reply")

end Secrets

/-! ## Avahi（dbus 骨架，system bus） -/

namespace Avahi

def dest : String := "org.freedesktop.Avahi"
def path : String := "/"
def iface : String := "org.freedesktop.Avahi.Server"

/-- GetVersionString() → s。 -/
def getVersionString (c : Conn) : IO String := do
  let reply ← c.callRaw dest path iface "GetVersionString" []
  match reply.head?.bind Value.asString with
  | some s => return s
  | none => throw (IO.userError "desktop: Avahi GetVersionString bad reply")

/-- GetHostName() → s / GetDomainName() → s。 -/
def getHostName (c : Conn) : IO String := do
  let reply ← c.callRaw dest path iface "GetHostName" []
  match reply.head?.bind Value.asString with
  | some s => return s
  | none => throw (IO.userError "desktop: Avahi GetHostName bad reply")

def getDomainName (c : Conn) : IO String := do
  let reply ← c.callRaw dest path iface "GetDomainName" []
  match reply.head?.bind Value.asString with
  | some s => return s
  | none => throw (IO.userError "desktop: Avahi GetDomainName bad reply")

/-- ResolveHostName(interface i, protocol i, name s, aprotocol i, flags u)
    → (interface, protocol, name, aprotocol, address, flags)。骨架。 -/
def resolveHostName (c : Conn) (name : String) : IO String := do
  let reply ← c.callRaw dest path iface "ResolveHostName"
    [.int32 (-1), .int32 (-1), .string name, .int32 (-1), .uint32 0]
  match reply[4]?.bind Value.asString with
  | some addr => return addr
  | none => throw (IO.userError "desktop: Avahi ResolveHostName bad reply")

end Avahi

/-! ## 純 Lean mDNS / DNS-SD 封包

DNS 訊息格式（RFC 1035）子集：header、question、answer/authority/
additional RR，名稱壓縮指標。mDNS 用 UDP 5353 多播 224.0.0.251；
VM sandbox 擋 sendto，多播實測不可行——封包層純函數驗證，
傳輸由呼叫端以 Net.UdpSocket 送出（一般 Linux 可用）。 -/

namespace Mdns

/-- DNS RR 型別常數。 -/
def qtypeA : Nat := 1
def qtypePTR : Nat := 12
def qtypeTXT : Nat := 16
def qtypeAAAA : Nat := 28
def qtypeSRV : Nat := 33
def qclassIN : Nat := 1

structure Question where
  name : String
  qtype : Nat
  qclass : Nat
deriving Repr, Inhabited, DecidableEq

structure Record where
  name : String
  rtype : Nat
  rclass : Nat
  ttl : Nat
  /-- 解析後的 rdata 文字（A/AAAA 位址、PTR/SRV 目標、TXT 串接），
      未知型別為 hex。 -/
  rdata : String
  /-- SRV 專用：(priority, weight, port)，其他型別 none。 -/
  srv : Option (Nat × Nat × Nat) := none
deriving Repr, Inhabited

structure Packet where
  id : Nat
  isResponse : Bool
  questions : List Question
  answers : List Record
  authorities : List Record
  additionals : List Record
deriving Repr, Inhabited

private def put16 (b : ByteArray) (v : Nat) : ByteArray :=
  b.push (UInt8.ofNat (v / 256 % 256)) |>.push (UInt8.ofNat (v % 256))

/-- 名稱編碼：label 長度前綴 + 0 結尾（不壓縮）。 -/
def encodeName (name : String) : ByteArray := Id.run do
  let mut out := ByteArray.empty
  for label in name.splitOn "." do
    if label.isEmpty then continue
    let bytes := label.toUTF8
    out := out.push (UInt8.ofNat bytes.size) ++ bytes
  return out.push 0

/-- 組 mDNS query（id=0、RD=0，DNS-SD 瀏覽如 `_http._tcp.local` PTR）。 -/
def buildQuery (name : String) (qtype : Nat) : ByteArray := Id.run do
  let mut out := ByteArray.empty
  out := put16 out 0        -- id（mDNS 為 0）
  out := put16 out 0        -- flags：query
  out := put16 out 1        -- qdcount
  out := put16 out 0        -- ancount
  out := put16 out 0        -- nscount
  out := put16 out 0        -- arcount
  out := out ++ encodeName name
  out := put16 out qtype
  out := put16 out qclassIN
  return out

private def get16 (b : ByteArray) (off : Nat) : Nat :=
  b[off]!.toNat * 256 + b[off + 1]!.toNat

private def get32 (b : ByteArray) (off : Nat) : Nat :=
  get16 b off * 65536 + get16 b (off + 2)

/-- 讀名稱（支援壓縮指標），回 (名稱, 消耗後 offset)。
    fuel 防指標迴圈。 -/
partial def readName (b : ByteArray) (off : Nat) : Option (String × Nat) :=
  go 32 off []
where
  go : Nat → Nat → List String → Option (String × Nat)
    | 0, _, _ => none
    | _ + 1, pos, acc =>
      if pos >= b.size then none
      else
        let len := b[pos]!.toNat
        if len == 0 then some (".".intercalate acc.reverse, pos + 1)
        else if len >= 0xc0 then
          if pos + 1 >= b.size then none
          else
            let ptr := (len % 0x40) * 256 + b[pos + 1]!.toNat
            match go 16 ptr acc with
            | some (name, _) => some (name, pos + 2)
            | none => none
        else if pos + 1 + len > b.size then none
        else
          let label := (String.fromUTF8? (b.extract (pos + 1) (pos + 1 + len))).getD ""
          go 31 (pos + 1 + len) (label :: acc)

private def hexOf (b : ByteArray) : String :=
  String.join (b.toList.map fun x =>
    let h := "0123456789abcdef"
    String.ofList [h.toList[x.toNat / 16]!, h.toList[x.toNat % 16]!])

private def formatRdata (b : ByteArray) (rtype : Nat) (off len : Nat) :
    String × Option (Nat × Nat × Nat) :=
  match rtype with
  | 1 => -- A
      if len == 4 then
        (s!"{b[off]!.toNat}.{b[off+1]!.toNat}.{b[off+2]!.toNat}.{b[off+3]!.toNat}", none)
      else (hexOf (b.extract off (off + len)), none)
  | 28 => -- AAAA（不壓縮零段）
      if len == 16 then
        let groups := (List.range 8).map fun i =>
          Nat.toDigits 16 (get16 b (off + i * 2)) |> String.ofList
        (":".intercalate groups, none)
      else (hexOf (b.extract off (off + len)), none)
  | 12 => -- PTR
      ((readName b off).map Prod.fst |>.getD "", none)
  | 33 => -- SRV
      if len >= 7 then
        let pri := get16 b off
        let weight := get16 b (off + 2)
        let port := get16 b (off + 4)
        let target := (readName b (off + 6)).map Prod.fst |>.getD ""
        (target, some (pri, weight, port))
      else (hexOf (b.extract off (off + len)), none)
  | 16 => -- TXT：長度前綴字串串接，以 ; 分隔
      let rec go : Nat → Nat → List String → List String
        | 0, _, acc => acc.reverse
        | fuel + 1, pos, acc =>
          if pos >= off + len then acc.reverse
          else
            let l := b[pos]!.toNat
            let s := (String.fromUTF8? (b.extract (pos + 1) (pos + 1 + l))).getD ""
            go fuel (pos + 1 + l) (s :: acc)
      (";".intercalate (go 64 off []), none)
  | _ => (hexOf (b.extract off (off + len)), none)

private partial def readQuestions (b : ByteArray) :
    Nat → Nat → List Question → Option (List Question × Nat)
  | 0, off, acc => some (acc.reverse, off)
  | n + 1, off, acc => do
      let (name, off1) ← readName b off
      if off1 + 4 > b.size then none
      else (readQuestions b n (off1 + 4)
        ({ name, qtype := get16 b off1, qclass := get16 b (off1 + 2) } :: acc))

private partial def readRecords (b : ByteArray) :
    Nat → Nat → List Record → Option (List Record × Nat)
  | 0, off, acc => some (acc.reverse, off)
  | n + 1, off, acc => do
      let (name, off1) ← readName b off
      if off1 + 10 > b.size then none
      else
        let rtype := get16 b off1
        let rclass := get16 b (off1 + 2) % 0x8000  -- 去 cache-flush bit
        let ttl := get32 b (off1 + 4)
        let rdlen := get16 b (off1 + 8)
        let rdataOff := off1 + 10
        if rdataOff + rdlen > b.size then none
        else
          let (rdata, srv) := formatRdata b rtype rdataOff rdlen
          readRecords b n (rdataOff + rdlen)
            ({ name, rtype, rclass, ttl, rdata, srv } :: acc)

/-- 解析 DNS/mDNS 封包。 -/
def parsePacket (b : ByteArray) : Option Packet := do
  if b.size < 12 then none
  else
    let id := get16 b 0
    let flags := get16 b 2
    let (questions, off1) ← readQuestions b (get16 b 4) 12 []
    let (answers, off2) ← readRecords b (get16 b 6) off1 []
    let (authorities, off3) ← readRecords b (get16 b 8) off2 []
    let (additionals, _) ← readRecords b (get16 b 10) off3 []
    return { id, isResponse := flags >= 0x8000, questions, answers,
             authorities, additionals }

end Mdns

/-! ## NetworkManager（dbus 骨架，system bus） -/

namespace NetworkManager

def dest : String := "org.freedesktop.NetworkManager"
def path : String := "/org/freedesktop/NetworkManager"
def iface : String := "org.freedesktop.NetworkManager"

/-- NMState：0 unknown / 10 asleep / 20 disconnected / 30 disconnecting /
    40 connecting / 50 connected-local / 60 connected-site / 70 connected-global。 -/
def stateName : Nat → String
  | 0 => "unknown" | 10 => "asleep" | 20 => "disconnected"
  | 30 => "disconnecting" | 40 => "connecting" | 50 => "connected-local"
  | 60 => "connected-site" | 70 => "connected-global"
  | _ => "other"

/-- State 屬性（Properties.Get → u）。 -/
def getState (c : Conn) : IO Nat := do
  let v ← c.propertiesGet dest path iface "State"
  match v with
  | .uint32 n => return n
  | _ => throw (IO.userError "desktop: NM State bad reply")

/-- Version 屬性（s）。 -/
def getVersion (c : Conn) : IO String := do
  let v ← c.propertiesGet dest path iface "Version"
  match v.asString with
  | some s => return s
  | none => throw (IO.userError "desktop: NM Version bad reply")

/-- GetDevices() → ao。 -/
def getDevices (c : Conn) : IO (List String) := do
  let reply ← c.callRaw dest path iface "GetDevices" []
  match reply.head?.bind Value.asArray with
  | some items => return items.filterMap Value.asString
  | none => throw (IO.userError "desktop: NM GetDevices bad reply")

end NetworkManager

/-! ## CUPS IPP 子集（RFC 8010）

IPP 訊息：version(2) + operation/status(2) + request-id(4) +
屬性群組（delimiter tag + 屬性）+ end-of-attributes(0x03) + 資料。
CUPS 走 HTTP POST /（631 port），此處只做訊息編解碼。 -/

namespace Ipp

/-- IPP operation ids（子集）。 -/
def opPrintJob : Nat := 0x0002
def opGetPrinterAttributes : Nat := 0x000b
def opCupsGetPrinters : Nat := 0x4002
def opCupsGetDefault : Nat := 0x4001

/-- 屬性值 tag 子集。 -/
def tagInteger : Nat := 0x21
def tagBoolean : Nat := 0x22
def tagEnum : Nat := 0x23
def tagText : Nat := 0x41
def tagName : Nat := 0x42
def tagKeyword : Nat := 0x44
def tagUri : Nat := 0x45
def tagCharset : Nat := 0x47
def tagLanguage : Nat := 0x48

structure Attr where
  tag : Nat
  name : String
  /-- 文字值（整數/布林以十進位字串呈現）。 -/
  value : String
deriving Repr, Inhabited, DecidableEq

structure Group where
  /-- delimiter tag：1 operation / 2 job / 4 printer / 5 unsupported。 -/
  tag : Nat
  attrs : List Attr
deriving Repr, Inhabited

structure Message where
  major : Nat
  minor : Nat
  /-- request 為 operation-id，response 為 status-code。 -/
  code : Nat
  requestId : Nat
  groups : List Group
deriving Repr, Inhabited

private def put16 (b : ByteArray) (v : Nat) : ByteArray :=
  b.push (UInt8.ofNat (v / 256 % 256)) |>.push (UInt8.ofNat (v % 256))

private def put32 (b : ByteArray) (v : Nat) : ByteArray :=
  put16 (put16 b (v / 65536)) v

private def putAttr (b : ByteArray) (a : Attr) : ByteArray := Id.run do
  let mut out := b.push (UInt8.ofNat a.tag)
  let nameB := a.name.toUTF8
  out := put16 out nameB.size ++ nameB
  if a.tag == tagInteger || a.tag == tagEnum then
    out := put16 out 4
    out := put32 out (a.value.toNat?.getD 0)
  else if a.tag == tagBoolean then
    out := put16 out 1
    out := out.push (if a.value == "true" then 1 else 0)
  else
    let valB := a.value.toUTF8
    out := put16 out valB.size ++ valB
  return out

/-- 組 IPP request（operation 群組自動帶 charset/language 屬性）。 -/
def buildRequest (op requestId : Nat) (attrs : List Attr) : ByteArray := Id.run do
  let mut out := ByteArray.empty
  out := out.push 2 |>.push 0          -- IPP 2.0
  out := put16 out op
  out := put32 out requestId
  out := out.push 0x01                 -- operation-attributes-tag
  out := putAttr out { tag := tagCharset, name := "attributes-charset",
                       value := "utf-8" }
  out := putAttr out { tag := tagLanguage, name := "attributes-natural-language",
                       value := "en" }
  for a in attrs do out := putAttr out a
  out := out.push 0x03                 -- end-of-attributes
  return out

private def get16 (b : ByteArray) (off : Nat) : Nat :=
  b[off]!.toNat * 256 + b[off + 1]!.toNat

private def get32 (b : ByteArray) (off : Nat) : Nat :=
  get16 b off * 65536 + get16 b (off + 2)

/-- 解析 IPP 訊息（request/response 共用）。多值屬性（name-length=0）
    以同名 Attr 連續呈現。 -/
partial def parseMessage (b : ByteArray) : Option Message := do
  if b.size < 8 then none
  else
    let major := b[0]!.toNat
    let minor := b[1]!.toNat
    let code := get16 b 2
    let requestId := get32 b 4
    let (groups, _) ← go 1024 8 [] 0 "" []
    return { major, minor, code, requestId, groups }
where
  go : Nat → Nat → List Group → Nat → String → List Attr →
      Option (List Group × Nat)
    | 0, _, _, _, _, _ => none
    | _ + 1, off, groups, curTag, lastName, curAttrs =>
      if off >= b.size then none
      else
        let tag := b[off]!.toNat
        if tag == 0x03 then
          some (groups ++ [{ tag := curTag, attrs := curAttrs }], off + 1)
        else if tag < 0x10 then
          let groups' := if curTag == 0 then groups
            else groups ++ [{ tag := curTag, attrs := curAttrs }]
          go 1023 (off + 1) groups' tag "" []
        else if off + 3 > b.size then none
        else
          let nameLen := get16 b (off + 1)
          let nameOff := off + 3
          if nameOff + nameLen + 2 > b.size then none
          else
            let name := if nameLen == 0 then lastName
              else (String.fromUTF8? (b.extract nameOff (nameOff + nameLen))).getD ""
            let valLen := get16 b (nameOff + nameLen)
            let valOff := nameOff + nameLen + 2
            if valOff + valLen > b.size then none
            else
              let value :=
                if (tag == tagInteger || tag == tagEnum) && valLen == 4 then
                  toString (get32 b valOff)
                else if tag == tagBoolean && valLen == 1 then
                  if b[valOff]!.toNat == 0 then "false" else "true"
                else (String.fromUTF8? (b.extract valOff (valOff + valLen))).getD ""
              go 1023 (valOff + valLen) groups curTag name
                (curAttrs ++ [{ tag, name, value }])

/-- 在所有群組中找屬性值。 -/
def Message.lookup (m : Message) (name : String) : Option String :=
  m.groups.findSome? fun g =>
    (g.attrs.find? (·.name == name)).map (·.value)

end Ipp

/-! ## 定理（樣本） -/

theorem mdns_query_parse_sample :
    (Mdns.parsePacket (Mdns.buildQuery "_http._tcp.local" Mdns.qtypePTR)).map
      (fun p => p.questions.map (·.name)) = some ["_http._tcp.local"] := by
  native_decide

theorem ipp_build_parse_sample :
    (Ipp.parseMessage (Ipp.buildRequest Ipp.opCupsGetPrinters 7 [])).map
      (fun m => (m.code, m.requestId, m.lookup "attributes-charset"))
      = some (0x4002, 7, some "utf-8") := by
  native_decide

theorem nm_state_name_sample :
    NetworkManager.stateName 70 = "connected-global" := by
  native_decide

end Svc.Desktop
