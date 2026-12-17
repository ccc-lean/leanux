import Tools.Hash
import Web.Json

/-! # Web.Crypto — SHA-1 / base64 / HMAC-SHA256 / JWT（leanux v0.9）
    純 Lean：WebSocket 握手需 SHA-1+base64；JWT 需 HMAC-SHA256
    （SHA-256 本體重用 Tools.Hash 的 hex 版，轉回 bytes）。 -/
namespace Web

/-! ## base64（標準與 URL-safe） -/

private def b64Chars : Array Char :=
  "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/".toList.toArray

def base64Encode (data : ByteArray) : String := Id.run do
  let mut out := ""
  let n := data.size
  let mut i := 0
  while i < n do
    let b0 := data[i]!.toNat
    let b1 := if i + 1 < n then data[i+1]!.toNat else 0
    let b2 := if i + 2 < n then data[i+2]!.toNat else 0
    out := out.push b64Chars[b0 >>> 2]!
    out := out.push b64Chars[((b0 &&& 3) <<< 4) ||| (b1 >>> 4)]!
    out := out.push (if i + 1 < n then b64Chars[((b1 &&& 15) <<< 2) ||| (b2 >>> 6)]! else '=')
    out := out.push (if i + 2 < n then b64Chars[b2 &&& 63]! else '=')
    i := i + 3
  return out

private def b64Val (c : Char) : Option Nat :=
  if 'A' ≤ c && c ≤ 'Z' then some (c.toNat - 'A'.toNat)
  else if 'a' ≤ c && c ≤ 'z' then some (c.toNat - 'a'.toNat + 26)
  else if '0' ≤ c && c ≤ '9' then some (c.toNat - '0'.toNat + 52)
  else if c == '+' || c == '-' then some 62
  else if c == '/' || c == '_' then some 63
  else none

/-- base64 解碼（接受標準與 URL-safe、缺 padding 亦可）。 -/
def base64Decode (s : String) : Option ByteArray := Id.run do
  let cs := s.toList.filter (fun c => c != '=' && c != '\n' && c != '\r' && c != ' ')
  let mut vals : List Nat := []
  for c in cs do
    match b64Val c with
    | some v => vals := v :: vals
    | none => return none
  let valsArr := vals.reverse.toArray
  let mut out := ByteArray.empty
  let mut i := 0
  while i < valsArr.size do
    let rem := valsArr.size - i
    if rem == 1 then return none
    let v0 := valsArr[i]!
    let v1 := valsArr[i+1]!
    out := out.push (((v0 <<< 2) ||| (v1 >>> 4)) &&& 0xff).toUInt8
    if rem >= 3 then
      let v2 := valsArr[i+2]!
      out := out.push ((((v1 &&& 15) <<< 4) ||| (v2 >>> 2)) &&& 0xff).toUInt8
      if rem >= 4 then
        let v3 := valsArr[i+3]!
        out := out.push ((((v2 &&& 3) <<< 6) ||| v3) &&& 0xff).toUInt8
    i := i + 4
  return some out

/-- URL-safe base64（無 padding，JWT 用）。 -/
def base64UrlEncode (data : ByteArray) : String :=
  ((base64Encode data).replace "+" "-").replace "/" "_" |>.replace "=" ""

theorem base64_hello : base64Encode "hello".toUTF8 = "aGVsbG8=" := by native_decide

/-! ## SHA-1（WebSocket Sec-WebSocket-Accept 用） -/

private def rotl32 (x : UInt32) (n : Nat) : UInt32 :=
  (x <<< n.toUInt32) ||| (x >>> (32 - n).toUInt32)

/-- SHA-1 摘要（20 bytes）。 -/
def sha1 (data : ByteArray) : ByteArray := Id.run do
  let bitLen : UInt64 := data.size.toUInt64 * 8
  let mut msg := data.push 0x80
  while msg.size % 64 != 56 do msg := msg.push 0
  for i in List.range 8 do
    msg := msg.push (bitLen >>> ((7 - i) * 8).toUInt64).toUInt8
  let mut h : Array UInt32 := #[0x67452301, 0xefcdab89, 0x98badcfe, 0x10325476, 0xc3d2e1f0]
  for chunk in List.range (msg.size / 64) do
    let base := chunk * 64
    let mut w : Array UInt32 := Array.replicate 80 0
    for i in List.range 16 do
      let j := base + i * 4
      w := w.set! i ((msg[j]!.toUInt32 <<< 24) ||| (msg[j+1]!.toUInt32 <<< 16) |||
                     (msg[j+2]!.toUInt32 <<< 8) ||| msg[j+3]!.toUInt32)
    for i in List.range 64 do
      let i := i + 16
      w := w.set! i (rotl32 (w[i-3]! ^^^ w[i-8]! ^^^ w[i-14]! ^^^ w[i-16]!) 1)
    let mut a := h[0]!; let mut b := h[1]!; let mut c := h[2]!
    let mut d := h[3]!; let mut e := h[4]!
    for i in List.range 80 do
      let (f, k) : UInt32 × UInt32 :=
        if i < 20 then ((b &&& c) ||| ((~~~b) &&& d), 0x5a827999)
        else if i < 40 then (b ^^^ c ^^^ d, 0x6ed9eba1)
        else if i < 60 then ((b &&& c) ||| (b &&& d) ||| (c &&& d), 0x8f1bbcdc)
        else (b ^^^ c ^^^ d, 0xca62c1d6)
      let tmp := rotl32 a 5 + f + e + k + w[i]!
      e := d; d := c; c := rotl32 b 30; b := a; a := tmp
    h := #[h[0]! + a, h[1]! + b, h[2]! + c, h[3]! + d, h[4]! + e]
  let mut out := ByteArray.empty
  for x in h do
    for i in List.range 4 do
      out := out.push (x >>> ((3 - i) * 8).toUInt32).toUInt8
  return out

/-- WebSocket 握手 accept 值（RFC 6455 §1.3 範例可驗）。 -/
def wsAcceptKey (clientKey : String) : String :=
  base64Encode (sha1 (clientKey ++ "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").toUTF8)

theorem wsAccept_rfc :
    wsAcceptKey "dGhlIHNhbXBsZSBub25jZQ==" = "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=" := by
  native_decide

/-! ## HMAC-SHA256 與 JWT -/

private def hexToBytes (hex : String) : ByteArray := Id.run do
  let cs := hex.toList.toArray
  let mut out := ByteArray.empty
  let mut i := 0
  while i + 1 < cs.size do
    let hv (c : Char) : Nat :=
      if '0' ≤ c && c ≤ '9' then c.toNat - '0'.toNat
      else c.toNat - 'a'.toNat + 10
    out := out.push (hv cs[i]! * 16 + hv cs[i+1]!).toUInt8
    i := i + 2
  return out

/-- SHA-256 摘要 bytes（經 Tools.Hash hex 轉回）。 -/
def sha256Bytes (data : ByteArray) : ByteArray := hexToBytes (Tools.sha256Hex data)

/-- HMAC-SHA256（RFC 2104）。 -/
def hmacSha256 (key msg : ByteArray) : ByteArray := Id.run do
  let key := if key.size > 64 then sha256Bytes key else key
  let mut ipad := ByteArray.empty
  let mut opad := ByteArray.empty
  for i in List.range 64 do
    let kb : UInt8 := if i < key.size then key[i]! else 0
    ipad := ipad.push (kb ^^^ 0x36)
    opad := opad.push (kb ^^^ 0x5c)
  return sha256Bytes (opad ++ sha256Bytes (ipad ++ msg))

/-- JWT 簽發（HS256）：header 固定、payload 為 Json 物件。 -/
def jwtSign (secret : String) (payload : Json) : String :=
  let header := base64UrlEncode "{\"alg\":\"HS256\",\"typ\":\"JWT\"}".toUTF8
  let body := base64UrlEncode (Json.render payload).toUTF8
  let sig := base64UrlEncode
    (hmacSha256 secret.toUTF8 (header ++ "." ++ body).toUTF8)
  header ++ "." ++ body ++ "." ++ sig

/-- JWT 驗證：簽名正確回 payload Json，否則 none。
    注意：不檢查 exp，呼叫端自行比對 payload 欄位。 -/
def jwtVerify (secret token : String) : Option Json := do
  match token.splitOn "." with
  | [header, body, sig] =>
    -- alg 必須恰為 HS256（防 alg 混淆）；簽名常數時間比對
    let headerJson ← (base64Decode header).bind
      (fun b => (String.fromUTF8? b).bind Json.parse)
    if (headerJson.get? "alg").bind Json.asString? != some "HS256" then none
    else
      let expect := base64UrlEncode
        (hmacSha256 secret.toUTF8 (header ++ "." ++ body).toUTF8)
      let constEq := sig.length == expect.length &&
        (sig.toList.zip expect.toList).foldl
          (fun acc p => acc && p.1 == p.2) true
      if !constEq then none
      else do
        let payloadBytes ← base64Decode body
        (String.fromUTF8? payloadBytes).bind Json.parse
  | _ => none

end Web
