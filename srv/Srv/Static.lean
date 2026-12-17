import Fs.Stat
import Srv.Http
import Std.Data.HashMap

/-! # Srv.Static — 靜態檔案 handler（leanux v0.2.5）
    sendfile 零拷貝（Response.body = .file，Server 層送出）、
    ETag/If-None-Match、Last-Modified/If-Modified-Since、Range、MIME 表。
    路徑穿越防護：%XX 解碼後拒絕 `..` 區段。
    v0.5：stat 結果快取（path→FileInfo，1 秒 TTL；比照 nginx open_file_cache，
    TTL 內檔案修改可能回舊 size/ETag，換取免 stat syscall）。
    Server 層另有 fd 快取，兩者合計熱路徑零 open/stat。 -/
namespace Srv

/-- 副檔名 → MIME。 -/
def mimeOf (path : String) : String :=
  let ext := ((path.splitOn ".").getLast?.getD "").toLower
  match ext with
  | "html" | "htm" => "text/html; charset=utf-8"
  | "css" => "text/css; charset=utf-8"
  | "js" | "mjs" => "text/javascript; charset=utf-8"
  | "json" => "application/json"
  | "txt" | "md" => "text/plain; charset=utf-8"
  | "png" => "image/png" | "jpg" | "jpeg" => "image/jpeg"
  | "gif" => "image/gif" | "svg" => "image/svg+xml"
  | "ico" => "image/x-icon" | "pdf" => "application/pdf"
  | "wasm" => "application/wasm" | "xml" => "application/xml"
  | "gz" => "application/gzip" | "zip" => "application/zip"
  | "mp4" => "video/mp4" | "mp3" => "audio/mpeg"
  | _ => "application/octet-stream"

private def hexVal (c : Char) : Option Nat :=
  if '0' <= c && c <= '9' then some (c.toNat - '0'.toNat)
  else if 'a' <= c && c <= 'f' then some (c.toNat - 'a'.toNat + 10)
  else if 'A' <= c && c <= 'F' then some (c.toNat - 'A'.toNat + 10)
  else none

/-- URL %XX 解碼（+ 不轉空白，路徑語意）。 -/
def urlDecode (s : String) : String := Id.run do
  let cs := s.toList.toArray
  let mut out : ByteArray := ByteArray.empty
  let mut i := 0
  while i < cs.size do
    if cs[i]! == '%' && i + 2 < cs.size then
      match hexVal cs[i + 1]!, hexVal cs[i + 2]! with
      | some hi, some lo =>
        out := out.push (UInt8.ofNat (hi * 16 + lo))
        i := i + 3
      | _, _ => out := out ++ (String.singleton cs[i]!).toUTF8; i := i + 1
    else
      out := out ++ (String.singleton cs[i]!).toUTF8
      i := i + 1
  return (String.fromUTF8? out).getD s

/-! ## HTTP 日期（IMF-fixdate）格式化與解析 -/

private def weekdayNames : Array String :=
  #["Thu", "Fri", "Sat", "Sun", "Mon", "Tue", "Wed"]  -- epoch 1970-01-01 = Thu
private def monthNames : Array String :=
  #["Jan", "Feb", "Mar", "Apr", "May", "Jun",
    "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]

/-- civil from days（Howard Hinnant 演算法）：days since epoch → (y, m, d)。 -/
def civilFromDays (z0 : Int) : Int × Nat × Nat :=
  let z := z0 + 719468
  let era := (if z >= 0 then z else z - 146096) / 146097
  let doe := (z - era * 146097).toNat
  let yoe := (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365
  let y := yoe + era.toNat * 400
  let doy := doe - (365 * yoe + yoe / 4 - yoe / 100)
  let mp := (5 * doy + 2) / 153
  let d := doy - (153 * mp + 2) / 5 + 1
  let m := if mp < 10 then mp + 3 else mp - 9
  (if m <= 2 then (y : Int) + 1 else (y : Int), m, d)

/-- days from civil：(y, m, d) → days since epoch。 -/
def daysFromCivil (y0 : Int) (m d : Nat) : Int :=
  let y := if m <= 2 then y0 - 1 else y0
  let era := (if y >= 0 then y else y - 399) / 400
  let yoe := (y - era * 400).toNat
  let mp := if m > 2 then m - 3 else m + 9
  let doy := (153 * mp + 2) / 5 + d - 1
  let doe := yoe * 365 + yoe / 4 - yoe / 100 + doy
  era * 146097 + doe - 719468

private def pad2 (n : Nat) : String :=
  if n < 10 then s!"0{n}" else s!"{n}"

/-- Unix 秒 → "Sun, 06 Nov 1994 08:49:37 GMT"。 -/
def formatHttpDate (epochSec : Int) : String :=
  let days := epochSec / 86400
  let secs := (epochSec % 86400).toNat
  let (y, m, d) := civilFromDays days
  let wd := weekdayNames[(days % 7).toNat]!
  let mon := monthNames[m - 1]!
  s!"{wd}, {pad2 d} {mon} {y} {pad2 (secs / 3600)}:{pad2 (secs % 3600 / 60)}:{pad2 (secs % 60)} GMT"

/-- IMF-fixdate → Unix 秒（格式不符回 none）。 -/
def parseHttpDate (s : String) : Option Int := do
  -- "Sun, 06 Nov 1994 08:49:37 GMT"
  let parts := (trimWs s).splitOn " "
  match parts with
  | [_, dStr, monStr, yStr, timeStr, _] =>
    let d ← dStr.toNat?
    let y ← yStr.toInt?
    let m ← (monthNames.findIdx? (· == monStr)).map (· + 1)
    match timeStr.splitOn ":" with
    | [hStr, miStr, sStr] =>
      let h ← hStr.toNat?
      let mi ← miStr.toNat?
      let sec ← sStr.toNat?
      return daysFromCivil y m d * 86400 + h * 3600 + mi * 60 + sec
    | _ => none
  | _ => none

/-- Range header 解析：bytes=a-b / a- / -n → (offset, count)；無效 none。 -/
def parseRange (v : String) (size : Nat) : Option (Nat × Nat) := do
  let spec := trimWs v
  if !spec.startsWith "bytes=" then none
  let range := trimWs (spec.drop 6).toString
  match range.splitOn "-" with
  | [aStr, bStr] =>
    let aStr := trimWs aStr
    let bStr := trimWs bStr
    if aStr.isEmpty then
      -- suffix：最後 n bytes
      let n ← bStr.toNat?
      if n == 0 || size == 0 then none
      else
        let count := min n size
        return (size - count, count)
    else
      let a ← aStr.toNat?
      if a >= size then none
      else if bStr.isEmpty then return (a, size - a)
      else
        let b ← bStr.toNat?
        if b < a then none
        else return (a, min (b + 1) size - a)
  | _ => none

private initialize statCacheRef :
    IO.Ref (Std.HashMap String (Fs.FileInfo × Nat)) ← IO.mkRef ∅

/-- stat 快取 TTL（ms）。 -/
def statCacheTtlMs : Nat := 1000

/-- 帶快取的 stat（TTL 內回快取；失敗不入快取）。 -/
private def statCached (path : String) : IO (Option Fs.FileInfo) := do
  let now ← IO.monoMsNow
  let cache ← statCacheRef.get
  match cache[path]? with
  | some (info, ts) =>
    if now - ts < statCacheTtlMs then return some info
  | none => pure ()
  let info? ← try some <$> Fs.stat path catch _ => pure none
  match info? with
  | some info =>
    if cache.size < 1024 then
      statCacheRef.set (cache.insert path (info, now))
    return some info
  | none =>
    statCacheRef.set (cache.erase path)
    return none

/-- 路徑正規化：逐段解析 symlink（相對/絕對目標，深度上限 40），
    回絕對正規路徑；不存在的尾段保留原樣（由呼叫端 stat 判 404）。
    用於防 symlink 逃逸出 static root。 -/
private partial def canonicalize (path : String) (depth : Nat := 0) :
    IO String := do
  let abs ← if path.startsWith "/" then pure path
    else do return (← IO.currentDir).toString ++ "/" ++ path
  let segs := (abs.splitOn "/").filter (fun x => !x.isEmpty && x != ".")
  let mut cur := ""
  let mut rest := segs
  while !rest.isEmpty do
    let seg := rest.head!
    rest := rest.tail!
    if seg == ".." then
      cur := String.intercalate "/" ((cur.splitOn "/").filter (!·.isEmpty)).dropLast
      cur := if cur.isEmpty then "" else "/" ++ cur
    else
      let candidate := cur ++ "/" ++ seg
      let info? ← try some <$> Fs.lstat candidate catch _ => pure none
      match info? with
      | some info =>
        if info.isSymlink && depth < 40 then
          let target ← try Fs.readlink candidate catch _ => pure ""
          if target.isEmpty then cur := candidate
          else
            let joined := if target.startsWith "/" then target
              else cur ++ "/" ++ target
            let suffix := String.intercalate "/" rest
            return ← canonicalize
              (if suffix.isEmpty then joined else joined ++ "/" ++ suffix)
              (depth + 1)
        else cur := candidate
      | none =>
        -- 不存在的尾段：原樣接上後結束（stat 會回 404）
        let suffix := String.intercalate "/" (seg :: rest)
        return if cur.isEmpty then "/" ++ suffix else cur ++ "/" ++ suffix
  return if cur.isEmpty then "/" else cur

/-- 靜態檔案 handler 工廠：root 目錄下對應 URL path。
    目錄 → index.html；不存在 404；穿越路徑 403。 -/
def staticHandler (root : String) : Request → IO Response := fun req => do
  if req.method != "GET" && req.method != "HEAD" then
    return Response.text 405 "405 Method Not Allowed\n"
  let rawPath := (req.target.splitOn "?").headD req.target
  let path := urlDecode rawPath
  -- NUL/控制字元（含 %00 解碼後）一律拒絕（防 C 字串截斷穿越）
  if path.toList.any (fun c => c.toNat < 0x20 || c.toNat == 0x7f) then
    return Response.text 403 "403 Forbidden\n"
  let segments := (path.splitOn "/").filter (fun s => !s.isEmpty && s != ".")
  if segments.any (· == "..") then
    return Response.text 403 "403 Forbidden\n"
  let rel := String.intercalate "/" segments
  let joined := if rel.isEmpty then root else root ++ "/" ++ rel
  -- symlink 逃逸防護：正規化後必須仍在 root 之下
  let canonRoot ← canonicalize root
  let canonFull ← canonicalize joined
  if canonFull != canonRoot &&
      !canonFull.startsWith (canonRoot ++ "/") then
    return Response.text 403 "403 Forbidden\n"
  let mut full := canonFull
  let info? ← statCached full
  match info? with
  | none => return Response.notFound
  | some info =>
    let mut info := info
    if info.isDir then
      full := full ++ "/index.html"
      match ← statCached full with
      | none => return Response.notFound
      | some i => info := i
    if !info.isFile then return Response.notFound
    let size := info.size.toNatClampNeg
    let etag := s!"\"{size}-{info.mtimeSec}\""
    let lastMod := formatHttpDate info.mtimeSec.toInt
    let baseHeaders := [("Content-Type", mimeOf full), ("ETag", etag),
                        ("Last-Modified", lastMod), ("Accept-Ranges", "bytes")]
    -- 條件請求
    let notModified :=
      (match req.header? "if-none-match" with
       | some v => trimWs v == etag || trimWs v == "*"
       | none => false) ||
      (match req.header? "if-modified-since" with
       | some v => (parseHttpDate v).map (!· < info.mtimeSec.toInt) |>.getD false
       | none => false)
    if notModified then
      return { status := 304, headers := baseHeaders, contentLength := some 0 }
    let isHead := req.method == "HEAD"
    match req.header? "range" with
    | some rangeVal =>
      match parseRange rangeVal size with
      | some (offset, count) =>
        return { status := 206,
                 headers := baseHeaders ++
                   [("Content-Range", s!"bytes {offset}-{offset + count - 1}/{size}")],
                 body := if isHead then .bytes ByteArray.empty
                         else .file full offset count,
                 contentLength := some count }
      | none =>
        return { status := 416,
                 headers := [("Content-Range", s!"bytes */{size}")],
                 body := .bytes "416 Range Not Satisfiable\n".toUTF8 }
    | none =>
      return { status := 200, headers := baseHeaders,
               body := if isHead then .bytes ByteArray.empty
                       else .file full 0 size,
               contentLength := some size }

end Srv
