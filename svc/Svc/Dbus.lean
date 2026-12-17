import Net.Socket
import Sys.Env

/-!
# Svc.Dbus — D-Bus client 子集（leanux v0.6）

純 Lean 訊息編解碼（little-endian）+ unix socket 認證/呼叫。
型別子集：y b n q i u x t d s o g a v () {}（dict entry）。
API：`connect`（session bus 位址字串）、`call`、`hello`、`listNames`、
`getNameOwner`、`propertiesGet`。
VM 無 system bus，systemd D-Bus 未驗證（只驗 session bus，見 README-dbus）。
-/

namespace Svc.Dbus

/-- D-Bus 型別簽名（單一完整型別）。 -/
inductive Sig where
  | byte | bool | int16 | uint16 | int32 | uint32 | int64 | uint64
  | double | string | objectPath | signature
  | array (elem : Sig)
  | variant
  | struct (fields : List Sig)
  | dictEntry (k v : Sig)
deriving Repr, Inhabited

namespace Sig

def toString : Sig → String
  | .byte => "y" | .bool => "b" | .int16 => "n" | .uint16 => "q"
  | .int32 => "i" | .uint32 => "u" | .int64 => "x" | .uint64 => "t"
  | .double => "d" | .string => "s" | .objectPath => "o" | .signature => "g"
  | .array e => "a" ++ e.toString
  | .variant => "v"
  | .struct fs => "(" ++ String.join (fs.map toString) ++ ")"
  | .dictEntry k v => "{" ++ k.toString ++ v.toString ++ "}"

instance : ToString Sig := ⟨toString⟩

/-- 對齊位元組數。 -/
def align : Sig → Nat
  | .byte | .signature | .variant => 1
  | .int16 | .uint16 => 2
  | .bool | .int32 | .uint32 | .string | .objectPath | .array _ => 4
  | .int64 | .uint64 | .double | .struct _ | .dictEntry _ _ => 8

/-- 解析一個完整型別，回 (型別, 剩餘字元)。fuel 防遞迴爆炸。 -/
partial def parseOne : Nat → List Char → Option (Sig × List Char)
  | 0, _ => none
  | _ + 1, [] => none
  | _ + 1, 'y' :: r => some (.byte, r)
  | _ + 1, 'b' :: r => some (.bool, r)
  | _ + 1, 'n' :: r => some (.int16, r)
  | _ + 1, 'q' :: r => some (.uint16, r)
  | _ + 1, 'i' :: r => some (.int32, r)
  | _ + 1, 'u' :: r => some (.uint32, r)
  | _ + 1, 'x' :: r => some (.int64, r)
  | _ + 1, 't' :: r => some (.uint64, r)
  | _ + 1, 'd' :: r => some (.double, r)
  | _ + 1, 's' :: r => some (.string, r)
  | _ + 1, 'o' :: r => some (.objectPath, r)
  | _ + 1, 'g' :: r => some (.signature, r)
  | _ + 1, 'v' :: r => some (.variant, r)
  | f + 1, 'a' :: r => (parseOne f r).map fun (e, r') => (.array e, r')
  | f + 1, '(' :: r => parseMany f r ')' |>.map fun (fs, r') => (.struct fs, r')
  | f + 1, '{' :: r => do
      let (k, r1) ← parseOne f r
      let (v, r2) ← parseOne f r1
      match r2 with
      | '}' :: r3 => some (.dictEntry k v, r3)
      | _ => none
  | _ + 1, _ => none
where
  parseMany : Nat → List Char → Char → Option (List Sig × List Char)
    | 0, _, _ => none
    | _ + 1, c :: r, close => if c == close then some ([], r) else
        match parseOne 64 (c :: r) with
        | some (s, r') => (parseMany 64 r' close).map fun (ss, r'') => (s :: ss, r'')
        | none => none
    | _ + 1, [], _ => none

/-- 解析完整簽名字串（多個完整型別）。 -/
def parse (s : String) : Option (List Sig) :=
  go 128 s.toList
where
  go : Nat → List Char → Option (List Sig)
    | 0, _ => none
    | _ + 1, [] => some []
    | f + 1, cs => match parseOne 64 cs with
      | some (sig, rest) => (go f rest).map (sig :: ·)
      | none => none

end Sig

/-- D-Bus 值。array 帶元素簽名（空陣列也需要）；variant 帶內含簽名。 -/
inductive Value where
  | byte (v : UInt8)
  | bool (v : Bool)
  | int16 (v : Int) | uint16 (v : Nat)
  | int32 (v : Int) | uint32 (v : Nat)
  | int64 (v : Int) | uint64 (v : Nat)
  | double (v : Float)
  | string (v : String) | objectPath (v : String) | signature (v : String)
  | array (elem : Sig) (items : List Value)
  | variant (sig : Sig) (v : Value)
  | struct (fields : List Value)
  | dictEntry (k v : Value)
deriving Repr, Inhabited

namespace Value

def sig : Value → Sig
  | .byte _ => .byte | .bool _ => .bool
  | .int16 _ => .int16 | .uint16 _ => .uint16
  | .int32 _ => .int32 | .uint32 _ => .uint32
  | .int64 _ => .int64 | .uint64 _ => .uint64
  | .double _ => .double | .string _ => .string
  | .objectPath _ => .objectPath | .signature _ => .signature
  | .array e _ => .array e | .variant _ _ => .variant
  | .struct fs => .struct (fs.map sig)
  | .dictEntry k v => .dictEntry k.sig v.sig

/-- 便利擷取。 -/
def asString : Value → Option String
  | .string s | .objectPath s => some s
  | _ => none

def asArray : Value → Option (List Value)
  | .array _ items => some items
  | _ => none

end Value

/-! ## 編碼（offset 相對訊息開頭，padding 依對齊） -/

private def padTo (buf : ByteArray) (align : Nat) : ByteArray :=
  let rem := buf.size % align
  if rem == 0 then buf else buf ++ ByteArray.mk (Array.replicate (align - rem) 0)

private def putU16 (buf : ByteArray) (v : Nat) : ByteArray :=
  buf.push (v % 256).toUInt8 |>.push ((v / 256) % 256).toUInt8

private def putU32 (buf : ByteArray) (v : Nat) : ByteArray :=
  putU16 (putU16 buf (v % 65536)) ((v / 65536) % 65536)

private def putU64 (buf : ByteArray) (v : Nat) : ByteArray :=
  putU32 (putU32 buf (v % 4294967296)) ((v / 4294967296) % 4294967296)

private def putStr (buf : ByteArray) (s : String) : ByteArray :=
  (putU32 buf s.toUTF8.size ++ s.toUTF8).push 0

/-- 編碼單一值（先依型別對齊）。 -/
partial def encodeValue (buf : ByteArray) : Value → ByteArray
  | .byte v => buf.push v
  | .bool v => putU32 (padTo buf 4) (if v then 1 else 0)
  | .int16 v => putU16 (padTo buf 2) (v % 65536).toNat
  | .uint16 v => putU16 (padTo buf 2) v
  | .int32 v => putU32 (padTo buf 4) (v % 4294967296).toNat
  | .uint32 v => putU32 (padTo buf 4) v
  | .int64 v => putU64 (padTo buf 8) (v % 18446744073709551616).toNat
  | .uint64 v => putU64 (padTo buf 8) v
  | .double v => putU64 (padTo buf 8) v.toBits.toNat
  | .string s => putStr (padTo buf 4) s
  | .objectPath s => putStr (padTo buf 4) s
  | .signature s => ((buf.push s.toUTF8.size.toUInt8) ++ s.toUTF8).push 0
  | .array elem items =>
      let start := padTo buf 4
      let bodyStart := padTo (start ++ ByteArray.mk (Array.replicate 4 0)) elem.align
      let body := items.foldl encodeValue bodyStart
      let payloadLen := body.size - bodyStart.size
      -- 回填長度（bodyStart 前 4 bytes 之前可能有 elem 對齊 padding）
      let lenPos := start.size
      let filled := (body.extract 0 lenPos) ++
        (putU32 ByteArray.empty payloadLen) ++
        (body.extract (lenPos + 4) body.size)
      filled
  | .variant sig v =>
      encodeValue (encodeValue buf (.signature sig.toString)) v
  | .struct fields => fields.foldl encodeValue (padTo buf 8)
  | .dictEntry k v => encodeValue (encodeValue (padTo buf 8) k) v

/-- 編碼一串值（訊息 body，offset 從 header 後 8 對齊處起算需傳 base）。 -/
def encodeValues (base : ByteArray) (vals : List Value) : ByteArray :=
  vals.foldl encodeValue base

/-! ## 解碼 -/

private def getU8 (b : ByteArray) (off : Nat) : Except String UInt8 :=
  match b[off]? with
  | some v => .ok v
  | none => .error s!"dbus: truncated at {off}"

private def getU16 (b : ByteArray) (off : Nat) : Except String Nat := do
  let lo ← getU8 b off; let hi ← getU8 b (off + 1)
  return lo.toNat + hi.toNat * 256

private def getU32 (b : ByteArray) (off : Nat) : Except String Nat := do
  let lo ← getU16 b off; let hi ← getU16 b (off + 2)
  return lo + hi * 65536

private def getU64 (b : ByteArray) (off : Nat) : Except String Nat := do
  let lo ← getU32 b off; let hi ← getU32 b (off + 4)
  return lo + hi * 4294967296

private def alignOff (off align : Nat) : Nat :=
  let rem := off % align
  if rem == 0 then off else off + (align - rem)

private def signExtend (v bits : Nat) : Int :=
  if v >= 2 ^ (bits - 1) then (v : Int) - 2 ^ bits else v

/-- 依簽名解碼單一值，回 (值, 新 offset)。 -/
partial def decodeValue (b : ByteArray) (sig : Sig) (off : Nat) :
    Except String (Value × Nat) := do
  let off := alignOff off sig.align
  match sig with
  | .byte => let v ← getU8 b off; return (.byte v, off + 1)
  | .bool => let v ← getU32 b off; return (.bool (v != 0), off + 4)
  | .int16 => let v ← getU16 b off; return (.int16 (signExtend v 16), off + 2)
  | .uint16 => let v ← getU16 b off; return (.uint16 v, off + 2)
  | .int32 => let v ← getU32 b off; return (.int32 (signExtend v 32), off + 4)
  | .uint32 => let v ← getU32 b off; return (.uint32 v, off + 4)
  | .int64 => let v ← getU64 b off; return (.int64 (signExtend v 64), off + 8)
  | .uint64 => let v ← getU64 b off; return (.uint64 v, off + 8)
  | .double => let v ← getU64 b off; return (.double (Float.ofBits v.toUInt64), off + 8)
  | .string =>
      let len ← getU32 b off
      let bytes := b.extract (off + 4) (off + 4 + len)
      if bytes.size != len then throw "dbus: truncated string"
      match String.fromUTF8? bytes with
      | some str => return (.string str, off + 4 + len + 1)
      | none => throw "dbus: invalid utf8 string"
  | .objectPath =>
      let (v, o) ← decodeValue b .string off
      match v with
      | .string s => return (.objectPath s, o)
      | _ => throw "dbus: objectPath decode"
  | .signature =>
      let len ← getU8 b off
      let bytes := b.extract (off + 1) (off + 1 + len.toNat)
      if bytes.size != len.toNat then throw "dbus: truncated signature"
      match String.fromUTF8? bytes with
      | some str => return (.signature str, off + 1 + len.toNat + 1)
      | none => throw "dbus: invalid utf8 signature"
  | .array elem =>
      let len ← getU32 b off
      let start := alignOff (off + 4) elem.align
      let stop := start + len
      let rec goArr (o : Nat) (acc : List Value) : Except String (List Value × Nat) :=
        if o >= stop then .ok (acc.reverse, stop)
        else match decodeValue b elem o with
          | .ok (v, o') => if o' > o then goArr o' (v :: acc) else .error "dbus: array no progress"
          | .error e => .error e
      let (items, o) ← goArr start []
      return (.array elem items, o)
  | .variant =>
      let (sv, o1) ← decodeValue b .signature off
      match sv with
      | .signature s =>
          match Sig.parse s with
          | some [inner] =>
              let (v, o2) ← decodeValue b inner o1
              return (.variant inner v, o2)
          | _ => throw s!"dbus: bad variant signature {s}"
      | _ => throw "dbus: variant decode"
  | .struct fields =>
      let rec goStruct (fs : List Sig) (o : Nat) (acc : List Value) :
          Except String (List Value × Nat) :=
        match fs with
        | [] => .ok (acc.reverse, o)
        | f :: rest => match decodeValue b f o with
          | .ok (v, o') => goStruct rest o' (v :: acc)
          | .error e => .error e
      let (vals, o) ← goStruct fields off []
      return (.struct vals, o)
  | .dictEntry ks vs =>
      let (k, o1) ← decodeValue b ks off
      let (v, o2) ← decodeValue b vs o1
      return (.dictEntry k v, o2)

/-- 依簽名串解碼 body。 -/
def decodeValues (b : ByteArray) (sigStr : String) (off : Nat) :
    Except String (List Value) := do
  let sigs ← match Sig.parse sigStr with
    | some ss => .ok ss
    | none => .error s!"dbus: bad signature {sigStr}"
  let rec go (fs : List Sig) (o : Nat) (acc : List Value) :
      Except String (List Value) :=
    match fs with
    | [] => .ok acc.reverse
    | f :: rest => match decodeValue b f o with
      | .ok (v, o') => go rest o' (v :: acc)
      | .error e => .error e
  go sigs off []

/-! ## 訊息 -/

/-- 訊息型別：1 method call、2 return、3 error、4 signal。 -/
structure Message where
  msgType : UInt8
  flags : UInt8 := 0
  serial : Nat
  fields : List (UInt8 × Value) := []  -- header fields（code, variant 內容）
  body : List Value := []
deriving Repr, Inhabited

namespace Message

def field (m : Message) (code : UInt8) : Option Value :=
  (m.fields.find? (·.1 == code)).map (·.2)

def replySerial (m : Message) : Option Nat :=
  match m.field 5 with
  | some (.uint32 n) => some n
  | _ => none

def errorName (m : Message) : Option String :=
  (m.field 4).bind Value.asString

def signature (m : Message) : String :=
  match m.field 8 with
  | some (.signature s) => s
  | _ => ""

/-- 編碼完整訊息。body 簽名由 body 值推得（空 body 無簽名欄位）。 -/
def encode (m : Message) : ByteArray :=
  let bodySig := String.join (m.body.map (·.sig.toString))
  let fields := if m.body.isEmpty then m.fields
    else m.fields ++ [(8, .signature bodySig)]
  let fieldsVal : Value := .array (.struct [.byte, .variant])
    (fields.map fun (code, v) => .struct [.byte code, .variant v.sig v])
  -- header 固定 12 bytes + fields array（a(yv) 對齊 4，offset 12 已對齊）
  let header0 : ByteArray := ByteArray.mk #[0x6c, m.msgType, m.flags, 1]
  let header1 := putU32 (putU32 header0 0) m.serial  -- bodyLen 先佔位
  let withFields := encodeValue header1 fieldsVal
  let padded := padTo withFields 8
  let full := encodeValues padded m.body
  let bodyLen := full.size - padded.size
  -- 回填 bodyLen（offset 4）
  (full.extract 0 4) ++ putU32 ByteArray.empty bodyLen ++
    (full.extract 8 full.size)

/-- 訊息總長（header 16+fields 對齊 8 + body）；資料不足回 none。 -/
def totalLength (b : ByteArray) : Option Nat := do
  if b.size < 16 then none
  else
    let bodyLen ← (getU32 b 4).toOption
    let fieldsLen ← (getU32 b 12).toOption
    let headerEnd := alignOff (16 + fieldsLen) 8
    some (headerEnd + bodyLen)

/-- 解碼完整訊息 bytes。 -/
def decode (b : ByteArray) : Except String Message := do
  if b.size < 16 then throw "dbus: short message"
  if b[0]! != 0x6c then throw "dbus: only little-endian supported"
  let msgType := b[1]!
  let flags := b[2]!
  let serial ← getU32 b 8
  let fieldsLen ← getU32 b 12
  let (fieldsVal, _) ← decodeValue b (.array (.struct [.byte, .variant])) 12
  let fields : List (UInt8 × Value) := match fieldsVal with
    | .array _ items => items.filterMap fun item => match item with
      | .struct [.byte code, .variant _ v] => some (code, v)
      | _ => none
    | _ => []
  let bodyOff := alignOff (16 + fieldsLen) 8
  let sigStr := match (fields.find? (·.1 == 8)).map (·.2) with
    | some (.signature s) => s
    | _ => ""
  let body ← if sigStr.isEmpty then .ok [] else decodeValues b sigStr bodyOff
  return { msgType, flags, serial, fields, body }

end Message

/-- method call 訊息組裝。 -/
def methodCall (serial : Nat) (dest path iface member : String)
    (args : List Value := []) : Message where
  msgType := 1
  serial := serial
  fields := [(1, .objectPath path), (2, .string iface), (3, .string member),
             (6, .string dest)]
  body := args

/-! ## Client -/

@[extern "leanux_sandbox_unix_connect"]
private opaque unixConnectFF (path : @& String) (abstract_ : Bool) : IO Int32

structure Conn where
  stream : Net.Stream
  serialRef : IO.Ref Nat
  bufferRef : IO.Ref ByteArray
  uniqueName : String

private def hexEncode (s : String) : String :=
  String.join (s.toUTF8.toList.map fun b =>
    let h := "0123456789abcdef"
    String.ofList [h.toList[b.toNat / 16]!, h.toList[b.toNat % 16]!])

private def readLine (s : Net.Stream) : IO String := do
  let mut acc := ByteArray.empty
  let mut done := false
  while !done do
    let chunk ← s.recv 1
    if chunk.isEmpty then throw (IO.userError "dbus: auth EOF")
    acc := acc ++ chunk
    if chunk[0]! == 0x0a then done := true
  return ((String.fromUTF8? acc).getD "").trimAscii.toString

/-- 解析位址字串（unix:path=... / unix:abstract=...，取第一個位址）。
    回 (path, isAbstract)。 -/
def parseAddress (addr : String) : Option (String × Bool) := do
  let first := (addr.splitOn ";").headD ""
  let params := ((first.splitOn ":").drop 1).headD ""
  let pairs := (params.splitOn ",").filterMap fun kv =>
    match kv.splitOn "=" with
    | [k, v] => some (k, v)
    | _ => none
  match pairs.lookup "path" with
  | some p => some (p, false)
  | none => (pairs.lookup "abstract").map (·, true)

namespace Conn

private def readMessage (c : Conn) : IO Message := do
  let mut buf ← c.bufferRef.get
  let mut msg : Option Message := none
  while msg.isNone do
    match Message.totalLength buf with
    | some total =>
        if buf.size >= total then
          let raw := buf.extract 0 total
          c.bufferRef.set (buf.extract total buf.size)
          match Message.decode raw with
          | .ok m => msg := some m
          | .error e => throw (IO.userError e)
        else
          let chunk ← c.stream.recv 8192
          if chunk.isEmpty then throw (IO.userError "dbus: EOF")
          buf := buf ++ chunk
    | none =>
        let chunk ← c.stream.recv 8192
        if chunk.isEmpty then throw (IO.userError "dbus: EOF")
        buf := buf ++ chunk
  return msg.get!

/-- 送 method call 並等 reply（跳過 signal/其他訊息）。error reply 拋例外。 -/
def callRaw (c : Conn) (dest path iface member : String)
    (args : List Value := []) : IO (List Value) := do
  let serial ← c.serialRef.get
  c.serialRef.set (serial + 1)
  let msg := methodCall serial dest path iface member args
  let _ ← c.stream.sendAll msg.encode
  let mut result : Option (List Value) := none
  while result.isNone do
    let reply ← c.readMessage
    if reply.replySerial == some serial then
      if reply.msgType == 3 then
        let ename := reply.errorName.getD "unknown error"
        let emsg := (reply.body.head?.bind Value.asString).getD ""
        throw (IO.userError s!"dbus error {ename}: {emsg}")
      result := some reply.body
  return result.get!

/-- org.freedesktop.DBus.ListNames → as。 -/
def listNames (c : Conn) : IO (List String) := do
  let reply ← c.callRaw "org.freedesktop.DBus" "/org/freedesktop/DBus"
    "org.freedesktop.DBus" "ListNames" []
  match reply.head?.bind Value.asArray with
  | some items => return items.filterMap Value.asString
  | none => throw (IO.userError "dbus: ListNames bad reply")

/-- org.freedesktop.DBus.GetNameOwner(name) → s。 -/
def getNameOwner (c : Conn) (name : String) : IO String := do
  let reply ← c.callRaw "org.freedesktop.DBus" "/org/freedesktop/DBus"
    "org.freedesktop.DBus" "GetNameOwner" [.string name]
  match reply.head?.bind Value.asString with
  | some s => return s
  | none => throw (IO.userError "dbus: GetNameOwner bad reply")

/-- org.freedesktop.DBus.Properties.Get(iface, prop) → v（回 variant 內容）。 -/
def propertiesGet (c : Conn) (dest path iface prop : String) : IO Value := do
  let reply ← c.callRaw dest path "org.freedesktop.DBus.Properties" "Get"
    [.string iface, .string prop]
  match reply.head? with
  | some (.variant _ v) => return v
  | some v => return v
  | none => throw (IO.userError "dbus: Properties.Get bad reply")

def close (c : Conn) : IO Unit := c.stream.close

end Conn

/-- 連到 bus 並完成 AUTH EXTERNAL + BEGIN + Hello。 -/
def connect (addr : String) : IO Conn := do
  let (path, isAbstract) ← match parseAddress addr with
    | some x => pure x
    | none => throw (IO.userError s!"dbus: unsupported address {addr}")
  let fd ← unixConnectFF path isAbstract
  if fd < 0 then throw (IO.userError s!"dbus: unix connect {path} failed")
  let stream : Net.Stream := ⟨fd⟩
  let uid ← Sys.Env.getuid
  let _ ← stream.sendAll (ByteArray.mk #[0] ++
    s!"AUTH EXTERNAL {hexEncode (toString uid)}\r\n".toUTF8)
  let resp ← readLine stream
  unless resp.startsWith "OK" do
    throw (IO.userError s!"dbus: auth failed: {resp}")
  let _ ← stream.sendStr "BEGIN\r\n"
  let conn : Conn := { stream, serialRef := ← IO.mkRef 1,
                        bufferRef := ← IO.mkRef ByteArray.empty, uniqueName := "" }
  let reply ← conn.callRaw "org.freedesktop.DBus" "/org/freedesktop/DBus"
    "org.freedesktop.DBus" "Hello" []
  let name := (reply.head?.bind Value.asString).getD ""
  return { conn with uniqueName := name }


/-! ## 定理（樣本） -/

theorem sig_parse_sample :
    (Sig.parse "a{sv}").map (fun ss => String.join (ss.map Sig.toString))
      = some "a{sv}" := by
  native_decide

theorem sig_roundtrip_sample :
    (Sig.parse "(is)ay").map (fun ss => String.join (ss.map Sig.toString))
      = some "(is)ay" := by
  native_decide

end Svc.Dbus
