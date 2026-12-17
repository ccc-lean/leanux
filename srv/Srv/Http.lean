/-! # Srv.Http — HTTP/1.1 純 Lean 解析與 response 建構（leanux v0.2.5）
    增量解析：給一塊 buffer，回 needMore / ok（request + 消耗 bytes）/ error，
    支援 keep-alive pipelining（消耗後剩餘 bytes 是下一個 request）。
    body 依 Content-Length 或 Transfer-Encoding: chunked 解碼。 -/
namespace Srv

/-- HTTP request（headers 名稱保留原大小寫，查詢不分大小寫）。 -/
structure Request where
  method : String
  target : String
  version : String
  headers : List (String × String)
  body : ByteArray

/-- response body：記憶體 bytes，或檔案區段（server 以 sendfile 零拷貝送出）。 -/
inductive Body where
  | bytes (data : ByteArray)
  | file (path : String) (offset : Nat) (count : Nat)

/-- HTTP response。contentLength 預設由 body 推得；
    HEAD/304 等需覆寫時設定。 -/
structure Response where
  status : Nat
  headers : List (String × String) := []
  body : Body := .bytes ByteArray.empty
  contentLength : Option Nat := none

/-- 增量解析結果。 -/
inductive ParseResult where
  | needMore
  | ok (req : Request) (consumed : Nat)
  | error (msg : String)

/-- header 查詢（名稱不分大小寫，回第一個）。 -/
def header? (headers : List (String × String)) (name : String) : Option String :=
  match headers with
  | [] => none
  | (k, v) :: rest =>
    if k.toLower == name.toLower then some v else header? rest name

theorem header?_cons_self (k v : String) (hs : List (String × String)) :
    header? ((k, v) :: hs) k = some v := by
  simp [header?]

theorem header?_nil (name : String) : header? [] name = none := rfl

/-- Request 的 header 查詢。 -/
def Request.header? (req : Request) (name : String) : Option String :=
  Srv.header? req.headers name

/-- 子串包含（無 String.containsSubstr，以 splitOn 實作）。 -/
def containsStr (s pat : String) : Bool := (s.splitOn pat).length > 1

/-- 是否 keep-alive：HTTP/1.1 預設開、1.0 預設關，Connection header 覆寫。 -/
def Request.keepAlive (req : Request) : Bool :=
  match req.header? "connection" with
  | some v =>
    let lv := v.toLower
    if containsStr lv "close" then false
    else if containsStr lv "keep-alive" then true
    else req.version == "HTTP/1.1"
  | none => req.version == "HTTP/1.1"

def statusText : Nat → String
  | 200 => "OK" | 201 => "Created" | 204 => "No Content"
  | 206 => "Partial Content" | 301 => "Moved Permanently"
  | 302 => "Found" | 304 => "Not Modified" | 400 => "Bad Request"
  | 403 => "Forbidden" | 404 => "Not Found" | 405 => "Method Not Allowed"
  | 411 => "Length Required" | 413 => "Payload Too Large"
  | 416 => "Range Not Satisfiable" | 500 => "Internal Server Error"
  | 501 => "Not Implemented" | _ => "Status"

/-- 快速建構文字 response。 -/
def Response.text (status : Nat) (s : String)
    (contentType : String := "text/plain; charset=utf-8") : Response :=
  { status, headers := [("Content-Type", contentType)], body := .bytes s.toUTF8 }

def Response.html (s : String) : Response :=
  Response.text 200 s "text/html; charset=utf-8"

def Response.notFound : Response := Response.text 404 "404 Not Found\n"

/-- body 的實際長度（file 為區段長）。 -/
def Body.length : Body → Nat
  | .bytes data => data.size
  | .file _ _ count => count

/-- 渲染 response head（status line + headers + Content-Length + Connection）。
    body 另行送出（bytes 附加、file 走 sendfile）。 -/
def renderHead (resp : Response) (keepAlive : Bool) : ByteArray := Id.run do
  let cl := resp.contentLength.getD resp.body.length
  let mut s := s!"HTTP/1.1 {resp.status} {statusText resp.status}\r\n"
  for (k, v) in resp.headers do
    -- 防 response splitting：header 名/值中的 CR/LF 一律剔除
    let clean := fun (x : String) =>
      String.ofList (x.toList.filter (fun c => c != '\r' && c != '\n'))
    s := s ++ s!"{clean k}: {clean v}\r\n"
  s := s ++ s!"Content-Length: {cl}\r\n"
  s := s ++ (if keepAlive then "Connection: keep-alive\r\n" else "Connection: close\r\n")
  s := s ++ "Server: leanux-srv\r\n\r\n"
  return s.toUTF8

/-- 渲染完整 response（僅 bytes body 有意義；file body 只回 head）。 -/
def renderResponse (resp : Response) (keepAlive : Bool) : ByteArray :=
  match resp.body with
  | .bytes data => renderHead resp keepAlive ++ data
  | .file .. => renderHead resp keepAlive

/-! ## 解析（純函數，ByteArray 操作） -/

/-- 在 buf 中找子串 pat 的起始位置（從 from 起）。 -/
def findSub (buf pat : ByteArray) (startPos : Nat := 0) : Option Nat := Id.run do
  if pat.size == 0 then return some startPos
  let mut i := startPos
  while i + pat.size <= buf.size do
    let mut j := 0
    while j < pat.size && buf.get! (i + j) == pat.get! j do j := j + 1
    if j == pat.size then return some i
    i := i + 1
  return none

/-- 去掉頭尾空白（Lean 4.36 無 String.trim，比照 Proc.Parse）。 -/
def trimWs (s : String) : String :=
  let cs := s.toList
  let cs := cs.dropWhile (fun c => c == ' ' || c == '\t' || c == '\r' || c == '\n')
  let cs := (cs.reverse.dropWhile (fun c => c == ' ' || c == '\t' || c == '\r' || c == '\n')).reverse
  String.ofList cs

/-- 十六進位解析（chunk size）。 -/
def parseHex (s : String) : Option Nat :=
  if s.isEmpty then none
  else s.toList.foldl (fun acc c =>
    match acc with
    | none => none
    | some n =>
      if '0' <= c && c <= '9' then some (n * 16 + (c.toNat - '0'.toNat))
      else if 'a' <= c && c <= 'f' then some (n * 16 + (c.toNat - 'a'.toNat + 10))
      else if 'A' <= c && c <= 'F' then some (n * 16 + (c.toNat - 'A'.toNat + 10))
      else none) (some 0)

/-- 解析 head 區段（不含結尾 CRLFCRLF）：request line + headers。 -/
def parseHead (head : ByteArray) :
    Except String (String × String × String × List (String × String)) := do
  let text ← match String.fromUTF8? head with
    | some t => pure t
    | none => throw "head 不是合法 UTF-8"
  let lines := text.splitOn "\r\n"
  match lines with
  | [] => throw "空 head"
  | reqLine :: headerLines =>
    match reqLine.splitOn " " with
    | [method, target, version] =>
      if version != "HTTP/1.1" && version != "HTTP/1.0" then
        throw s!"版本錯誤：{version}"
      -- method 須為 token、target 不得含控制字元（防走私/注入）
      let isTokenChar := fun (c : Char) =>
        c.isAlphanum || "!#$%&'*+-.^_`|~".toList.contains c
      if method.isEmpty || !method.toList.all isTokenChar then
        throw s!"method 格式錯誤：{method}"
      if target.isEmpty || target.toList.any (fun c => c.toNat < 0x21 || c.toNat == 0x7f) then
        throw "target 格式錯誤"
      let mut headers : List (String × String) := []
      for line in headerLines do
        if line.isEmpty then continue
        -- obs-fold（行首空白續行）與無冒號行一律拒絕（請求走私防護）
        if line.startsWith " " || line.startsWith "\t" then
          throw "header obs-fold 不接受"
        match line.splitOn ":" with
        | k :: v0 :: rest =>
          if k.isEmpty || !k.toList.all isTokenChar then
            throw s!"header 名格式錯誤：{k}"
          let v := trimWs (String.intercalate ":" (v0 :: rest))
          if v.toList.any (fun c => (c.toNat < 0x20 && c != '\t') || c.toNat == 0x7f) then
            throw "header 值含控制字元"
          headers := headers ++ [(k, v)]
        | _ => throw s!"header 行格式錯誤：{line}"
      return (method, target, version, headers)
    | _ => throw s!"request line 格式錯誤：{reqLine}"

/-- chunked body 解碼：回 ok（body, 消耗）/ needMore / error。 -/
def decodeChunked (buf : ByteArray) (start : Nat)
    (maxBodyBytes : Nat := 16777216) :
    Except String (Option (ByteArray × Nat)) := Id.run do
  let mut pos := start
  let mut acc := ByteArray.empty
  while true do
    -- chunk-size 行
    match findSub buf "\r\n".toUTF8 pos with
    | none =>
      if buf.size - pos > 8192 then return .error "chunk size 行過長"
      return .ok none
    | some eol =>
      if eol - pos > 8192 then return .error "chunk size 行過長"
      let sizeStr := match String.fromUTF8? (buf.extract pos eol) with
        | some t => trimWs t
        | none => ""  -- 非 UTF-8 → parseHex 失敗回 error（不 panic）
      -- 去掉 chunk extension（; 之後）
      let sizeStr := (sizeStr.splitOn ";").headD sizeStr
      let size? := parseHex sizeStr
      match size? with
      | none => return .error s!"chunk size 格式錯誤：{sizeStr}"
      | some 0 =>
        -- 結尾：trailer headers 直到空行（簡化：找 CRLFCRLF 或單 CRLF）
        let after := eol + 2
        if buf.size >= after + 2 && buf.extract after (after + 2) == "\r\n".toUTF8 then
          return .ok (some (acc, after + 2 - start))
        match findSub buf "\r\n\r\n".toUTF8 after with
        | some t => return .ok (some (acc, t + 4 - start))
        | none =>
          if buf.size - after > 8192 then return .error "chunked trailer 過長"
          return .ok none
      | some size =>
        -- 累積 body 上限在解碼途中就檢查（防無限 chunk 撐爆記憶體）
        if acc.size + size > maxBodyBytes then return .error "body 過大"
        let dataStart := eol + 2
        if buf.size < dataStart + size + 2 then return .ok none
        if buf.extract (dataStart + size) (dataStart + size + 2) != "\r\n".toUTF8 then
          return .error "chunk 資料後缺 CRLF"
        acc := acc ++ buf.extract dataStart (dataStart + size)
        pos := dataStart + size + 2
  return .ok none

/-- 增量解析一個 request。
    maxHeaderBytes/maxBodyBytes 超限回 error（server 回 413/400 後關閉）。 -/
def parseRequest (buf : ByteArray) (maxHeaderBytes : Nat := 65536)
    (maxBodyBytes : Nat := 16777216) : ParseResult :=
  -- 總緩衝上限：header+body+pipelining 餘量，防 needMore 無限累積
  if buf.size > maxHeaderBytes + maxBodyBytes + 65536 then .error "request 過大"
  else match findSub buf "\r\n\r\n".toUTF8 with
  | none =>
    if buf.size > maxHeaderBytes then .error "header 過大" else .needMore
  | some headEnd =>
    if headEnd > maxHeaderBytes then .error "header 過大"
    else
      match parseHead (buf.extract 0 headEnd) with
      | .error msg => .error msg
      | .ok (method, target, version, headers) =>
        let bodyStart := headEnd + 4
        let req0 : Request := ⟨method, target, version, headers, ByteArray.empty⟩
        -- 請求走私防護：CL 與 TE 不得同時出現、CL 不得重複、
        -- TE 只接受恰好 "chunked"（含混淆寫法一律拒絕）
        let cls := headers.filter (fun kv => kv.1.toLower == "content-length")
        let tes := headers.filter (fun kv => kv.1.toLower == "transfer-encoding")
        if cls.length > 1 then .error "重複 Content-Length"
        else if !cls.isEmpty && !tes.isEmpty then
          .error "Content-Length 與 Transfer-Encoding 同時出現"
        else if tes.length > 1 then .error "重複 Transfer-Encoding"
        else if tes.any (fun kv => (trimWs kv.2).toLower != "chunked") then
          .error "不支援的 Transfer-Encoding"
        else
        let isChunked := !tes.isEmpty
        if isChunked then
          match decodeChunked buf bodyStart maxBodyBytes with
          | .error msg => .error msg
          | .ok none => .needMore
          | .ok (some (body, consumed)) =>
            if body.size > maxBodyBytes then .error "body 過大"
            else .ok { req0 with body } (bodyStart + consumed)
        else
          match req0.header? "content-length" with
          | none => .ok req0 bodyStart
          | some clStr =>
            match (if (trimWs clStr).toList.all Char.isDigit &&
                      !(trimWs clStr).isEmpty
                   then (trimWs clStr).toNat? else none) with
            | none => .error s!"Content-Length 格式錯誤：{clStr}"
            | some cl =>
              if cl > maxBodyBytes then .error "body 過大"
              else if buf.size < bodyStart + cl then .needMore
              else
                .ok { req0 with body := buf.extract bodyStart (bodyStart + cl) }
                  (bodyStart + cl)

end Srv
