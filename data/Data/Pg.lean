import Net.Socket
import Tools.Hash
import Web.Crypto

/-! # Data.Pg — PostgreSQL client（leanux v1.7，純 Lean wire protocol）

不依賴 libpq：訊息框架（1 byte 型別 + int32 長度 + body，big-endian）
直接以 `Net.Socket` 實作。Auth 支援 trust / cleartext / MD5 /
SCRAM-SHA-256（PBKDF2-HMAC-SHA256 純 Lean，複用 Tools.Hash 與
Web.Crypto 的 HMAC）。查詢支援 simple query 與 extended query
（Parse/Bind/Describe/Execute/Sync，參數一律 text 格式 bind，
不拼接 SQL，天然防注入），prepared statement、交易、COPY 子集。

API 形狀比照 `Data.Sqlite`：

```lean
import Data.Pg
open Data

def main : IO Unit :=
  Pg.withConn { user := "postgres", database := "postgres",
                password := "secret" } fun conn => do
    conn.exec "CREATE TABLE IF NOT EXISTS todo (id serial PRIMARY KEY, title text)"
    let _ ← conn.execute "INSERT INTO todo (title) VALUES ($1)" #[.text "買牛奶"]
    let rows ← conn.query "SELECT id, title FROM todo WHERE id > $1" #[.int 0]
    for row in rows do
      IO.println s!"{row.int! 0} {row.text! 1}"
```

值一律 text 格式傳輸，依欄位型別 OID 解碼（int/float/bool/text/
timestamp/bytea 子集，其餘型別以 text 呈現）。錯誤擲 `IO.userError`，
訊息含 SQLSTATE 與 server 訊息。 -/

namespace Data.Pg

/-! ## 值與列（比照 Sqlite.Value，多 bool/timestamp） -/

/-- PostgreSQL 值（bind 參數與 column 結果共用）。 -/
inductive Value where
  | null
  | int (v : Int64)
  | real (v : Float)
  | text (v : String)
  | bool (v : Bool)
  | timestamp (v : String)
  | blob (v : ByteArray)
deriving Inhabited

namespace Value

instance : Repr Value where
  reprPrec v _ := match v with
    | .null => "Value.null"
    | .int x => s!"Value.int {x}"
    | .real x => s!"Value.real {x}"
    | .text x => s!"Value.text {repr x}"
    | .bool x => s!"Value.bool {x}"
    | .timestamp x => s!"Value.timestamp {repr x}"
    | .blob x => s!"Value.blob <{x.size} bytes>"

def typeName : Value → String
  | .null => "NULL" | .int _ => "INTEGER" | .real _ => "REAL"
  | .text _ => "TEXT" | .bool _ => "BOOLEAN" | .timestamp _ => "TIMESTAMP"
  | .blob _ => "BYTEA"

def beq : Value → Value → Bool
  | .null, .null => true
  | .int a, .int b => a == b
  | .real a, .real b => a == b
  | .text a, .text b => a == b
  | .bool a, .bool b => a == b
  | .timestamp a, .timestamp b => a == b
  | .blob a, .blob b => a.data == b.data
  | _, _ => false

instance : BEq Value := ⟨beq⟩

/-- 顯示用（除錯/日誌；不是 SQL 字面量，勿拼回 SQL）。 -/
def toDisplay : Value → String
  | .null => "NULL"
  | .int v => toString v
  | .real v => toString v
  | .text v => v
  | .bool v => if v then "t" else "f"
  | .timestamp v => v
  | .blob v => s!"<bytea {v.size} bytes>"

instance : ToString Value := ⟨toDisplay⟩

def asInt? : Value → Option Int64
  | .int v => some v | _ => none

def asReal? : Value → Option Float
  | .real v => some v
  | .int v => some v.toFloat
  | _ => none

def asText? : Value → Option String
  | .text v => some v
  | .timestamp v => some v
  | _ => none

def asBool? : Value → Option Bool
  | .bool v => some v | _ => none

def asBlob? : Value → Option ByteArray
  | .blob v => some v | _ => none

def isNull : Value → Bool
  | .null => true | _ => false

end Value

/-- 一列查詢結果。 -/
abbrev Row := Array Value

namespace Row

def get (row : Row) (i : Nat) : Value := row.getD i .null

def int? (row : Row) (i : Nat) : Option Int64 := (row.get i).asInt?
def real? (row : Row) (i : Nat) : Option Float := (row.get i).asReal?
def text? (row : Row) (i : Nat) : Option String := (row.get i).asText?
def bool? (row : Row) (i : Nat) : Option Bool := (row.get i).asBool?
def blob? (row : Row) (i : Nat) : Option ByteArray := (row.get i).asBlob?
def isNull (row : Row) (i : Nat) : Bool := (row.get i).isNull

def decode (row : Row) (i : Nat) (want : String)
    (f : Value → Option α) : Except String α :=
  match row[i]? with
  | none => .error s!"column {i} out of range (row has {row.size} columns)"
  | some v => match f v with
    | some a => .ok a
    | none => .error s!"column {i}: expected {want}, got {v.typeName}"

def intE (row : Row) (i : Nat) : Except String Int64 :=
  row.decode i "INTEGER" Value.asInt?
def realE (row : Row) (i : Nat) : Except String Float :=
  row.decode i "REAL" Value.asReal?
def textE (row : Row) (i : Nat) : Except String String :=
  row.decode i "TEXT" Value.asText?
def boolE (row : Row) (i : Nat) : Except String Bool :=
  row.decode i "BOOLEAN" Value.asBool?
def blobE (row : Row) (i : Nat) : Except String ByteArray :=
  row.decode i "BYTEA" Value.asBlob?

def int! (row : Row) (i : Nat) : Int64 :=
  match row.intE i with | .ok v => v | .error e => panic! e
def real! (row : Row) (i : Nat) : Float :=
  match row.realE i with | .ok v => v | .error e => panic! e
def text! (row : Row) (i : Nat) : String :=
  match row.textE i with | .ok v => v | .error e => panic! e
def bool! (row : Row) (i : Nat) : Bool :=
  match row.boolE i with | .ok v => v | .error e => panic! e
def blob! (row : Row) (i : Nat) : ByteArray :=
  match row.blobE i with | .ok v => v | .error e => panic! e

end Row

/-! ## 連線設定 -/

/-- sslmode（比照 libpq）：disable 不加密；prefer 先試 SSL、server 拒絕
    則明文重連（預設，比照 libpq）；require 必須 SSL（不驗憑證）；
    verifyCa 驗 CA 鏈；verifyFull 驗 CA 鏈 + hostname。 -/
inductive SslMode where
  | disable | prefer | require | verifyCa | verifyFull
deriving Repr, BEq, Inhabited

structure Config where
  host : String := "127.0.0.1"
  port : Nat := 5432
  user : String
  database : String := ""
  password : String := ""
  applicationName : String := "leanux"
  /-- v1.8：SSL 模式（預設 prefer）。 -/
  sslMode : SslMode := .prefer
  /-- verifyCa/verifyFull 的 CA 憑證檔；空 = 系統預設 CA 路徑。 -/
  sslRootCert : String := ""
deriving Repr, Inhabited

/-! ## client TLS FFI（data/c/leanux_pg_tls_shim.c，v1.8）
    srv 的 TLS shim 是 server-only，故 data 層自帶最小 client shim；
    連結需 pgTlsShimO + -lssl -lcrypto（見 lakefile）。 -/
@[extern "leanux_pgtls_last_error"] opaque pgTlsLastError : IO String
@[extern "leanux_pgtls_connect"]
opaque pgTlsConnectFF (fd : Int32) (serverName caFile : @& String)
    (verify : Int32) : IO Int32
@[extern "leanux_pgtls_read"]
opaque pgTlsReadFF (id : Int32) (n : UInt32) : IO ByteArray
@[extern "leanux_pgtls_write"]
opaque pgTlsWriteFF (id : Int32) (data : @& ByteArray) : IO Bool
@[extern "leanux_pgtls_version"] opaque pgTlsVersionFF (id : Int32) : IO String
@[extern "leanux_pgtls_cipher"] opaque pgTlsCipherFF (id : Int32) : IO String
@[extern "leanux_pgtls_close"] opaque pgTlsCloseFF (id : Int32) : IO Bool

/-! ## 訊息編解碼（純函數） -/

/-- 安全取 byte（越界回 0）。 -/
def byteAt (b : ByteArray) (i : Nat) : UInt8 :=
  if h : i < b.size then b[i] else 0

/-- big-endian int32。 -/
def putI32 (v : Int32) : ByteArray :=
  let u := v.toUInt32
  ByteArray.mk #[(u >>> 24).toUInt8, (u >>> 16).toUInt8,
    (u >>> 8).toUInt8, u.toUInt8]

def putI16 (v : Int16) : ByteArray :=
  let u := v.toUInt16
  ByteArray.mk #[(u >>> 8).toUInt8, u.toUInt8]

def getI32 (b : ByteArray) (off : Nat) : Int32 :=
  let u : UInt32 := (byteAt b off).toUInt32 <<< 24 |||
    (byteAt b (off + 1)).toUInt32 <<< 16 |||
    (byteAt b (off + 2)).toUInt32 <<< 8 |||
    (byteAt b (off + 3)).toUInt32
  u.toInt32

def getI16 (b : ByteArray) (off : Nat) : Int16 :=
  let u : UInt16 := (byteAt b off).toUInt16 <<< 8 |||
    (byteAt b (off + 1)).toUInt16
  u.toInt16

/-- 前端訊息：型別 byte + 長度（含自身 4）+ body。 -/
def frame (ty : UInt8) (body : ByteArray) : ByteArray :=
  ByteArray.mk #[ty] ++ putI32 (body.size + 4).toInt32 ++ body

/-- NUL 結尾字串。 -/
def cstr (s : String) : ByteArray := s.toUTF8.push 0

/-- 讀 NUL 結尾字串，回 (字串, 下一位置)。 -/
partial def readCstr (b : ByteArray) (off : Nat) : String × Nat :=
  let rec go (i : Nat) : Nat :=
    if i >= b.size || byteAt b i == 0 then i else go (i + 1)
  let stop := go off
  ((String.fromUTF8? (b.extract off stop)).getD "", stop + 1)

/-- StartupMessage：長度 + protocol 196608 + key\0value\0… + \0。 -/
def startupMsg (cfg : Config) : ByteArray :=
  let db := if cfg.database.isEmpty then cfg.user else cfg.database
  let body := putI32 196608 ++ cstr "user" ++ cstr cfg.user ++
    cstr "database" ++ cstr db ++
    cstr "application_name" ++ cstr cfg.applicationName ++
    ByteArray.mk #[0]
  putI32 (body.size + 4).toInt32 ++ body

/-- ErrorResponse/NoticeResponse 欄位解析（code byte + cstr，0 結尾）。 -/
partial def parseErrorFields (b : ByteArray) : List (UInt8 × String) :=
  let rec go (off : Nat) (acc : List (UInt8 × String)) :
      List (UInt8 × String) :=
    if off >= b.size then acc.reverse
    else
      let code := byteAt b off
      if code == 0 then acc.reverse
      else
        let (s, next) := readCstr b (off + 1)
        go next ((code, s) :: acc)
  go 0 []

/-- 欄位查詢（'S' severity / 'C' SQLSTATE / 'M' message / 'D' detail）。 -/
def errField (fields : List (UInt8 × String)) (code : UInt8) : String :=
  (fields.find? (·.1 == code)).map (·.2) |>.getD ""

/-- CommandComplete tag 的影響列數（"INSERT 0 3"→3、"UPDATE 2"→2、
    "SELECT 5"→5、"CREATE TABLE"→0）。 -/
def tagRows (tag : String) : Nat :=
  match tag.splitOn " " |>.getLast? with
  | some last => last.toNat?.getD 0
  | none => 0

theorem frame_len_sample :
    (frame 'Q'.toUInt8 "select 1".toUTF8).size = 13 := by native_decide

theorem tagRows_sample : tagRows "INSERT 0 3" = 3 ∧ tagRows "CREATE TABLE" = 0 := by
  native_decide

/-! ## 型別 text 解碼 -/

/-- hex 字串 → bytes（bytea `\x…` 用）。 -/
def hexDecode (s : String) : ByteArray := Id.run do
  let cs := s.toList.toArray
  let mut out := ByteArray.empty
  let mut i := 0
  while i + 1 < cs.size do
    let hv (c : Char) : Nat :=
      if '0' ≤ c && c ≤ '9' then c.toNat - '0'.toNat
      else if 'a' ≤ c && c ≤ 'f' then c.toNat - 'a'.toNat + 10
      else c.toNat - 'A'.toNat + 10
    out := out.push (hv cs[i]! * 16 + hv cs[i + 1]!).toUInt8
    i := i + 2
  return out

def hexEncode (b : ByteArray) : String :=
  b.foldl (fun acc x => acc ++
    String.ofList ["0123456789abcdef".toList.getD (x.toNat / 16) '0',
      "0123456789abcdef".toList.getD (x.toNat % 16) '0']) ""

/-- 解析浮點文字（含 Infinity、-Infinity、NaN/科學記號）。 -/
def parseFloat? (s : String) : Option Float :=
  if s == "Infinity" then some (1.0 / 0.0)
  else if s == "-Infinity" then some (-1.0 / 0.0)
  else if s == "NaN" then some (0.0 / 0.0)
  else
    let (mantissa, exp) := match s.splitOn "e" with
      | [m] => (m, 0)
      | [m, e] => (m, e.toInt?.getD 0)
      | _ => match s.splitOn "E" with
        | [m, e] => (m, e.toInt?.getD 0)
        | _ => (s, 0)
    let (sign, rest) :=
      if mantissa.startsWith "-" then (-1.0, (mantissa.drop 1).toString)
      else if mantissa.startsWith "+" then (1.0, (mantissa.drop 1).toString)
      else (1.0, mantissa)
    match rest.splitOn "." with
    | [intPart] =>
        intPart.toNat?.map fun n =>
          sign * n.toFloat * Float.pow 10.0 exp.toFloat
    | [intPart, fracPart] =>
        match intPart.toNat?, fracPart.toNat? with
        | some i, some f =>
            some (sign * (i.toFloat +
              f.toFloat / Float.pow 10.0 fracPart.length.toFloat) *
              Float.pow 10.0 exp.toFloat)
        | _, _ => none
    | _ => none

/-- 依型別 OID 把 text 格式值解碼成 Value。未知 OID 以 text 呈現。 -/
def decodeText (oid : UInt32) (s : String) : Value :=
  match oid with
  | 16 => .bool (s == "t" || s == "true")
  | 21 | 23 | 20 | 26 =>
      match s.toInt? with
      | some n => .int n.toInt64
      | none => .text s
  | 700 | 701 | 1700 =>
      match parseFloat? s with
      | some f => .real f
      | none => .text s
  | 17 => .blob (hexDecode (if s.startsWith "\\x" then (s.drop 2).toString else s))
  | 1082 | 1083 | 1114 | 1184 | 1266 => .timestamp s
  | _ => .text s

/-- Value → bind 參數 text 格式（none = NULL）。 -/
def encodeParam : Value → Option ByteArray
  | .null => none
  | .int v => some (toString v).toUTF8
  | .real v => some (toString v).toUTF8
  | .text v => some v.toUTF8
  | .bool v => some (if v then "true" else "false").toUTF8
  | .timestamp v => some v.toUTF8
  | .blob v => some ("\\x" ++ hexEncode v).toUTF8

/-! ## SCRAM-SHA-256（純函數部分） -/

/-- PBKDF2-HMAC-SHA256（dkLen 32 單區塊足夠 SCRAM 用）。 -/
def pbkdf2Sha256 (password salt : ByteArray) (iter : Nat) : ByteArray :=
  Id.run do
    let mut u := Web.hmacSha256 password (salt ++ putI32 1)
    let mut acc := u
    for _ in List.range (iter - 1) do
      u := Web.hmacSha256 password u
      acc := ByteArray.mk ((acc.data.zip u.data).map fun p => p.1 ^^^ p.2)
    return acc

def xorBytes (a b : ByteArray) : ByteArray :=
  ByteArray.mk ((a.data.zip b.data).map fun p => p.1 ^^^ p.2)

/-- 解析 server-first：r=<nonce>,s=<salt b64>,i=<iter>。 -/
def parseServerFirst (s : String) :
    Option (String × ByteArray × Nat) := do
  let mut nonce := ""
  let mut salt : ByteArray := ByteArray.empty
  let mut iter := 0
  for part in s.splitOn "," do
    if part.startsWith "r=" then nonce := (part.drop 2).toString
    else if part.startsWith "s=" then
      salt ← Web.base64Decode ((part.drop 2).toString)
    else if part.startsWith "i=" then iter := ((part.drop 2).toString).toNat?.getD 0
  if nonce.isEmpty || iter == 0 then none
  else some (nonce, salt, iter)

/-! ## 連線 -/

/-- 欄位描述（RowDescription 一項）。 -/
structure Field where
  name : String
  typeOid : UInt32
deriving Repr, Inhabited

/-- 一個結果集（simple query 多語句時有多個）。 -/
structure ResultSet where
  fields : Array Field := #[]
  rows : Array Row := #[]
  tag : String := ""
deriving Inhabited

/-- 一條 PostgreSQL 連線。 -/
structure Conn where
  stream : Net.Stream
  buf : IO.Ref ByteArray
  params : IO.Ref (List (String × String))
  backendPid : IO.Ref Int32
  backendKey : IO.Ref Int32
  txStatus : IO.Ref UInt8
  notices : IO.Ref (Array String)
  config : Config
  /-- client TLS 連線 id（-1 = 明文）。 -/
  tlsId : IO.Ref Int32

namespace Conn

/-- 傳輸層送出：TLS 連線走 SSL_write，明文走 socket。 -/
def sendRaw (c : Conn) (data : ByteArray) : IO Unit := do
  let id ← c.tlsId.get
  if id >= 0 then
    unless ← pgTlsWriteFF id data do
      throw (IO.userError s!"PostgreSQL TLS 寫入失敗：{← pgTlsLastError}")
  else
    let _ ← c.stream.sendAll data

/-- 傳輸層讀取：回空 = EOF/錯誤。 -/
def recvRaw (c : Conn) (n : Nat) : IO ByteArray := do
  let id ← c.tlsId.get
  if id >= 0 then pgTlsReadFF id n.toUInt32
  else c.stream.recv n

/-- 是否走 TLS 加密。 -/
def isTls (c : Conn) : IO Bool := do return (← c.tlsId.get) >= 0

/-- TLS 版本字串（明文回 ""）。 -/
def tlsVersion (c : Conn) : IO String := do
  let id ← c.tlsId.get
  if id >= 0 then pgTlsVersionFF id else pure ""

/-- 精確讀 n bytes（buffer + recv）。 -/
partial def readExact (c : Conn) (n : Nat) : IO ByteArray := do
  let buf ← c.buf.get
  if buf.size >= n then
    c.buf.set (buf.extract n buf.size)
    return buf.extract 0 n
  let chunk ← c.recvRaw 65536
  if chunk.isEmpty then
    throw (IO.userError "PostgreSQL 連線被對端關閉")
  c.buf.set (buf ++ chunk)
  c.readExact n

/-- 讀一則後端訊息 (型別, body)。 -/
def readMsg (c : Conn) : IO (UInt8 × ByteArray) := do
  let header ← c.readExact 5
  let len := (getI32 header 1).toNatClampNeg
  if len < 4 then throw (IO.userError s!"PostgreSQL 訊息長度異常 {len}")
  let body ← c.readExact (len - 4)
  return (byteAt header 0, body)

def sendMsg (c : Conn) (ty : UInt8) (body : ByteArray) : IO Unit := do
  c.sendRaw (frame ty body)

def param? (c : Conn) (key : String) : IO (Option String) := do
  return ((← c.params.get).find? (·.1 == key)).map (·.2)

/-- 交易狀態：'I' idle / 'T' in transaction / 'E' failed transaction。 -/
def transactionStatus (c : Conn) : IO Char := do
  return Char.ofNat (← c.txStatus.get).toNat

/-- 取出並清空累積的 NoticeResponse 訊息。 -/
def takeNotices (c : Conn) : IO (Array String) := do
  let ns ← c.notices.get
  c.notices.set #[]
  return ns

/-- 處理非同步/狀態訊息；回 true 表示已處理。 -/
def handleAsync (c : Conn) (ty : UInt8) (body : ByteArray) : IO Bool := do
  if ty == 'S'.toUInt8 then
    let (k, n1) := readCstr body 0
    let (v, _) := readCstr body n1
    c.params.modify fun ps => (k, v) :: ps.filter (·.1 != k)
    return true
  else if ty == 'K'.toUInt8 then
    c.backendPid.set (getI32 body 0)
    c.backendKey.set (getI32 body 4)
    return true
  else if ty == 'N'.toUInt8 then
    let fields := parseErrorFields body
    c.notices.modify (·.push (errField fields 'M'.toUInt8))
    return true
  else if ty == 'A'.toUInt8 then
    -- NotificationResponse：pid + channel + payload，存入 notices
    let (channel, n1) := readCstr body 4
    let (payload, _) := readCstr body n1
    c.notices.modify (·.push s!"NOTIFY {channel}: {payload}")
    return true
  else
    return false

/-- 收集回覆直到 ReadyForQuery。回 (結果集陣列, COPY OUT 資料)。
    ErrorResponse 收集後在 Ready 時擲例外（連線保持可用）。
    copyInData 非 none 時：收到 CopyInResponse 後送出資料 + CopyDone。 -/
partial def collect (c : Conn) (copyInData : Option ByteArray := none) :
    IO (Array ResultSet × ByteArray) := do
  let mut results : Array ResultSet := #[]
  let mut cur : ResultSet := {}
  let mut haveCur := false
  let mut copyOut := ByteArray.empty
  let mut err : Option String := none
  let mut done := false
  while !done do
    let (ty, body) ← c.readMsg
    if ← c.handleAsync ty body then
      pure ()
    else if ty == 'T'.toUInt8 then
      let n := (getI16 body 0).toNatClampNeg
      let mut off := 2
      let mut fields : Array Field := #[]
      for _ in List.range n do
        let (name, n1) := readCstr body off
        let oid := (getI32 body (n1 + 6)).toUInt32
        fields := fields.push ⟨name, oid⟩
        off := n1 + 18
      cur := { fields := fields }
      haveCur := true
    else if ty == 'D'.toUInt8 then
      let n := (getI16 body 0).toNatClampNeg
      let mut off := 2
      let mut row : Row := #[]
      for i in List.range n do
        let len := getI32 body off
        off := off + 4
        if len < 0 then
          row := row.push .null
        else
          let raw := body.extract off (off + len.toNatClampNeg)
          let s := (String.fromUTF8? raw).getD ""
          let oid := (cur.fields.getD i ⟨"", 25⟩).typeOid
          row := row.push (decodeText oid s)
          off := off + len.toNatClampNeg
      cur := { cur with rows := cur.rows.push row }
      haveCur := true
    else if ty == 'C'.toUInt8 then
      let (tag, _) := readCstr body 0
      cur := { cur with tag := tag }
      results := results.push cur
      cur := {}
      haveCur := false
    else if ty == 'I'.toUInt8 then
      results := results.push { tag := "EMPTY" }
    else if ty == 'G'.toUInt8 then
      -- CopyInResponse：送資料（分段）+ CopyDone
      match copyInData with
      | some data =>
          let mut off := 0
          while off < data.size do
            let chunk := data.extract off (min data.size (off + 65536))
            c.sendMsg 'd'.toUInt8 chunk
            off := off + chunk.size
          c.sendMsg 'c'.toUInt8 ByteArray.empty
      | none =>
          c.sendMsg 'f'.toUInt8 (cstr "COPY IN not supported here")
    else if ty == 'H'.toUInt8 || ty == 'W'.toUInt8 then
      pure () -- CopyOutResponse / CopyBothResponse
    else if ty == 'd'.toUInt8 then
      copyOut := copyOut ++ body
    else if ty == 'c'.toUInt8 then
      pure () -- CopyDone（server→client）
    else if ty == 'E'.toUInt8 then
      let fields := parseErrorFields body
      let sev := errField fields 'S'.toUInt8
      let code := errField fields 'C'.toUInt8
      let msg := errField fields 'M'.toUInt8
      let detail := errField fields 'D'.toUInt8
      err := some (s!"PostgreSQL {sev} [{code}] {msg}" ++
        (if detail.isEmpty then "" else s!"（{detail}）"))
    else if ty == 'Z'.toUInt8 then
      c.txStatus.set (byteAt body 0)
      done := true
    else
      pure () -- ParseComplete/BindComplete/NoData/PortalSuspended 等忽略
  if haveCur && (!cur.rows.isEmpty || !cur.fields.isEmpty) then
    results := results.push cur
  match err with
  | some e => throw (IO.userError e)
  | none => return (results, copyOut)

end Conn

/-! ## 連線建立與 auth -/

/-- 隨機 nonce（base64，18 bytes）。 -/
def randomNonce : IO String := do
  let mut bs := ByteArray.empty
  for _ in List.range 18 do
    bs := bs.push (← IO.rand 0 255).toUInt8
  return Web.base64Encode bs

/-- SCRAM-SHA-256 交換（在 AuthenticationSASL 後呼叫，
    mechanisms 已確認含 SCRAM-SHA-256）。 -/
def scramAuth (c : Conn) : IO Unit := do
  let nonce ← randomNonce
  let clientFirstBare := s!"n=,r={nonce}"
  let clientFirst := "n,," ++ clientFirstBare
  c.sendMsg 'p'.toUInt8 (cstr "SCRAM-SHA-256" ++
    putI32 clientFirst.toUTF8.size.toInt32 ++ clientFirst.toUTF8)
  -- 等 AuthenticationSASLContinue (R, 11)
  let mut serverFirst := ""
  let mut got := false
  while !got do
    let (ty, body) ← c.readMsg
    if ← c.handleAsync ty body then pure ()
    else if ty == 'R'.toUInt8 && getI32 body 0 == 11 then
      serverFirst := (String.fromUTF8? (body.extract 4 body.size)).getD ""
      got := true
    else if ty == 'E'.toUInt8 then
      let fields := parseErrorFields body
      throw (IO.userError s!"PostgreSQL SCRAM 失敗：{errField fields 'M'.toUInt8}")
    else
      throw (IO.userError s!"PostgreSQL SCRAM 非預期訊息 {ty}")
  let (serverNonce, salt, iter) ← match parseServerFirst serverFirst with
    | some v => pure v
    | none => throw (IO.userError s!"PostgreSQL SCRAM server-first 解析失敗：{serverFirst}")
  unless serverNonce.startsWith nonce do
    throw (IO.userError "PostgreSQL SCRAM nonce 不符")
  let salted := pbkdf2Sha256 c.config.password.toUTF8 salt iter
  let clientKey := Web.hmacSha256 salted "Client Key".toUTF8
  let storedKey := Web.sha256Bytes clientKey
  let clientFinalNoProof := s!"c=biws,r={serverNonce}"
  let authMessage := clientFirstBare ++ "," ++ serverFirst ++ "," ++
    clientFinalNoProof
  let clientSig := Web.hmacSha256 storedKey authMessage.toUTF8
  let proof := Web.base64Encode (xorBytes clientKey clientSig)
  c.sendMsg 'p'.toUInt8 (clientFinalNoProof ++ ",p=" ++ proof).toUTF8
  -- 等 AuthenticationSASLFinal (R, 12) 驗證 server signature，
  -- 之後 AuthenticationOk 由外層迴圈處理——這裡先讀到 SASLFinal 為止，
  -- 若直接收到 AuthOk 也接受。
  let mut finished := false
  while !finished do
    let (ty, body) ← c.readMsg
    if ← c.handleAsync ty body then pure ()
    else if ty == 'R'.toUInt8 && getI32 body 0 == 12 then
      let serverFinal :=
        (String.fromUTF8? (body.extract 4 body.size)).getD ""
      let serverKey := Web.hmacSha256 salted "Server Key".toUTF8
      let expect := Web.base64Encode
        (Web.hmacSha256 serverKey authMessage.toUTF8)
      unless serverFinal == "v=" ++ expect do
        throw (IO.userError "PostgreSQL SCRAM server signature 驗證失敗")
      finished := true
    else if ty == 'R'.toUInt8 && getI32 body 0 == 0 then
      finished := true
    else if ty == 'E'.toUInt8 then
      let fields := parseErrorFields body
      throw (IO.userError s!"PostgreSQL SCRAM 失敗：{errField fields 'M'.toUInt8}")
    else
      throw (IO.userError s!"PostgreSQL SCRAM 非預期訊息 {ty}")

/-- 建立連線：startup + auth（trust/cleartext/MD5/SCRAM）→ ReadyForQuery。 -/
partial def connect (cfg : Config) : IO Conn := do
  let stream ← Net.tcpConnect cfg.host cfg.port
  let conn : Conn := ⟨stream, ← IO.mkRef ByteArray.empty,
    ← IO.mkRef [], ← IO.mkRef 0, ← IO.mkRef 0,
    ← IO.mkRef 'I'.toUInt8, ← IO.mkRef #[], cfg, ← IO.mkRef (-1)⟩
  try
    -- SSLRequest 協商（sslMode != disable）：送 8 bytes，server 回 'S'/'N'
    if cfg.sslMode != .disable then
      let _ ← stream.sendAll (putI32 8 ++ putI32 80877103)
      let resp ← stream.recv 1
      if resp.size == 1 && byteAt resp 0 == 'S'.toUInt8 then
        let verify : Int32 := match cfg.sslMode with
          | .verifyCa => 1
          | .verifyFull => 2
          | _ => 0
        let id ← pgTlsConnectFF stream.fd cfg.host cfg.sslRootCert verify
        if id < 0 then
          throw (IO.userError
            s!"PostgreSQL TLS handshake 失敗：{← pgTlsLastError}")
        conn.tlsId.set id
      else if cfg.sslMode == .prefer then
        -- server 不支援 SSL：關閉重連明文（libpq prefer 語意）
        stream.close
        return ← connect { cfg with sslMode := .disable }
      else
        throw (IO.userError
          s!"PostgreSQL server 拒絕 SSL（sslmode={repr cfg.sslMode}）")
    conn.sendRaw (startupMsg cfg)
    let mut ready := false
    while !ready do
      let (ty, body) ← conn.readMsg
      if ← conn.handleAsync ty body then
        pure ()
      else if ty == 'R'.toUInt8 then
        match getI32 body 0 with
        | 0 => pure () -- AuthenticationOk
        | 3 => conn.sendMsg 'p'.toUInt8 (cstr cfg.password)
        | 5 =>
            let salt := body.extract 4 8
            let inner := Tools.md5Hex (cfg.password ++ cfg.user).toUTF8
            let outer := Tools.md5Hex (inner.toUTF8 ++ salt)
            conn.sendMsg 'p'.toUInt8 (cstr ("md5" ++ outer))
        | 10 =>
            -- AuthenticationSASL：機制清單
            let mut off := 4
            let mut mechs : List String := []
            let mut scanning := true
            while scanning do
              let (m, next) := readCstr body off
              if m.isEmpty then scanning := false
              else mechs := m :: mechs; off := next
            unless mechs.contains "SCRAM-SHA-256" do
              throw (IO.userError
                s!"PostgreSQL 不支援的 SASL 機制：{mechs}")
            scramAuth conn
        | code =>
            throw (IO.userError s!"PostgreSQL 不支援的 auth 方式 {code}")
      else if ty == 'E'.toUInt8 then
        let fields := parseErrorFields body
        throw (IO.userError
          s!"PostgreSQL 連線失敗 [{errField fields 'C'.toUInt8}] {errField fields 'M'.toUInt8}")
      else if ty == 'Z'.toUInt8 then
        conn.txStatus.set (byteAt body 0)
        ready := true
      else
        pure ()
    return conn
  catch e =>
    let id ← conn.tlsId.get
    if id >= 0 then let _ ← pgTlsCloseFF id
    try stream.close catch _ => pure ()
    throw e

namespace Conn

/-- 送 Terminate 並關閉。 -/
def close (c : Conn) : IO Unit := do
  try c.sendMsg 'X'.toUInt8 ByteArray.empty catch _ => pure ()
  let id ← c.tlsId.get
  if id >= 0 then
    c.tlsId.set (-1)
    let _ ← pgTlsCloseFF id
  try c.stream.close catch _ => pure ()

/-- CancelRequest：另開連線取消目前查詢（BackendKeyData）。 -/
def cancel (c : Conn) : IO Unit := do
  let stream ← Net.tcpConnect c.config.host c.config.port
  let msg := putI32 16 ++ putI32 80877102 ++
    putI32 (← c.backendPid.get) ++ putI32 (← c.backendKey.get)
  let _ ← stream.sendAll msg
  stream.close

/-! ## 查詢 API（比照 Sqlite） -/

/-- Simple query（可多語句），回全部結果集。⚠️ 不要拼使用者輸入。 -/
def querySimple (c : Conn) (sql : String) : IO (Array ResultSet) := do
  c.sendMsg 'Q'.toUInt8 (cstr sql)
  let (results, _) ← c.collect
  return results

/-- 無參數執行（DDL/交易控制/多語句）。 -/
def exec (c : Conn) (sql : String) : IO Unit := do
  let _ ← c.querySimple sql

/-- Extended query 核心：Parse/Bind/Describe/Execute/Sync。
    stmtName 非空且已 prepare 時跳過 Parse。 -/
def extended (c : Conn) (stmtName sql : String) (params : Array Value)
    (skipParse : Bool := false) : IO (Array ResultSet) := do
  let mut payload := ByteArray.empty
  unless skipParse do
    payload := payload ++ frame 'P'.toUInt8
      (cstr stmtName ++ cstr sql ++ putI16 0)
  let mut bindBody := cstr "" ++ cstr stmtName
  bindBody := bindBody ++ putI16 1 ++ putI16 0  -- 參數格式：全 text
  bindBody := bindBody ++ putI16 params.size.toInt16
  for p in params do
    match encodeParam p with
    | none => bindBody := bindBody ++ putI32 (-1)
    | some bytes =>
        bindBody := bindBody ++ putI32 bytes.size.toInt32 ++ bytes
  bindBody := bindBody ++ putI16 1 ++ putI16 0  -- 結果格式：全 text
  payload := payload ++ frame 'B'.toUInt8 bindBody
  payload := payload ++ frame 'D'.toUInt8 (ByteArray.mk #['P'.toUInt8] ++ cstr "")
  payload := payload ++ frame 'E'.toUInt8 (cstr "" ++ putI32 0)
  payload := payload ++ frame 'S'.toUInt8 ByteArray.empty
  c.sendRaw payload
  let (results, _) ← c.collect
  return results

/-- 參數化查詢（$1,$2…）：回全部列。參數經 Bind 傳入，防注入。 -/
def query (c : Conn) (sql : String) (params : Array Value := #[]) :
    IO (Array Row) := do
  let results ← c.extended "" sql params
  return (results.getD 0 {}).rows

/-- 參數化查詢，只取第一列。 -/
def queryOne (c : Conn) (sql : String) (params : Array Value := #[]) :
    IO (Option Row) := do
  let rows ← c.query sql params
  return rows[0]?

/-- 參數化寫入：回影響列數。 -/
def execute (c : Conn) (sql : String) (params : Array Value := #[]) :
    IO Nat := do
  let results ← c.extended "" sql params
  return tagRows (results.getD 0 {}).tag

/-- Prepared statement：Parse 一次，之後 queryPrepared/executePrepared 重用。 -/
def prepare (c : Conn) (name sql : String) : IO Unit := do
  let payload := frame 'P'.toUInt8 (cstr name ++ cstr sql ++ putI16 0) ++
    frame 'S'.toUInt8 ByteArray.empty
  c.sendRaw payload
  let _ ← c.collect

def queryPrepared (c : Conn) (name : String) (params : Array Value := #[]) :
    IO (Array Row) := do
  let results ← c.extended name "" params (skipParse := true)
  return (results.getD 0 {}).rows

def executePrepared (c : Conn) (name : String)
    (params : Array Value := #[]) : IO Nat := do
  let results ← c.extended name "" params (skipParse := true)
  return tagRows (results.getD 0 {}).tag

/-- 關閉 prepared statement。 -/
def closePrepared (c : Conn) (name : String) : IO Unit := do
  let payload := frame 'C'.toUInt8
      (ByteArray.mk #['S'.toUInt8] ++ cstr name) ++
    frame 'S'.toUInt8 ByteArray.empty
  c.sendRaw payload
  let _ ← c.collect

/-! ## 交易 -/

def begin (c : Conn) : IO Unit := c.exec "BEGIN"
def commit (c : Conn) : IO Unit := c.exec "COMMIT"
def rollback (c : Conn) : IO Unit := c.exec "ROLLBACK"

/-- 交易：action 成功 COMMIT，擲例外 ROLLBACK 後原樣拋出。 -/
def transaction (c : Conn) (action : IO α) : IO α := do
  c.begin
  try
    let r ← action
    c.commit
    return r
  catch e =>
    try c.rollback catch _ => pure ()
    throw e

/-! ## COPY 子集 -/

/-- COPY … FROM STDIN：送文字資料（tab 分隔格式由呼叫端組裝），回列數。 -/
def copyIn (c : Conn) (sql : String) (data : String) : IO Nat := do
  c.sendMsg 'Q'.toUInt8 (cstr sql)
  let (results, _) ← c.collect (copyInData := some data.toUTF8)
  return tagRows (results.getD 0 {}).tag

/-- COPY … TO STDOUT：回文字資料。 -/
def copyOut (c : Conn) (sql : String) : IO String := do
  c.sendMsg 'Q'.toUInt8 (cstr sql)
  let (_, data) ← c.collect
  return (String.fromUTF8? data).getD ""

end Conn

/-- 連線後執行 action，結束（或例外）自動關閉。 -/
def withConn (cfg : Config) (action : Conn → IO α) : IO α := do
  let conn ← connect cfg
  try action conn finally conn.close

/-! ## 連線池（v1.8）

有界連線池：`maxConns` 上限、checkout 逾時、閒置連線健康檢查
（SELECT 1）、checkin 時交易未結束自動 ROLLBACK、壞連線丟棄重建。
並發模型：IO.Ref + 輪詢等待（Lean 無 condvar 公開 API），
多 task（IO.asTask）共用安全；單一 Conn 仍不可同時被兩處使用，
池保證 checkout 的連線獨占。 -/

structure PoolConfig where
  /-- 連線上限（>= 1）。 -/
  maxConns : Nat := 8
  /-- checkout 等待逾時毫秒（0 = 無限等待）。 -/
  checkoutTimeoutMs : Nat := 5000
  /-- checkout 閒置連線時先 SELECT 1 健康檢查，失敗丟棄重建。 -/
  healthCheck : Bool := true
deriving Repr, Inhabited

structure Pool where
  config : Config
  poolConfig : PoolConfig
  /-- 閒置連線。 -/
  idle : IO.Ref (Array Conn)
  /-- 目前已建立總數（閒置 + 使用中）。 -/
  total : IO.Ref Nat
  /-- 累計建立/丟棄數（觀測用）。 -/
  created : IO.Ref Nat
  discarded : IO.Ref Nat
  closed : IO.Ref Bool

namespace Pool

def create (cfg : Config) (pcfg : PoolConfig := {}) : IO Pool := do
  return ⟨cfg, pcfg, ← IO.mkRef #[], ← IO.mkRef 0,
    ← IO.mkRef 0, ← IO.mkRef 0, ← IO.mkRef false⟩

/-- 池狀態：(閒置, 總數, 累計建立, 累計丟棄)。 -/
def stats (p : Pool) : IO (Nat × Nat × Nat × Nat) := do
  return ((← p.idle.get).size, ← p.total.get,
    ← p.created.get, ← p.discarded.get)

private def discard (p : Pool) (c : Conn) : IO Unit := do
  p.total.modify (· - 1)
  p.discarded.modify (· + 1)
  c.close

/-- 借一條連線：優先閒置（健康檢查）、其次新建（未達上限）、
    否則等待至逾時擲例外。用完務必 checkin（或用 withConn）。 -/
partial def checkout (p : Pool) : IO Conn := do
  let deadline ← IO.monoMsNow
  let rec loop : IO Conn := do
    if ← p.closed.get then
      throw (IO.userError "PostgreSQL 連線池已關閉")
    -- 取閒置
    let idle ← p.idle.get
    if h : idle.size > 0 then
      let c := idle[idle.size - 1]
      p.idle.set (idle.pop)
      if p.poolConfig.healthCheck then
        let ok ← try
            let rows ← c.query "SELECT 1"
            pure (rows.size == 1)
          catch _ => pure false
        if ok then return c
        else
          p.discard c
          return ← loop
      else return c
    -- 新建
    if (← p.total.get) < max p.poolConfig.maxConns 1 then
      p.total.modify (· + 1)
      try
        let c ← connect p.config
        p.created.modify (· + 1)
        return c
      catch e =>
        p.total.modify (· - 1)
        throw e
    -- 等待
    if p.poolConfig.checkoutTimeoutMs > 0 &&
        (← IO.monoMsNow) - deadline > p.poolConfig.checkoutTimeoutMs then
      throw (IO.userError
        s!"PostgreSQL 連線池 checkout 逾時（maxConns={p.poolConfig.maxConns} 全忙）")
    IO.sleep 5
    loop
  loop

/-- 歸還連線：交易未結束先 ROLLBACK；失敗或池已關閉則丟棄。 -/
def checkin (p : Pool) (c : Conn) : IO Unit := do
  if ← p.closed.get then
    p.discard c
    return
  let ok ← try
      if (← c.transactionStatus) != 'I' then c.rollback
      pure true
    catch _ => pure false
  if ok then p.idle.modify (·.push c)
  else p.discard c

/-- 借連線執行 action，結束（或例外）自動歸還。 -/
def withConn (p : Pool) (action : Conn → IO α) : IO α := do
  let c ← p.checkout
  try
    let r ← action c
    p.checkin c
    return r
  catch e =>
    p.checkin c
    throw e

/-- 關閉池：關閉全部閒置連線；使用中的歸還時丟棄。 -/
def close (p : Pool) : IO Unit := do
  p.closed.set true
  let idle ← p.idle.get
  p.idle.set #[]
  for c in idle do p.discard c

end Pool

end Data.Pg
