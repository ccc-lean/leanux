/-!
# Tools.Encode — base64 / hexdump -C / file magic 純函數核心
-/

namespace Tools

/-! ## base64 -/

private def b64Alphabet : Array Char :=
  "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/".toList.toArray

/-- base64 編碼（不換行；呼叫端依 GNU 預設 76 欄包裝）。 -/
def base64Encode (data : ByteArray) : String := Id.run do
  let mut out : Array Char := #[]
  let n := data.size
  let mut i := 0
  while i < n do
    let b0 := data[i]!.toNat
    let b1 := if i + 1 < n then data[i+1]!.toNat else 0
    let b2 := if i + 2 < n then data[i+2]!.toNat else 0
    out := out.push b64Alphabet[b0 >>> 2]!
    out := out.push b64Alphabet[((b0 &&& 3) <<< 4) ||| (b1 >>> 4)]!
    out := out.push (if i + 1 < n then b64Alphabet[((b1 &&& 15) <<< 2) ||| (b2 >>> 6)]! else '=')
    out := out.push (if i + 2 < n then b64Alphabet[b2 &&& 63]! else '=')
    i := i + 3
  return String.ofList out.toList

private def b64Val (c : Char) : Option Nat :=
  if 'A' ≤ c && c ≤ 'Z' then some (c.toNat - 65)
  else if 'a' ≤ c && c ≤ 'z' then some (c.toNat - 71)
  else if '0' ≤ c && c ≤ '9' then some (c.toNat + 4)
  else if c == '+' then some 62
  else if c == '/' then some 63
  else none

/-- base64 解碼（忽略空白；非法字元回 none）。 -/
def base64Decode (s : String) : Option ByteArray := Id.run do
  let chars := s.toList.filter (fun c => !c.isWhitespace)
  let mut out : ByteArray := ByteArray.empty
  let mut acc := 0
  let mut nbits := 0
  let mut ok := true
  let mut seenPad := false
  for c in chars do
    if c == '=' then seenPad := true
    else if seenPad then ok := false
    else match b64Val c with
      | none => ok := false
      | some v =>
        acc := (acc <<< 6) ||| v
        nbits := nbits + 6
        if nbits ≥ 8 then
          nbits := nbits - 8
          out := out.push ((acc >>> nbits) &&& 0xff).toUInt8
  return if ok then some out else none

/-- 以 width 欄包裝（GNU base64 預設 76，0 不包裝）。 -/
def wrapColumns (width : Nat) (s : String) : String :=
  if width == 0 then s
  else Id.run do
    let mut lines : List String := []
    let mut rest := s
    while rest.length > width do
      lines := lines ++ [(rest.take width).toString]
      rest := (rest.drop width).toString
    if !rest.isEmpty then lines := lines ++ [rest]
    return String.intercalate "\n" lines

/-! ## hexdump -C -/

private def hex2 (b : UInt8) : String :=
  let d (n : Nat) : Char := if n < 10 then Char.ofNat (48 + n) else Char.ofNat (87 + n)
  String.ofList [d (b.toNat / 16), d (b.toNat % 16)]

private def padLeft (width : Nat) (c : Char) (s : String) : String :=
  String.ofList (List.replicate (width - s.length) c) ++ s

private def hexOffset (n : Nat) : String :=
  let rec go : Nat → Nat → List Char
    | 0, _ => []
    | k + 1, v =>
      let d := v % 16
      (if d < 10 then Char.ofNat (48 + d) else Char.ofNat (87 + d)) :: go k (v / 16)
  String.ofList (go 8 n).reverse

/-- hexdump -C 格式：offset、16 byte hex（中間多一空格）、|ASCII|。 -/
def hexdumpC (data : ByteArray) : String := Id.run do
  let mut lines : List String := []
  let mut off := 0
  while off < data.size do
    let chunk := (List.range 16).filterMap fun i =>
      if off + i < data.size then some data[off + i]! else none
    let hexPart := String.intercalate " " ((List.range 16).map fun i =>
      match chunk[i]? with
      | some b => hex2 b
      | none => "  ")
    -- GNU -C 在第 8 byte 後多一個空格
    let hexPart := (hexPart.take 23).toString ++ " " ++ (hexPart.drop 23).toString
    let ascii := String.ofList (chunk.map fun b =>
      if 32 ≤ b.toNat && b.toNat < 127 then Char.ofNat b.toNat else '.')
    lines := lines ++ [s!"{hexOffset off}  {hexPart}  |{ascii}|"]
    off := off + 16
  lines := lines ++ [hexOffset data.size]
  return String.intercalate "\n" lines

/-! ## file magic -/

private def startsWithBytes (data : ByteArray) (pat : List UInt8) : Bool :=
  pat.length ≤ data.size &&
  (pat.zipIdx.all fun (b, i) => data[i]! == b)

private def isTextBytes (data : ByteArray) : Bool :=
  data.toList.all fun b =>
    b == 9 || b == 10 || b == 13 || (32 ≤ b.toNat && b.toNat < 127) || b.toNat ≥ 128

/-- file 指令 magic 子集：依開頭 byte 判定類型（對照 file(1) 描述子集）。 -/
def fileMagic (data : ByteArray) : String :=
  if data.isEmpty then "empty"
  else if startsWithBytes data [0x7f, 0x45, 0x4c, 0x46] then
    let cls := if data.size > 4 && data[4]! == 2 then "64-bit" else "32-bit"
    let endian := if data.size > 5 && data[5]! == 2 then "MSB" else "LSB"
    s!"ELF {cls} {endian} executable"
  else if startsWithBytes data [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a] then
    "PNG image data"
  else if startsWithBytes data [0xff, 0xd8, 0xff] then "JPEG image data"
  else if startsWithBytes data "%PDF-".toUTF8.toList then "PDF document"
  else if startsWithBytes data [0x50, 0x4b, 0x03, 0x04] then "Zip archive data"
  else if startsWithBytes data [0x1f, 0x8b] then "gzip compressed data"
  else if startsWithBytes data [0x42, 0x5a, 0x68] then "bzip2 compressed data"
  else if startsWithBytes data [0xfd, 0x37, 0x7a, 0x58, 0x5a, 0x00] then "XZ compressed data"
  else if startsWithBytes data "GIF8".toUTF8.toList then "GIF image data"
  else if startsWithBytes data [0x23, 0x21] then "script text executable"
  else if isTextBytes data then "ASCII text"
  else "data"

theorem base64_encode_sample : base64Encode "hello".toUTF8 = "aGVsbG8=" := by
  native_decide

theorem base64_decode_sample :
    base64Decode "aGVsbG8=" = some "hello".toUTF8 := by native_decide

end Tools
