/-!
# Tools.Hash — 純 Lean SHA-256 與 MD5（md5sum/sha256sum 核心）

不依賴 OpenSSL，輸入為 ByteArray，輸出小寫 hex 字串（coreutils 格式）。
正確性以已知向量（空字串、"abc"）定理 + 測試對照 coreutils 驗證。
-/

namespace Tools

private def rotr (x : UInt32) (n : Nat) : UInt32 :=
  (x >>> n.toUInt32) ||| (x <<< (32 - n).toUInt32)

private def rotl (x : UInt32) (n : Nat) : UInt32 :=
  (x <<< n.toUInt32) ||| (x >>> (32 - n).toUInt32)

private def hexDigit (n : UInt32) : Char :=
  if n < 10 then Char.ofNat (48 + n.toNat) else Char.ofNat (87 + n.toNat)

private def hex32 (x : UInt32) : String :=
  String.ofList ((List.range 8).map fun i =>
    hexDigit ((x >>> ((7 - i) * 4).toUInt32) &&& 0xf))

private def hex32le (x : UInt32) : String :=
  String.ofList ((List.range 4).flatMap fun i =>
    let b := (x >>> (i * 8).toUInt32) &&& 0xff
    [hexDigit (b >>> 4), hexDigit (b &&& 0xf)])

/-! ## SHA-256 -/

private def shaK : Array UInt32 := #[
  0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
  0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
  0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
  0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
  0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
  0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
  0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
  0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2]

/-- SHA-256 摘要（hex）。 -/
def sha256Hex (data : ByteArray) : String := Id.run do
  let bitLen : UInt64 := data.size.toUInt64 * 8
  let mut msg := data.push 0x80
  while msg.size % 64 != 56 do msg := msg.push 0
  for i in List.range 8 do
    msg := msg.push (bitLen >>> ((7 - i) * 8).toUInt64).toUInt8
  let mut h : Array UInt32 := #[
    0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
    0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19]
  for chunk in List.range (msg.size / 64) do
    let base := chunk * 64
    let mut w : Array UInt32 := Array.replicate 64 0
    for i in List.range 16 do
      let j := base + i * 4
      w := w.set! i ((msg[j]!.toUInt32 <<< 24) ||| (msg[j+1]!.toUInt32 <<< 16) |||
                     (msg[j+2]!.toUInt32 <<< 8) ||| msg[j+3]!.toUInt32)
    for i in List.range 48 do
      let i := i + 16
      let s0 := rotr w[i-15]! 7 ^^^ rotr w[i-15]! 18 ^^^ (w[i-15]! >>> 3)
      let s1 := rotr w[i-2]! 17 ^^^ rotr w[i-2]! 19 ^^^ (w[i-2]! >>> 10)
      w := w.set! i (w[i-16]! + s0 + w[i-7]! + s1)
    let mut a := h[0]!; let mut b := h[1]!; let mut c := h[2]!; let mut d := h[3]!
    let mut e := h[4]!; let mut f := h[5]!; let mut g := h[6]!; let mut hh := h[7]!
    for i in List.range 64 do
      let s1 := rotr e 6 ^^^ rotr e 11 ^^^ rotr e 25
      let ch := (e &&& f) ^^^ ((~~~e) &&& g)
      let t1 := hh + s1 + ch + shaK[i]! + w[i]!
      let s0 := rotr a 2 ^^^ rotr a 13 ^^^ rotr a 22
      let maj := (a &&& b) ^^^ (a &&& c) ^^^ (b &&& c)
      let t2 := s0 + maj
      hh := g; g := f; f := e; e := d + t1
      d := c; c := b; b := a; a := t1 + t2
    h := #[h[0]! + a, h[1]! + b, h[2]! + c, h[3]! + d,
           h[4]! + e, h[5]! + f, h[6]! + g, h[7]! + hh]
  return String.join (h.toList.map hex32)

/-! ## MD5 -/

private def md5K : Array UInt32 := #[
  0xd76aa478, 0xe8c7b756, 0x242070db, 0xc1bdceee, 0xf57c0faf, 0x4787c62a, 0xa8304613, 0xfd469501,
  0x698098d8, 0x8b44f7af, 0xffff5bb1, 0x895cd7be, 0x6b901122, 0xfd987193, 0xa679438e, 0x49b40821,
  0xf61e2562, 0xc040b340, 0x265e5a51, 0xe9b6c7aa, 0xd62f105d, 0x02441453, 0xd8a1e681, 0xe7d3fbc8,
  0x21e1cde6, 0xc33707d6, 0xf4d50d87, 0x455a14ed, 0xa9e3e905, 0xfcefa3f8, 0x676f02d9, 0x8d2a4c8a,
  0xfffa3942, 0x8771f681, 0x6d9d6122, 0xfde5380c, 0xa4beea44, 0x4bdecfa9, 0xf6bb4b60, 0xbebfbc70,
  0x289b7ec6, 0xeaa127fa, 0xd4ef3085, 0x04881d05, 0xd9d4d039, 0xe6db99e5, 0x1fa27cf8, 0xc4ac5665,
  0xf4292244, 0x432aff97, 0xab9423a7, 0xfc93a039, 0x655b59c3, 0x8f0ccc92, 0xffeff47d, 0x85845dd1,
  0x6fa87e4f, 0xfe2ce6e0, 0xa3014314, 0x4e0811a1, 0xf7537e82, 0xbd3af235, 0x2ad7d2bb, 0xeb86d391]

private def md5S : Array Nat := #[
  7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22,
  5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20,
  4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23,
  6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21]

/-- MD5 摘要（hex）。 -/
def md5Hex (data : ByteArray) : String := Id.run do
  let bitLen : UInt64 := data.size.toUInt64 * 8
  let mut msg := data.push 0x80
  while msg.size % 64 != 56 do msg := msg.push 0
  for i in List.range 8 do
    msg := msg.push (bitLen >>> (i * 8).toUInt64).toUInt8
  let mut a0 : UInt32 := 0x67452301
  let mut b0 : UInt32 := 0xefcdab89
  let mut c0 : UInt32 := 0x98badcfe
  let mut d0 : UInt32 := 0x10325476
  for chunk in List.range (msg.size / 64) do
    let base := chunk * 64
    let m : Array UInt32 := (Array.range 16).map fun i =>
      let j := base + i * 4
      msg[j]!.toUInt32 ||| (msg[j+1]!.toUInt32 <<< 8) |||
      (msg[j+2]!.toUInt32 <<< 16) ||| (msg[j+3]!.toUInt32 <<< 24)
    let mut a := a0; let mut b := b0; let mut c := c0; let mut d := d0
    for i in List.range 64 do
      let (f, g) : UInt32 × Nat :=
        if i < 16 then ((b &&& c) ||| ((~~~b) &&& d), i)
        else if i < 32 then ((d &&& b) ||| ((~~~d) &&& c), (5 * i + 1) % 16)
        else if i < 48 then (b ^^^ c ^^^ d, (3 * i + 5) % 16)
        else (c ^^^ (b ||| ~~~d), (7 * i) % 16)
      let tmp := d
      d := c
      c := b
      b := b + rotl (a + f + md5K[i]! + m[g]!) md5S[i]!
      a := tmp
    a0 := a0 + a; b0 := b0 + b; c0 := c0 + c; d0 := d0 + d
  return hex32le a0 ++ hex32le b0 ++ hex32le c0 ++ hex32le d0

/-! ## 已知向量定理 -/

theorem sha256_empty :
    sha256Hex ByteArray.empty =
    "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855" := by
  native_decide

theorem md5_abc :
    md5Hex "abc".toUTF8 = "900150983cd24fb0d6963f7d28e17f72" := by
  native_decide

end Tools
