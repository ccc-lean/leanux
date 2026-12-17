import Srv.Http
import Net.Socket
import Net.Epoll
import Std.Data.HashMap

/-! # Srv.H2 — HTTP/2 子集（leanux v0.6，h2c prior-knowledge 明文）
    純 Lean frame 層 + HPACK（靜態/動態表、Huffman 解碼）+ stream 多工，
    請求組裝成 `Srv.Request` 交 handler（與 HTTP/1.1 同型別）。
    傳輸：Net.Epoll LT 多連線、handler 同步執行、send 阻塞式。
    v0.9：Conn 送出抽象化為 sendFn，h2c 用 socket sendAll、
    HTTP/2 over TLS（Srv.Tls.serveH2Tls，ALPN h2）用 SSL_write 佇列。
    限制見 srv/README-h2.md（無 server push/優先級）。 -/
namespace Srv
namespace H2

/-- client connection preface（RFC 7540 §3.5）。 -/
def clientPreface : ByteArray := "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n".toUTF8

-- frame type
def frameData : Nat := 0x0
def frameHeaders : Nat := 0x1
def framePriority : Nat := 0x2
def frameRstStream : Nat := 0x3
def frameSettings : Nat := 0x4
def framePushPromise : Nat := 0x5
def framePing : Nat := 0x6
def frameGoaway : Nat := 0x7
def frameWindowUpdate : Nat := 0x8
def frameContinuation : Nat := 0x9

-- flags
def flagEndStream : Nat := 0x1
def flagEndHeaders : Nat := 0x4
def flagPadded : Nat := 0x8
def flagPriority : Nat := 0x20
def flagAck : Nat := 0x1

/-- 一個 HTTP/2 frame（payload 不含 9-byte header）。 -/
structure Frame where
  typ : Nat
  flags : Nat
  streamId : Nat
  payload : ByteArray
deriving Inhabited

def Frame.hasFlag (f : Frame) (flag : Nat) : Bool := f.flags &&& flag != 0

/-- 產生 frame（9-byte header + payload）。 -/
def renderFrame (f : Frame) : ByteArray := Id.run do
  let len := f.payload.size
  let mut out := ByteArray.empty
  out := out.push ((len >>> 16) &&& 0xff).toUInt8
  out := out.push ((len >>> 8) &&& 0xff).toUInt8
  out := out.push (len &&& 0xff).toUInt8
  out := out.push f.typ.toUInt8
  out := out.push f.flags.toUInt8
  let sid := f.streamId &&& 0x7fffffff
  out := out.push ((sid >>> 24) &&& 0xff).toUInt8
  out := out.push ((sid >>> 16) &&& 0xff).toUInt8
  out := out.push ((sid >>> 8) &&& 0xff).toUInt8
  out := out.push (sid &&& 0xff).toUInt8
  return out ++ f.payload

/-- 增量解析 frame：none = 資料不足；some (frame, 消耗 bytes)。 -/
def parseFrame (buf : ByteArray) : Option (Frame × Nat) :=
  if buf.size < 9 then none
  else
    let len := (buf.get! 0).toNat * 65536 + (buf.get! 1).toNat * 256 + (buf.get! 2).toNat
    if buf.size < 9 + len then none
    else
      let sid := ((buf.get! 5).toNat &&& 0x7f) * 16777216 + (buf.get! 6).toNat * 65536
        + (buf.get! 7).toNat * 256 + (buf.get! 8).toNat
      some (⟨(buf.get! 3).toNat, (buf.get! 4).toNat, sid, buf.extract 9 (9 + len)⟩, 9 + len)

/-- render 後 parse 往返（樣本）。 -/
theorem parseFrame_renderFrame_sample :
    (parseFrame (renderFrame ⟨framePing, flagAck, 0, "12345678".toUTF8⟩)).map
      (fun (f, n) => (f.typ, f.flags, f.streamId, f.payload.size, n))
      = some (framePing, flagAck, 0, 8, 17) := by native_decide

/-! ## HPACK（RFC 7541） -/

/-- HPACK 靜態表（61 項，index 1 起）。 -/
def staticTable : Array (String × String) := #[
  (":authority", ""), (":method", "GET"), (":method", "POST"), (":path", "/"),
  (":path", "/index.html"), (":scheme", "http"), (":scheme", "https"),
  (":status", "200"), (":status", "204"), (":status", "206"), (":status", "304"),
  (":status", "400"), (":status", "404"), (":status", "500"),
  ("accept-charset", ""), ("accept-encoding", "gzip, deflate"), ("accept-language", ""),
  ("accept-ranges", ""), ("accept", ""), ("access-control-allow-origin", ""),
  ("age", ""), ("allow", ""), ("authorization", ""), ("cache-control", ""),
  ("content-disposition", ""), ("content-encoding", ""), ("content-language", ""),
  ("content-length", ""), ("content-location", ""), ("content-range", ""),
  ("content-type", ""), ("cookie", ""), ("date", ""), ("etag", ""),
  ("expect", ""), ("expires", ""), ("from", ""), ("host", ""), ("if-match", ""),
  ("if-modified-since", ""), ("if-none-match", ""), ("if-range", ""),
  ("if-unmodified-since", ""), ("last-modified", ""), ("link", ""), ("location", ""),
  ("max-forwards", ""), ("proxy-authenticate", ""), ("proxy-authorization", ""),
  ("range", ""), ("referer", ""), ("refresh", ""), ("retry-after", ""),
  ("server", ""), ("set-cookie", ""), ("strict-transport-security", ""),
  ("transfer-encoding", ""), ("user-agent", ""), ("vary", ""), ("via", ""),
  ("www-authenticate", "")]

theorem staticTable_size : staticTable.size = 61 := rfl

/-- HPACK 解碼器狀態：動態表（新進在前）+ 目前大小 + 上限。 -/
structure Decoder where
  dyn : Array (String × String) := #[]
  dynSize : Nat := 0
  maxSize : Nat := 4096

def entrySize (name value : String) : Nat := name.length + value.length + 32

/-- 查 index（1 起）：靜態表或動態表。 -/
def Decoder.lookup (d : Decoder) (idx : Nat) : Option (String × String) :=
  if idx == 0 then none
  else if idx <= 61 then staticTable[idx - 1]?
  else d.dyn[idx - 62]?

/-- 插入動態表（逐出超額舊項）。 -/
def Decoder.insert (d : Decoder) (name value : String) : Decoder := Id.run do
  let sz := entrySize name value
  if sz > d.maxSize then return { d with dyn := #[], dynSize := 0 }
  let mut dyn := #[(name, value)] ++ d.dyn
  let mut total := d.dynSize + sz
  while total > d.maxSize && dyn.size > 1 do
    let (n, v) := dyn[dyn.size - 1]!
    total := total - entrySize n v
    dyn := dyn.pop
  return { d with dyn, dynSize := total }

/-- 設定動態表上限（dynamic table size update）。 -/
def Decoder.setMaxSize (d : Decoder) (maxSize : Nat) : Decoder := Id.run do
  let mut dyn := d.dyn
  let mut total := d.dynSize
  while total > maxSize && dyn.size > 0 do
    let (n, v) := dyn[dyn.size - 1]!
    total := total - entrySize n v
    dyn := dyn.pop
  return { dyn, dynSize := total, maxSize }

/-- prefix 整數解碼：buf[pos] 低 prefixBits 為首段。
    回 (值, 下一位置)。 -/
def decodeInt (buf : ByteArray) (pos prefixBits : Nat) : Except String (Nat × Nat) := do
  if pos >= buf.size then throw "HPACK int: 資料不足"
  let mask := (1 <<< prefixBits) - 1
  let first := (buf.get! pos).toNat &&& mask
  if first < mask then return (first, pos + 1)
  let mut value := mask
  let mut shift := 0
  let mut p := pos + 1
  let mut done := false
  while !done do
    if p >= buf.size then throw "HPACK int: 資料不足"
    if shift > 56 then throw "HPACK int: 過長"
    let b := (buf.get! p).toNat
    value := value + (b &&& 0x7f) <<< shift
    shift := shift + 7
    p := p + 1
    if b &&& 0x80 == 0 then done := true
  return (value, p)

/-- prefix 整數編碼：首 byte 高位 pattern 由呼叫者 OR 入。 -/
def encodeInt (prefixBits value : Nat) : ByteArray := Id.run do
  let mask := (1 <<< prefixBits) - 1
  if value < mask then return ByteArray.empty.push value.toUInt8
  let mut out := ByteArray.empty.push mask.toUInt8
  let mut rest := value - mask
  while rest >= 128 do
    out := out.push ((rest % 128) + 128).toUInt8
    rest := rest / 128
  out := out.push rest.toUInt8
  return out

theorem decodeInt_encodeInt_sample :
    (decodeInt (encodeInt 5 1337) 0 5).toOption = some (1337, 3) := by native_decide

def huffmanCodes : Array Nat := #[
  8184, 8388568, 268435426, 268435427, 268435428, 268435429, 268435430, 268435431, 268435432, 16777194, 1073741820, 268435433,
  268435434, 1073741821, 268435435, 268435436, 268435437, 268435438, 268435439, 268435440, 268435441, 268435442, 1073741822, 268435443,
  268435444, 268435445, 268435446, 268435447, 268435448, 268435449, 268435450, 268435451, 20, 1016, 1017, 4090,
  8185, 21, 248, 2042, 1018, 1019, 249, 2043, 250, 22, 23, 24,
  0, 1, 2, 25, 26, 27, 28, 29, 30, 31, 92, 251,
  32764, 32, 4091, 1020, 8186, 33, 93, 94, 95, 96, 97, 98,
  99, 100, 101, 102, 103, 104, 105, 106, 107, 108, 109, 110,
  111, 112, 113, 114, 252, 115, 253, 8187, 524272, 8188, 16380, 34,
  32765, 3, 35, 4, 36, 5, 37, 38, 39, 6, 116, 117,
  40, 41, 42, 7, 43, 118, 44, 8, 9, 45, 119, 120,
  121, 122, 123, 32766, 2044, 16381, 8189, 268435452, 1048550, 4194258, 1048551, 1048552,
  4194259, 4194260, 4194261, 8388569, 4194262, 8388570, 8388571, 8388572, 8388573, 8388574, 16777195, 8388575,
  16777196, 16777197, 4194263, 8388576, 16777198, 8388577, 8388578, 8388579, 8388580, 2097116, 4194264, 8388581,
  4194265, 8388582, 8388583, 16777199, 4194266, 2097117, 1048553, 4194267, 4194268, 8388584, 8388585, 2097118,
  8388586, 4194269, 4194270, 16777200, 2097119, 4194271, 8388587, 8388588, 2097120, 2097121, 4194272, 2097122,
  8388589, 4194273, 8388590, 8388591, 1048554, 4194274, 4194275, 4194276, 8388592, 4194277, 4194278, 8388593,
  67108832, 67108833, 1048555, 524273, 4194279, 8388594, 4194280, 33554412, 67108834, 67108835, 67108836, 134217694,
  134217695, 67108837, 16777201, 33554413, 524274, 2097123, 67108838, 134217696, 134217697, 67108839, 134217698, 16777202,
  2097124, 2097125, 67108840, 67108841, 268435453, 134217699, 134217700, 134217701, 1048556, 16777203, 1048557, 2097126,
  4194281, 2097127, 2097128, 8388595, 4194282, 4194283, 33554414, 33554415, 16777204, 16777205, 67108842, 8388596,
  67108843, 134217702, 67108844, 67108845, 134217703, 134217704, 134217705, 134217706, 134217707, 268435454, 134217708, 134217709,
  134217710, 134217711, 134217712, 67108846, 1073741823]
def huffmanCodeLengths : Array Nat := #[
  13, 23, 28, 28, 28, 28, 28, 28, 28, 24, 30, 28, 28, 30, 28, 28, 28, 28, 28, 28, 28, 28, 30, 28,
  28, 28, 28, 28, 28, 28, 28, 28, 6, 10, 10, 12, 13, 6, 8, 11, 10, 10, 8, 11, 8, 6, 6, 6,
  5, 5, 5, 6, 6, 6, 6, 6, 6, 6, 7, 8, 15, 6, 12, 10, 13, 6, 7, 7, 7, 7, 7, 7,
  7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 8, 7, 8, 13, 19, 13, 14, 6,
  15, 5, 6, 5, 6, 5, 6, 6, 6, 5, 7, 7, 6, 6, 6, 5, 6, 7, 6, 5, 5, 6, 7, 7,
  7, 7, 7, 15, 11, 14, 13, 28, 20, 22, 20, 20, 22, 22, 22, 23, 22, 23, 23, 23, 23, 23, 24, 23,
  24, 24, 22, 23, 24, 23, 23, 23, 23, 21, 22, 23, 22, 23, 23, 24, 22, 21, 20, 22, 22, 23, 23, 21,
  23, 22, 22, 24, 21, 22, 23, 23, 21, 21, 22, 21, 23, 22, 23, 23, 20, 22, 22, 22, 23, 22, 22, 23,
  26, 26, 20, 19, 22, 23, 22, 25, 26, 26, 26, 27, 27, 26, 24, 25, 19, 21, 26, 27, 27, 26, 27, 24,
  21, 21, 26, 26, 28, 27, 27, 27, 20, 24, 20, 21, 22, 21, 21, 23, 22, 22, 25, 25, 24, 24, 26, 23,
  26, 27, 26, 26, 27, 27, 27, 27, 27, 28, 27, 27, 27, 27, 27, 26, 30]

/-- Huffman 解碼查找表：(codeLength <<< 32 ||| code) → symbol。 -/
def huffmanLookup : Std.HashMap Nat Nat := Id.run do
  let mut m : Std.HashMap Nat Nat := {}
  for i in [0:257] do
    m := m.insert ((huffmanCodeLengths[i]! <<< 32) ||| huffmanCodes[i]!) i
  return m

/-- Huffman 解碼（RFC 7541 附錄 B）。padding 必須全 1 且 < 8 bits；
    EOS（256）出現即錯誤。 -/
def huffmanDecode (data : ByteArray) : Except String ByteArray := Id.run do
  let mut out := ByteArray.empty
  let mut code : Nat := 0
  let mut codeLen : Nat := 0
  for byte in data do
    for shift in [7, 6, 5, 4, 3, 2, 1, 0] do
      let bit := (byte.toNat >>> shift) &&& 1
      code := (code <<< 1) ||| bit
      codeLen := codeLen + 1
      if codeLen > 30 then return .error "HPACK Huffman: code 過長"
      match huffmanLookup[(codeLen <<< 32) ||| code]? with
      | some sym =>
        if sym == 256 then return .error "HPACK Huffman: EOS"
        out := out.push sym.toUInt8
        code := 0
        codeLen := 0
      | none => pure ()
  -- padding：剩餘 bits 須 < 8 且全為 1（即 code == 2^codeLen - 1）
  if codeLen >= 8 then return .error "HPACK Huffman: padding 過長"
  if code != (1 <<< codeLen) - 1 then return .error "HPACK Huffman: padding 非全 1"
  return .ok out

/-- HPACK 字串解碼：首 bit Huffman 旗標 + 7-bit prefix 長度 + bytes。 -/
def decodeString (buf : ByteArray) (pos : Nat) : Except String (String × Nat) := do
  if pos >= buf.size then throw "HPACK string: 資料不足"
  let huff := (buf.get! pos).toNat &&& 0x80 != 0
  let (len, p) ← decodeInt buf pos 7
  if p + len > buf.size then throw "HPACK string: 長度超出"
  let raw := buf.extract p (p + len)
  let bytes ← if huff then huffmanDecode raw else .ok raw
  match String.fromUTF8? bytes with
  | some s => return (s, p + len)
  | none => throw "HPACK string: 非 UTF-8"

/-- HPACK header block 解碼：indexed / literal（incremental、without、never）/
    dynamic table size update。回欄位列表 + 新解碼器狀態。 -/
def decodeHeaderBlock (d0 : Decoder) (buf : ByteArray) :
    Except String (List (String × String) × Decoder) := do
  let mut d := d0
  let mut fields : List (String × String) := []
  let mut pos := 0
  -- header list 上限（防 HPACK bomb：少量 indexed 欄位展開成巨大清單）
  let mut listSize : Nat := 0
  while pos < buf.size do
    if fields.length >= 256 || listSize > 65536 then
      throw "HPACK: header list 過大"
    let b := (buf.get! pos).toNat
    if b &&& 0x80 != 0 then
      -- indexed
      let (idx, p) ← decodeInt buf pos 7
      pos := p
      match d.lookup idx with
      | some kv =>
        listSize := listSize + entrySize kv.1 kv.2
        fields := fields ++ [kv]
      | none => throw s!"HPACK indexed: index {idx} 不存在"
    else if b &&& 0xc0 == 0x40 then
      -- literal with incremental indexing
      let (idx, p) ← decodeInt buf pos 6
      pos := p
      let name ← if idx == 0 then do
          let (n, p2) ← decodeString buf pos; pos := p2; pure n
        else match d.lookup idx with
          | some (n, _) => pure n
          | none => throw s!"HPACK literal: name index {idx} 不存在"
      let (value, p3) ← decodeString buf pos
      pos := p3
      listSize := listSize + entrySize name value
      fields := fields ++ [(name, value)]
      d := d.insert name value
    else if b &&& 0xe0 == 0x20 then
      -- dynamic table size update
      let (newMax, p) ← decodeInt buf pos 5
      pos := p
      if newMax > 4096 then throw "HPACK: dynamic table size 超過 SETTINGS 上限"
      d := d.setMaxSize newMax
    else
      -- literal without / never indexed（0000 / 0001 prefix）
      let (idx, p) ← decodeInt buf pos 4
      pos := p
      let name ← if idx == 0 then do
          let (n, p2) ← decodeString buf pos; pos := p2; pure n
        else match d.lookup idx with
          | some (n, _) => pure n
          | none => throw s!"HPACK literal: name index {idx} 不存在"
      let (value, p3) ← decodeString buf pos
      pos := p3
      listSize := listSize + entrySize name value
      fields := fields ++ [(name, value)]
  if fields.length > 256 || listSize > 65536 then
    throw "HPACK: header list 過大"
  return (fields, d)

/-- HPACK 字串編碼（不 Huffman）。 -/
def encodeString (s : String) : ByteArray :=
  encodeInt 7 s.toUTF8.size ++ s.toUTF8

/-- 回應 header block 編碼：literal without indexing；
    :status 常見值用 indexed，其餘 name 對到靜態表用 name index。 -/
def encodeHeaderBlock (fields : List (String × String)) : ByteArray := Id.run do
  let mut out := ByteArray.empty
  for (name, value) in fields do
    let statusIdx : Option Nat := match name, value with
      | ":status", "200" => some 8 | ":status", "204" => some 9
      | ":status", "206" => some 10 | ":status", "304" => some 11
      | ":status", "400" => some 12 | ":status", "404" => some 13
      | ":status", "500" => some 14 | _, _ => none
    match statusIdx with
    | some idx => out := out.push (0x80 ||| idx).toUInt8
    | none =>
      -- 找靜態表 name index
      let mut nameIdx := 0
      for i in [0:61] do
        if nameIdx == 0 && staticTable[i]!.1 == name then nameIdx := i + 1
      out := out ++ encodeInt 4 nameIdx
      if nameIdx == 0 then out := out ++ encodeString name
      out := out ++ encodeString value
  return out

/-! ## 連線處理（epoll LT、handler 同步） -/

/-- 單一 stream 狀態。sendWindow 可為負（SETTINGS 調降時）。 -/
structure StreamState where
  fields : List (String × String) := []
  body : ByteArray := ByteArray.empty
  headersDone : Bool := false
  pending : ByteArray := ByteArray.empty  -- 待送 DATA（受 flow control 限制）
  sendWindow : Int := 65535
  responded : Bool := false

/-- 單一連線狀態。sendFn 為傳輸層送出抽象：h2c 直接 socket sendAll，
    TLS 版把 frame 排入 SSL_write 輸出佇列（見 Srv.Tls）。 -/
structure Conn where
  sendFn : ByteArray → IO Unit
  buf : ByteArray := ByteArray.empty
  prefaceDone : Bool := false
  decoder : Decoder := {}
  streams : Std.HashMap Nat StreamState := {}
  connSendWindow : Int := 65535
  peerInitialWindow : Int := 65535
  peerMaxFrame : Nat := 16384
  headerFrag : Option (Nat × ByteArray × Bool) := none  -- streamId, fragment, endStream
  goaway : Bool := false

def settingsFrame (pairs : List (Nat × Nat)) : Frame :=
  ⟨frameSettings, 0, 0, pairs.foldl (fun acc (id, v) =>
    acc ++ ByteArray.mk #[(id >>> 8).toUInt8, id.toUInt8,
      (v >>> 24).toUInt8, (v >>> 16).toUInt8, (v >>> 8).toUInt8, v.toUInt8])
    ByteArray.empty⟩

def windowUpdateFrame (streamId increment : Nat) : Frame :=
  ⟨frameWindowUpdate, 0, streamId, ByteArray.mk #[
    (increment >>> 24).toUInt8, (increment >>> 16).toUInt8,
    (increment >>> 8).toUInt8, increment.toUInt8]⟩

def goawayFrame (lastStreamId errorCode : Nat) : Frame :=
  ⟨frameGoaway, 0, 0, ByteArray.mk #[
    (lastStreamId >>> 24).toUInt8, (lastStreamId >>> 16).toUInt8,
    (lastStreamId >>> 8).toUInt8, lastStreamId.toUInt8,
    (errorCode >>> 24).toUInt8, (errorCode >>> 16).toUInt8,
    (errorCode >>> 8).toUInt8, errorCode.toUInt8]⟩

/-- 由 HPACK 欄位組裝 Srv.Request。 -/
def fieldsToRequest (fields : List (String × String)) (body : ByteArray) : Request :=
  let get (n : String) := (fields.find? (fun kv => kv.1 == n)).map (·.2) |>.getD ""
  let headers := fields.filterMap (fun (k, v) =>
    if k.startsWith ":" then
      if k == ":authority" then some ("host", v) else none
    else some (k, v))
  { method := get ":method", target := get ":path", version := "HTTP/2", headers, body }

/-- 回應 header 欄位：:status + 原 headers（濾掉 connection-specific）+ content-length。 -/
def responseFields (resp : Response) (bodyLen : Nat) : List (String × String) :=
  let banned := ["connection", "keep-alive", "transfer-encoding", "upgrade", "content-length"]
  (":status", toString resp.status) ::
    (resp.headers.filter (fun kv => !banned.contains kv.1.toLower)).map
      (fun kv => (kv.1.toLower, kv.2)) ++
    [("content-length", toString (resp.contentLength.getD bodyLen)),
     ("server", "leanux-srv")]

/-- 送出 pending DATA（受 conn/stream window 與 peer max frame 限制）。
    回更新後連線。 -/
def flushPending (conn : Conn) (streamId : Nat) : IO Conn := do
  let mut c := conn
  let mut progress := true
  while progress do
    progress := false
    match c.streams[streamId]? with
    | none => pure ()
    | some st =>
      if st.pending.isEmpty && st.responded then
        -- 全部送完：補 END_STREAM 空 DATA（若尚未送）
        pure ()
      else if !st.pending.isEmpty then
        let allowed := min c.connSendWindow st.sendWindow
        if allowed > 0 then
          let chunkLen := min (min st.pending.size allowed.toNat) c.peerMaxFrame
          let chunk := st.pending.extract 0 chunkLen
          let rest := st.pending.extract chunkLen st.pending.size
          let flags := if rest.isEmpty then flagEndStream else 0
          c.sendFn (renderFrame ⟨frameData, flags, streamId, chunk⟩)
          c := { c with connSendWindow := c.connSendWindow - chunkLen }
          let st2 := { st with pending := rest, sendWindow := st.sendWindow - chunkLen }
          c := { c with streams := c.streams.insert streamId st2 }
          progress := !rest.isEmpty
  return c

/-- 對 stream 執行 handler 並送 HEADERS + DATA（受 flow control）。 -/
def dispatch (conn : Conn) (streamId : Nat)
    (handler : Request → IO Response) : IO Conn := do
  match conn.streams[streamId]? with
  | none => return conn
  | some st =>
    let req := fieldsToRequest st.fields st.body
    let resp ← try handler req
      catch e => pure (Response.text 500 s!"500 Internal Server Error: {e}\n")
    let bodyBytes ← match resp.body with
      | .bytes data => pure data
      | .file path offset count =>
        -- h2 無 sendfile 路徑：讀檔送出（誠實標示）
        try
          let data ← IO.FS.readBinFile path
          pure (data.extract offset (min data.size (offset + count)))
        catch _ => pure ByteArray.empty
    let headBlock := encodeHeaderBlock (responseFields resp bodyBytes.size)
    let headFlags := flagEndHeaders ||| (if bodyBytes.isEmpty then flagEndStream else 0)
    conn.sendFn
      (renderFrame ⟨frameHeaders, headFlags, streamId, headBlock⟩)
    let st2 := { st with pending := bodyBytes, responded := true }
    let c := { conn with streams := conn.streams.insert streamId st2 }
    if bodyBytes.isEmpty then return c
    flushPending c streamId

/-- 處理一個 frame，回 (連線, 是否關閉)。 -/
def handleFrame (conn : Conn) (f : Frame) (handler : Request → IO Response) :
    IO (Conn × Bool) := do
  let mut c := conn
  if f.typ == frameSettings then
    if f.hasFlag flagAck then return (c, false)
    if f.payload.size % 6 != 0 then
      c.sendFn (renderFrame (goawayFrame 0 1))
      return (c, true)
    let mut i := 0
    while i + 6 <= f.payload.size do
      let id := (f.payload.get! i).toNat * 256 + (f.payload.get! (i + 1)).toNat
      let v := (f.payload.get! (i + 2)).toNat * 16777216
        + (f.payload.get! (i + 3)).toNat * 65536
        + (f.payload.get! (i + 4)).toNat * 256 + (f.payload.get! (i + 5)).toNat
      if id == 0x4 then  -- INITIAL_WINDOW_SIZE
        let delta : Int := v - c.peerInitialWindow
        c := { c with peerInitialWindow := v }
        let mut streams := c.streams
        for (sid, st) in streams.toList do
          streams := streams.insert sid { st with sendWindow := st.sendWindow + delta }
        c := { c with streams }
      else if id == 0x5 then  -- MAX_FRAME_SIZE
        if v >= 16384 && v <= 16777215 then c := { c with peerMaxFrame := v }
      i := i + 6
    c.sendFn (renderFrame ⟨frameSettings, flagAck, 0, ByteArray.empty⟩)
    -- 視窗放大後嘗試送 pending
    for (sid, _) in c.streams.toList do
      c ← flushPending c sid
    return (c, false)
  else if f.typ == framePing then
    if !f.hasFlag flagAck then
      c.sendFn (renderFrame ⟨framePing, flagAck, 0, f.payload⟩)
    return (c, false)
  else if f.typ == frameGoaway then
    return (c, true)
  else if f.typ == frameWindowUpdate then
    if f.payload.size == 4 then
      let inc := ((f.payload.get! 0).toNat &&& 0x7f) * 16777216
        + (f.payload.get! 1).toNat * 65536 + (f.payload.get! 2).toNat * 256
        + (f.payload.get! 3).toNat
      if f.streamId == 0 then
        c := { c with connSendWindow := c.connSendWindow + inc }
        for (sid, _) in c.streams.toList do
          c ← flushPending c sid
      else
        match c.streams[f.streamId]? with
        | some st =>
          let st2 := { st with sendWindow := st.sendWindow + inc }
          c := { c with streams := c.streams.insert f.streamId st2 }
          c ← flushPending c f.streamId
        | none => pure ()
    return (c, false)
  else if f.typ == frameRstStream then
    return ({ c with streams := c.streams.erase f.streamId }, false)
  else if f.typ == framePriority then
    return (c, false)  -- 優先級忽略（標示）
  else if f.typ == frameHeaders || f.typ == frameContinuation then
    -- 取出 header block fragment（處理 padding / priority 欄位）
    let (frag, endStream) ←
      if f.typ == frameContinuation then pure (f.payload, false)
      else
        let mut payload := f.payload
        let mut padLen := 0
        if f.hasFlag flagPadded then
          if payload.isEmpty then return (c, true)
          padLen := (payload.get! 0).toNat
          payload := payload.extract 1 payload.size
        if f.hasFlag flagPriority then
          if payload.size < 5 then return (c, true)
          payload := payload.extract 5 payload.size
        if padLen > payload.size then return (c, true)
        pure (payload.extract 0 (payload.size - padLen), f.hasFlag flagEndStream)
    let (streamId, fullFrag, fragEndStream) ←
      match c.headerFrag, f.typ with
      | some (sid, acc, es), _ =>
        if f.typ != frameContinuation || sid != f.streamId then
          c.sendFn (renderFrame (goawayFrame sid 1))
          return (c, true)
        pure (sid, acc ++ frag, es)
      | none, _ =>
        if f.typ == frameContinuation then return (c, true)
        pure (f.streamId, frag, endStream)
    if !f.hasFlag flagEndHeaders then
      if fullFrag.size > 65536 then
        c.sendFn (renderFrame (goawayFrame streamId 9))
        return (c, true)
      return ({ c with headerFrag := some (streamId, fullFrag, fragEndStream) }, false)
    c := { c with headerFrag := none }
    match decodeHeaderBlock c.decoder fullFrag with
    | .error msg =>
      IO.eprintln s!"h2 HPACK error: {msg}"
      c.sendFn (renderFrame (goawayFrame streamId 9))
      return (c, true)
    | .ok (fields, decoder) =>
      c := { c with decoder }
      -- 強制 MAX_CONCURRENT_STREAMS=100（先前只宣告未強制）
      if c.streams[streamId]?.isNone && c.streams.size >= 100 then
        c.sendFn (renderFrame ⟨frameRstStream, 0, streamId,
          ByteArray.mk #[0, 0, 0, 7]⟩)  -- REFUSED_STREAM
        return (c, false)
      let st := c.streams[streamId]?.getD { sendWindow := c.peerInitialWindow }
      if st.headersDone then
        -- trailers：忽略欄位，END_STREAM 觸發 dispatch
        c := { c with streams := c.streams.insert streamId st }
        if fragEndStream then c ← dispatch c streamId handler
        return (c, false)
      let st := { st with fields, headersDone := true }
      c := { c with streams := c.streams.insert streamId st }
      if fragEndStream then c ← dispatch c streamId handler
      return (c, false)
  else if f.typ == frameData then
    let mut payload := f.payload
    if f.hasFlag flagPadded then
      if payload.isEmpty then return (c, true)
      let padLen := (payload.get! 0).toNat
      if padLen + 1 > payload.size then return (c, true)
      payload := payload.extract 1 (payload.size - padLen)
    match c.streams[f.streamId]? with
    | none => return (c, false)
    | some st =>
      if st.body.size + payload.size > 16777216 then
        c.sendFn (renderFrame (goawayFrame f.streamId 9))
        return (c, true)
      let st2 := { st with body := st.body ++ payload }
      c := { c with streams := c.streams.insert f.streamId st2 }
      -- 立即補充接收視窗（conn + stream）
      if f.payload.size > 0 then
        c.sendFn (renderFrame (windowUpdateFrame 0 f.payload.size))
        c.sendFn
          (renderFrame (windowUpdateFrame f.streamId f.payload.size))
      if f.hasFlag flagEndStream then c ← dispatch c f.streamId handler
      return (c, false)
  else
    -- 未知 frame type：忽略（RFC 7540 §4.1）；PUSH_PROMISE 視為錯誤
    if f.typ == framePushPromise then
      c.sendFn (renderFrame (goawayFrame f.streamId 1))
      return (c, true)
    return (c, false)

/-- 處理連線新到資料：preface 驗證 + 逐 frame 處理。回 (連線, 是否關閉)。 -/
def processBuffer (conn : Conn) (handler : Request → IO Response) :
    IO (Conn × Bool) := do
  let mut c := conn
  if !c.prefaceDone then
    if c.buf.size < clientPreface.size then return (c, false)
    if c.buf.extract 0 clientPreface.size != clientPreface then
      c.sendFn (renderFrame (goawayFrame 0 1))
      return (c, true)
    c := { c with buf := c.buf.extract clientPreface.size c.buf.size, prefaceDone := true }
    -- 送 server SETTINGS + 連線視窗擴大
    c.sendFn (renderFrame (settingsFrame
      [(0x3, 100), (0x4, 1048576), (0x5, 16384)]))
    c.sendFn (renderFrame (windowUpdateFrame 0 1048576))
  let mut close := false
  let mut parsing := true
  while parsing && !close do
    -- 宣告的 frame 長度超過我方 SETTINGS MAX_FRAME_SIZE(16384) 直接關閉，
    -- 不等資料到齊（防宣告 16MB 後慢速灌入撐爆緩衝）
    if c.buf.size >= 3 then
      let declared := (c.buf.get! 0).toNat * 65536 + (c.buf.get! 1).toNat * 256
        + (c.buf.get! 2).toNat
      if declared > 16384 then
        c.sendFn (renderFrame (goawayFrame 0 6))  -- FRAME_SIZE_ERROR
        return (c, true)
    match parseFrame c.buf with
    | none => parsing := false
    | some (f, consumed) =>
      c := { c with buf := c.buf.extract consumed c.buf.size }
      let (c2, cl) ← handleFrame c f handler
      c := c2
      close := cl
  return (c, close)

end H2

/-- h2c server：epoll LT 多連線、單執行緒、handler 同步執行。
    maxConns > 0 時接受該數連線後結束（測試用）；回實際 port。 -/
def serveH2c (port : Nat) (handler : Request → IO Response)
    (host : String := "127.0.0.1") (maxConns : Nat := 0) : IO Nat := do
  let listener ← Net.TcpListener.bind host port
  let actualPort ← listener.localPort
  listener.setNonblock
  let ep ← Net.Epoll.create
  ep.add listener.fd Net.EPOLLIN
  let connsRef ← IO.mkRef ({} : Std.HashMap Int32 (Net.Stream × H2.Conn))
  let mut accepted : Nat := 0
  let mut running := true
  while running do
    let evs ← ep.wait 1000
    for ev in evs do
      if ev.fd == listener.fd then
        try
          let s ← listener.accept
          -- 連線 socket 保持阻塞：epoll LT 通知後 recv 立即回可用資料，
          -- sendAll 阻塞送完（非阻塞 send 遇 EAGAIN 會丟例外）。
          -- 代價：慢 client 送出時卡住事件迴圈（README 標示）。
          let _ ← s.setNodelay
          ep.add s.fd Net.EPOLLIN
          connsRef.modify (·.insert s.fd (s, { sendFn := fun d => do let _ ← s.sendAll d }))
          accepted := accepted + 1
        catch _ => pure ()
      else
        let conns ← connsRef.get
        match conns[ev.fd]? with
        | none => pure ()
        | some (stream, conn) =>
          let mut close := ev.error
          if !close then
            try
              let data ← stream.recv 65536
              if data.isEmpty then
                -- LT 模式空讀可能是 EAGAIN；以 error 旗標與連續空讀判斷簡化：
                -- recv 回空且事件含 RDHUP/HUP 才關（ev.error 已含 HUP）
                if ev.events &&& Net.EPOLLRDHUP != 0 then close := true
                else connsRef.modify (·.insert ev.fd (stream, conn))
              else
                let (c2, cl) ← H2.processBuffer { conn with buf := conn.buf ++ data } handler
                connsRef.modify (·.insert ev.fd (stream, c2))
                close := cl
            catch _ => close := true
          if close then
            try ep.remove ev.fd catch _ => pure ()
            try stream.close catch _ => pure ()
            connsRef.modify (·.erase ev.fd)
    if maxConns > 0 && accepted >= maxConns then
      let conns ← connsRef.get
      if conns.isEmpty then running := false
  listener.close
  ep.close
  return actualPort

end Srv
