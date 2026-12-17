import Web.Core

/-! # Web.Multipart — multipart/form-data 上傳解析（leanux v0.9）
    以原始 bytes 切 boundary，檔案內容不經 UTF-8 解讀。 -/
namespace Web

structure Part where
  name : String
  filename : Option String := none
  contentType : String := ""
  data : ByteArray := ByteArray.empty
deriving Inhabited

def Part.text (p : Part) : String := (String.fromUTF8? p.data).getD ""

/-- 由 Content-Type 取 boundary。 -/
def multipartBoundary (contentType : String) : Option String :=
  ((contentType.splitOn ";").findSome? fun seg =>
    let seg := Srv.trimWs seg
    if seg.startsWith "boundary=" then
      some (Srv.trimWs (String.ofList (seg.toList.drop 9)))
    else none).map fun b =>
      if b.startsWith "\"" && b.endsWith "\"" && b.length >= 2 then
        String.ofList (b.toList.drop 1 |>.dropLast)
      else b

private def findBytes (buf pat : ByteArray) (start : Nat) : Option Nat :=
  Srv.findSub buf pat start

private def headerValue (head key : String) : String :=
  ((head.splitOn "\r\n").findSome? fun line =>
    match line.splitOn ":" with
    | k :: rest =>
      if (Srv.trimWs k).toLower == key then
        some (Srv.trimWs (String.intercalate ":" rest))
      else none
    | [] => none).getD ""

private def dispositionParam (disp key : String) : Option String :=
  (disp.splitOn ";").findSome? fun seg =>
    let seg := Srv.trimWs seg
    if seg.startsWith (key ++ "=\"") && seg.endsWith "\"" then
      some (String.ofList ((seg.toList.drop (key.length + 2)).dropLast))
    else none

/-- 解析 multipart body（boundary 不含前導 --）。格式錯誤回 []。 -/
def parseMultipart (boundary : String) (body : ByteArray) : List Part := Id.run do
  let delim := ("--" ++ boundary).toUTF8
  let mut parts : List Part := []
  let mut pos := match findBytes body delim 0 with
    | some i => i + delim.size
    | none => body.size + 1
  let mut done := false
  while !done && parts.length < 1000 do
    -- delim 後：-- 結束、\r\n 進下一 part
    if body.size >= pos + 2 && body.extract pos (pos + 2) == "--".toUTF8 then
      done := true
    else
      let headStart := if body.size >= pos + 2 &&
          body.extract pos (pos + 2) == "\r\n".toUTF8 then pos + 2 else pos
      match findBytes body "\r\n\r\n".toUTF8 headStart with
      | none => done := true
      | some headEnd =>
        let head := (String.fromUTF8? (body.extract headStart headEnd)).getD ""
        let dataStart := headEnd + 4
        match findBytes body ("\r\n".toUTF8 ++ delim) dataStart with
        | none => done := true
        | some dataEnd =>
          let disp := headerValue head "content-disposition"
          parts := parts ++ [{
            name := (dispositionParam disp "name").getD "",
            filename := dispositionParam disp "filename",
            contentType := headerValue head "content-type",
            data := body.extract dataStart dataEnd }]
          pos := dataEnd + 2 + delim.size
  return parts

/-- request 的 multipart parts（非 multipart 回 []）。 -/
def Request.multipart (req : Request) : List Part :=
  match multipartBoundary (req.header "content-type") with
  | some b => parseMultipart b req.bodyBytes
  | none => []

/-- 取上傳檔案欄位。 -/
def Request.file? (req : Request) (name : String) : Option Part :=
  req.multipart.find? (fun p => p.name == name && p.filename.isSome)

end Web
