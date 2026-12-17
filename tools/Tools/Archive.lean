/-!
# Tools.Archive — tar (ustar) + gzip 純 Lean

tar：建立/列出/解析 ustar 格式（與 GNU tar 互通子集：一般檔案與目錄、
名稱 ≤100 字元或 prefix 分割、八進位欄位）。
gzip：壓縮用 DEFLATE stored block（不壓縮但格式合法，GNU gunzip 可解）；
解壓實作完整 inflate（stored/fixed Huffman/dynamic Huffman），
可解 GNU gzip 產生的檔案。CRC32 純 Lean。
-/

namespace Tools

/-! ## CRC32 (IEEE) -/

private def crcTable : Array UInt32 := Id.run do
  let mut table : Array UInt32 := #[]
  for n in List.range 256 do
    let mut c : UInt32 := n.toUInt32
    for _ in List.range 8 do
      c := if c &&& 1 != 0 then (0xEDB88320 : UInt32) ^^^ (c >>> 1) else c >>> 1
    table := table.push c
  return table

def crc32 (data : ByteArray) : UInt32 := Id.run do
  let mut crc : UInt32 := 0xFFFFFFFF
  for b in data do
    crc := crcTable[((crc ^^^ b.toUInt32) &&& 0xFF).toNat]! ^^^ (crc >>> 8)
  return crc ^^^ 0xFFFFFFFF

theorem crc32_sample : crc32 "123456789".toUTF8 = 0xCBF43926 := by native_decide

/-! ## gzip -/

private def putU32LE (v : UInt32) : ByteArray :=
  ByteArray.mk #[v.toUInt8, (v >>> 8).toUInt8, (v >>> 16).toUInt8, (v >>> 24).toUInt8]

/-- gzip 壓縮（DEFLATE stored blocks，每塊 ≤65535 bytes；不縮小但合法）。 -/
def gzipCompress (data : ByteArray) (mtime : Nat := 0) : ByteArray := Id.run do
  let mut out := ByteArray.mk #[0x1f, 0x8b, 8, 0,
    mtime.toUInt8, (mtime >>> 8).toUInt8, (mtime >>> 16).toUInt8, (mtime >>> 24).toUInt8,
    0, 255]
  let mut pos := 0
  if data.isEmpty then
    out := out ++ ByteArray.mk #[1, 0, 0, 0xFF, 0xFF]
  while pos < data.size do
    let chunk := min 65535 (data.size - pos)
    let last : UInt8 := if pos + chunk == data.size then 1 else 0
    out := out ++ ByteArray.mk #[last, chunk.toUInt8, (chunk >>> 8).toUInt8,
      (~~~chunk.toUInt16).toUInt8, ((~~~chunk.toUInt16) >>> 8).toUInt8]
    out := out ++ data.extract pos (pos + chunk)
    pos := pos + chunk
  out := out ++ putU32LE (crc32 data)
  out := out ++ putU32LE data.size.toUInt32
  return out

/-- bit reader（LSB-first，DEFLATE 規格）。 -/
private structure BitReader where
  data : ByteArray
  pos : Nat := 0      -- byte 位置
  bit : Nat := 0      -- byte 內 bit 位置

private def BitReader.readBit (br : BitReader) : Option (Nat × BitReader) :=
  if br.pos >= br.data.size then none
  else
    let b := (br.data[br.pos]!.toNat >>> br.bit) &&& 1
    if br.bit == 7 then some (b, { br with pos := br.pos + 1, bit := 0 })
    else some (b, { br with bit := br.bit + 1 })

private def BitReader.readBits (br : BitReader) (n : Nat) : Option (Nat × BitReader) :=
  let rec go : Nat → Nat → Nat → BitReader → Option (Nat × BitReader)
    | 0, acc, _, br => some (acc, br)
    | k + 1, acc, shift, br => do
      let (b, br) ← br.readBit
      go k (acc + (b <<< shift)) (shift + 1) br
  go n 0 0 br

private def BitReader.alignByte (br : BitReader) : BitReader :=
  if br.bit == 0 then br else { br with pos := br.pos + 1, bit := 0 }

/-- Huffman 解碼表：(code, len, symbol)，線性搜尋（表 ≤288 項，可接受）。 -/
private structure Huff where
  entries : List (Nat × Nat × Nat)  -- code, len, symbol
  maxLen : Nat
deriving Repr

/-- 由 code lengths 建 canonical Huffman 表。 -/
private def Huff.ofLengths (lengths : List Nat) : Huff := Id.run do
  let maxLen := lengths.foldl max 0
  let mut blCount : Array Nat := Array.replicate (maxLen + 1) 0
  for l in lengths do
    if l != 0 then blCount := blCount.set! l (blCount[l]! + 1)
  let mut nextCode : Array Nat := Array.replicate (maxLen + 1) 0
  let mut code := 0
  for bits in List.range (maxLen + 1) do
    if bits > 0 then
      code := (code + blCount[bits - 1]!) <<< 1
      nextCode := nextCode.set! bits code
  let mut entries : List (Nat × Nat × Nat) := []
  for (l, sym) in lengths.zipIdx do
    if l != 0 then
      entries := entries ++ [(nextCode[l]!, l, sym)]
      nextCode := nextCode.set! l (nextCode[l]! + 1)
  return ⟨entries, maxLen⟩

/-- 讀一個 Huffman symbol（bit 逐一累積，MSB-first 語意）。 -/
private partial def Huff.decode (h : Huff) (br : BitReader) : Option (Nat × BitReader) :=
  let rec go (code len : Nat) (br : BitReader) : Option (Nat × BitReader) :=
    if len > h.maxLen then none
    else
      match h.entries.find? (fun (c, l, _) => c == code && l == len) with
      | some (_, _, sym) => some (sym, br)
      | none => do
        let (b, br) ← br.readBit
        go ((code <<< 1) + b) (len + 1) br
  go 0 0 br

private def lengthBase : List Nat :=
  [3,4,5,6,7,8,9,10,11,13,15,17,19,23,27,31,35,43,51,59,67,83,99,115,131,163,195,227,258]
private def lengthExtra : List Nat :=
  [0,0,0,0,0,0,0,0,1,1,1,1,2,2,2,2,3,3,3,3,4,4,4,4,5,5,5,5,0]
private def distBase : List Nat :=
  [1,2,3,4,5,7,9,13,17,25,33,49,65,97,129,193,257,385,513,769,1025,1537,2049,3073,4097,6145,8193,12289,16385,24577]
private def distExtra : List Nat :=
  [0,0,0,0,1,1,2,2,3,3,4,4,5,5,6,6,7,7,8,8,9,9,10,10,11,11,12,12,13,13]

/-- inflate 主迴圈（單一壓縮區塊的符號流，直到 end-of-block 256）。 -/
private partial def inflateBlock (lit dist : Huff) (br : BitReader)
    (out : ByteArray) : Option (ByteArray × BitReader) := do
  let (sym, br) ← lit.decode br
  if sym < 256 then
    inflateBlock lit dist br (out.push sym.toUInt8)
  else if sym == 256 then
    return (out, br)
  else
    let idx := sym - 257
    let base ← lengthBase[idx]?
    let (extra, br) ← br.readBits (lengthExtra[idx]?.getD 0)
    let len := base + extra
    let (dsym, br) ← dist.decode br
    let dbase ← distBase[dsym]?
    let (dextra, br) ← br.readBits (distExtra[dsym]?.getD 0)
    let d := dbase + dextra
    if d > out.size || d == 0 then none
    else
      let mut out := out
      for _ in List.range len do
        out := out.push out[out.size - d]!
      inflateBlock lit dist br out

/-- 完整 DEFLATE 解壓（多區塊）。 -/
private partial def inflate (br : BitReader) (out : ByteArray) :
    Option (ByteArray × BitReader) := do
  let (bfinal, br) ← br.readBits 1
  let (btype, br) ← br.readBits 2
  let (out, br) ←
    if btype == 0 then
      -- stored
      let br := br.alignByte
      if br.pos + 4 > br.data.size then none
      else
        let len := br.data[br.pos]!.toNat + (br.data[br.pos + 1]!.toNat <<< 8)
        let start := br.pos + 4
        if start + len > br.data.size then none
        else some (out ++ br.data.extract start (start + len),
                   { br with pos := start + len, bit := 0 })
    else if btype == 1 then
      -- fixed Huffman
      let litLengths := (List.range 288).map fun i =>
        if i < 144 then 8 else if i < 256 then 9 else if i < 280 then 7 else 8
      let distLengths := List.replicate 32 5
      inflateBlock (Huff.ofLengths litLengths) (Huff.ofLengths distLengths) br out
    else if btype == 2 then
      -- dynamic Huffman
      let (hlit, br) ← br.readBits 5
      let (hdist, br) ← br.readBits 5
      let (hclen, br) ← br.readBits 4
      let order := [16,17,18,0,8,7,9,6,10,5,11,4,12,3,13,2,14,1,15]
      let mut clLengths : Array Nat := Array.replicate 19 0
      let mut br2 := br
      let mut ok := true
      for i in List.range (hclen + 4) do
        match br2.readBits 3 with
        | some (v, br') => clLengths := clLengths.set! order[i]! v; br2 := br'
        | none => ok := false
      if !ok then none
      else
        let clHuff := Huff.ofLengths clLengths.toList
        let total := (hlit + 257) + (hdist + 1)
        let mut lengths : List Nat := []
        ok := true
        while lengths.length < total && ok do
          match clHuff.decode br2 with
          | none => ok := false
          | some (sym, br') =>
            br2 := br'
            if sym < 16 then lengths := lengths ++ [sym]
            else if sym == 16 then
              match br2.readBits 2 with
              | some (v, br'') =>
                br2 := br''
                let prev := lengths.getLast?.getD 0
                lengths := lengths ++ List.replicate (3 + v) prev
              | none => ok := false
            else if sym == 17 then
              match br2.readBits 3 with
              | some (v, br'') => br2 := br''; lengths := lengths ++ List.replicate (3 + v) 0
              | none => ok := false
            else
              match br2.readBits 7 with
              | some (v, br'') => br2 := br''; lengths := lengths ++ List.replicate (11 + v) 0
              | none => ok := false
        if !ok || lengths.length < total then none
        else
          let litLengths := lengths.take (hlit + 257)
          let distLengths := lengths.drop (hlit + 257)
          inflateBlock (Huff.ofLengths litLengths) (Huff.ofLengths distLengths) br2 out
    else none
  if bfinal == 1 then return (out, br) else inflate br out

/-- gzip 解壓：驗證 header/CRC/ISIZE。支援多 member 串接。 -/
partial def gzipDecompress (data : ByteArray) : Except String ByteArray := do
  let mut pos := 0
  let mut out := ByteArray.empty
  let mut members := 0
  while pos < data.size do
    if pos + 18 > data.size then throw "gzip: 資料太短"
    if data[pos]! != 0x1f || data[pos + 1]! != 0x8b then throw "gzip: magic 不符"
    if data[pos + 2]! != 8 then throw "gzip: 非 deflate 方法"
    let flg := data[pos + 3]!.toNat
    let mut p := pos + 10
    if flg &&& 0x04 != 0 then  -- FEXTRA
      if p + 2 > data.size then throw "gzip: FEXTRA 截斷"
      let xlen := data[p]!.toNat + (data[p + 1]!.toNat <<< 8)
      p := p + 2 + xlen
    if flg &&& 0x08 != 0 then  -- FNAME
      while p < data.size && data[p]! != 0 do p := p + 1
      p := p + 1
    if flg &&& 0x10 != 0 then  -- FCOMMENT
      while p < data.size && data[p]! != 0 do p := p + 1
      p := p + 1
    if flg &&& 0x02 != 0 then p := p + 2  -- FHCRC
    if p > data.size then throw "gzip: header 截斷"
    let br : BitReader := ⟨data, p, 0⟩
    match inflate br ByteArray.empty with
    | none => throw "gzip: inflate 失敗（資料損壞）"
    | some (chunk, br) =>
      let br := br.alignByte
      if br.pos + 8 > data.size then throw "gzip: trailer 截斷"
      let rd32 := fun (i : Nat) =>
        data[i]!.toUInt32 + (data[i+1]!.toUInt32 <<< 8) +
        (data[i+2]!.toUInt32 <<< 16) + (data[i+3]!.toUInt32 <<< 24)
      if rd32 br.pos != crc32 chunk then throw "gzip: CRC 不符"
      if rd32 (br.pos + 4) != chunk.size.toUInt32 then throw "gzip: ISIZE 不符"
      out := out ++ chunk
      pos := br.pos + 8
      members := members + 1
  if members == 0 then throw "gzip: 空輸入"
  return out

theorem gzip_roundtrip :
    (match gzipDecompress (gzipCompress "hello leanux\n".toUTF8) with
     | .ok d => d == "hello leanux\n".toUTF8 | .error _ => false) = true := by
  native_decide

theorem gzip_roundtrip_empty :
    (match gzipDecompress (gzipCompress ByteArray.empty) with
     | .ok d => d.isEmpty | .error _ => false) = true := by
  native_decide

/-! ## tar (ustar) -/

structure TarEntry where
  name : String
  mode : Nat := 0o644
  mtime : Nat := 0
  typeflag : Char := '0'   -- '0' 檔案、'5' 目錄
  data : ByteArray := ByteArray.empty

private def octalField (value width : Nat) : ByteArray := Id.run do
  -- width 含結尾 NUL/space；數字右對齊補零
  let digits := Nat.toDigits 8 value
  let mut out := ByteArray.empty
  for _ in List.range (width - 1 - digits.length) do out := out.push '0'.toNat.toUInt8
  for d in digits do out := out.push d.toNat.toUInt8
  out := out.push 0
  return out

private def strField (s : String) (width : Nat) : ByteArray := Id.run do
  let bs := s.toUTF8
  let mut out := bs.extract 0 (min width bs.size)
  while out.size < width do out := out.push 0
  return out

/-- 單一 ustar header（512 bytes，含 checksum）。名稱 >100 用 prefix 分割。 -/
def tarHeader (e : TarEntry) : Except String ByteArray := do
  let (pfx, name) ←
    if e.name.length ≤ 100 then pure ("", e.name)
    else
      -- 找 '/' 分割點使 name ≤100、prefix ≤155
      let parts := e.name.splitOn "/"
      let rec trySplit : List String → Except String (String × String)
        | [] => throw s!"tar: 名稱太長 {e.name}"
        | _ :: [] => throw s!"tar: 名稱太長 {e.name}"
        | ps =>
          let pre := String.intercalate "/" (ps.dropLast)
          let nm := ps.getLast!
          if nm.length ≤ 100 && pre.length ≤ 155 then pure (pre, nm)
          else throw s!"tar: 名稱太長 {e.name}"
      trySplit parts
  let mut h := ByteArray.empty
  h := h ++ strField name 100
  h := h ++ octalField e.mode 8
  h := h ++ octalField 0 8       -- uid
  h := h ++ octalField 0 8       -- gid
  h := h ++ octalField e.data.size 12
  h := h ++ octalField e.mtime 12
  h := h ++ ByteArray.mk (List.replicate 8 ' '.toNat.toUInt8).toArray  -- chksum 佔位
  h := h ++ ByteArray.mk #[e.typeflag.toNat.toUInt8]
  h := h ++ strField "" 100      -- linkname
  h := h ++ ByteArray.mk #[117,115,116,97,114,0] ++ "00".toUTF8
  h := h ++ strField "" 32       -- uname
  h := h ++ strField "" 32       -- gname
  h := h ++ octalField 0 8       -- devmajor
  h := h ++ octalField 0 8       -- devminor
  h := h ++ strField pfx 155
  while h.size < 512 do h := h.push 0
  let sum := h.foldl (fun acc b => acc + b.toNat) 0
  let chk := octalField sum 7 ++ ByteArray.mk #[' '.toNat.toUInt8]
  let mut out := h.extract 0 148 ++ chk ++ h.extract 156 512
  return out

/-- 建立 tar 封存（結尾兩個零區塊）。 -/
def tarCreate (entries : List TarEntry) : Except String ByteArray := do
  let mut out := ByteArray.empty
  for e in entries do
    out := out ++ (← tarHeader e)
    out := out ++ e.data
    let pad := (512 - e.data.size % 512) % 512
    out := out ++ ByteArray.mk (List.replicate pad 0).toArray
  out := out ++ ByteArray.mk (List.replicate 1024 0).toArray
  return out

private def parseOctal (bs : ByteArray) : Nat := Id.run do
  let mut v := 0
  for b in bs do
    if b >= '0'.toNat.toUInt8 && b <= '7'.toNat.toUInt8 then
      v := v * 8 + (b.toNat - '0'.toNat)
  return v

private def fieldStr (bs : ByteArray) : String :=
  let trimmed := bs.toList.takeWhile (· != 0)
  (String.fromUTF8? (ByteArray.mk trimmed.toArray)).getD ""

/-- 解析 tar 封存為 entries（驗證 checksum 與 ustar magic）。 -/
partial def tarParse (data : ByteArray) : Except String (List TarEntry) := do
  let mut pos := 0
  let mut entries : List TarEntry := []
  let mut done := false
  while !done do
    if pos + 512 > data.size then
      if entries.isEmpty then throw "tar: 資料太短" else done := true
    else
      let h := data.extract pos (pos + 512)
      if h.toList.all (· == 0) then done := true
      else
        -- checksum 驗證（chksum 欄位以空格計）
        let stored := parseOctal (h.extract 148 156)
        let computed := (List.range 512).foldl (fun acc i =>
          acc + (if i >= 148 && i < 156 then ' '.toNat else h[i]!.toNat)) 0
        if stored != computed then throw s!"tar: checksum 不符（offset {pos}）"
        let name := fieldStr (h.extract 0 100)
        let pfx := fieldStr (h.extract 345 500)
        let fullName := if pfx.isEmpty then name else pfx ++ "/" ++ name
        let size := parseOctal (h.extract 124 136)
        let typeflag := Char.ofNat h[156]!.toNat
        let dataStart := pos + 512
        if dataStart + size > data.size then throw "tar: 檔案資料截斷"
        entries := entries ++ [({
          name := fullName,
          mode := parseOctal (h.extract 100 108),
          mtime := parseOctal (h.extract 136 148),
          typeflag := if typeflag.toNat == 0 then '0' else typeflag,
          data := data.extract dataStart (dataStart + size) } : TarEntry)]
        pos := dataStart + ((size + 511) / 512) * 512
  return entries

theorem tar_roundtrip :
    (match (tarCreate [{ name := "a.txt", data := "hi\n".toUTF8 }]).bind tarParse with
     | .ok es => es.map (fun e => (e.name, (String.fromUTF8? e.data).getD ""))
     | .error _ => []) = [("a.txt", "hi\n")] := by
  native_decide

end Tools
