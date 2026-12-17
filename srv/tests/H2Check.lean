import Srv.H2

/-! H2Check：frame/HPACK 固定樣本（RFC 7541 附錄 C 向量）+ serve 冒煙模式。
    `h2check serve <port>` 起 h2c server 供 nghttp/python h2/h2load 驗證。 -/
open Srv Srv.H2

def hexBytes (s : String) : ByteArray := Id.run do
  let cs := s.toList.filter (fun c => c != ' ')
  let mut out := ByteArray.empty
  let mut i := 0
  while i + 1 < cs.length do
    let hi := (parseHex (String.ofList [cs[i]!])).getD 0
    let lo := (parseHex (String.ofList [cs[i + 1]!])).getD 0
    out := out.push (hi * 16 + lo).toUInt8
    i := i + 2
  return out

def fieldsEq (a b : List (String × String)) : Bool := a == b

def main (args : List String) : IO UInt32 := do
  match args with
  | "serve" :: portStr :: _ =>
    let port := portStr.toNat?.getD 18080
    IO.println s!"h2c listening {port}"
    let _ ← serveH2c port (fun req => do
      if req.target == "/echo" then
        return { status := 200, headers := [("content-type", "text/plain")],
                 body := .bytes req.body }
      else if req.target == "/big" then
        return Response.text 200 (String.ofList (List.replicate 200000 'x'))
      else
        return Response.text 200 s!"hello h2 {req.method} {req.target}\n")
    return 0
  | _ =>
    let passedRef ← IO.mkRef 0
    let failedRef ← IO.mkRef 0
    let check (name : String) (cond : Bool) : IO Unit := do
      if cond then
        passedRef.modify (· + 1)
        IO.println s!"PASS {name}"
      else
        failedRef.modify (· + 1)
        IO.println s!"FAIL {name}"
    -- frame 往返
    let f : Frame := ⟨frameHeaders, flagEndHeaders ||| flagEndStream, 3, hexBytes "828684"⟩
    match parseFrame (renderFrame f) with
    | some (g, n) =>
      check "frame roundtrip" (g.typ == 1 && g.flags == 5 && g.streamId == 3
        && g.payload == f.payload && n == 12)
    | none => check "frame roundtrip" false
    check "frame incomplete" ((parseFrame (hexBytes "0000050105")).isNone)
    check "preface" (clientPreface.size == 24)
    -- HPACK int（RFC 7541 C.1：1337 以 5-bit prefix = 1f 9a 0a）
    check "hpack int encode 1337" (encodeInt 5 1337 == hexBytes "1f9a0a")
    check "hpack int decode 1337"
      ((decodeInt (hexBytes "1f9a0a") 0 5).toOption == some (1337, 3))
    check "hpack int decode 10"
      ((decodeInt (hexBytes "0a") 0 5).toOption == some (10, 1))
    -- RFC 7541 C.3.1（無 Huffman，第一請求）
    let req1 := [(":method", "GET"), (":scheme", "http"), (":path", "/"),
      (":authority", "www.example.com")]
    match decodeHeaderBlock {} (hexBytes "828684410f7777772e6578616d706c652e636f6d") with
    | .ok (fields, d) =>
      check "RFC C.3.1 fields" (fieldsEq fields req1)
      check "RFC C.3.1 dyn size 57" (d.dynSize == 57 && d.dyn.size == 1)
      -- C.3.2（第二請求，indexed 62 + cache-control）
      match decodeHeaderBlock d (hexBytes "828684be5886a8eb10649cbf") with
      | .ok (fields2, d2) =>
        check "RFC C.3.2 fields" (fieldsEq fields2
          (req1 ++ [("cache-control", "no-cache")]))
        check "RFC C.3.2 dyn size 110" (d2.dynSize == 110)
        -- C.3.3（第三請求）
        match decodeHeaderBlock d2
            (hexBytes "828785bf400a637573746f6d2d6b65790c637573746f6d2d76616c7565") with
        | .ok (fields3, _) =>
          check "RFC C.3.3 fields" (fieldsEq fields3
            [(":method", "GET"), (":scheme", "https"), (":path", "/index.html"),
             (":authority", "www.example.com"), ("custom-key", "custom-value")])
        | .error e => check s!"RFC C.3.3 ({e})" false
      | .error e => check s!"RFC C.3.2 ({e})" false
    | .error e => check s!"RFC C.3.1 ({e})" false
    -- RFC 7541 C.4.1（Huffman，第一請求）
    match decodeHeaderBlock {} (hexBytes "828684418cf1e3c2e5f23a6ba0ab90f4ff") with
    | .ok (fields, d) =>
      check "RFC C.4.1 huffman fields" (fieldsEq fields req1)
      match decodeHeaderBlock d (hexBytes "828684be5886a8eb10649cbf") with
      | .ok (fields2, d2) =>
        check "RFC C.4.2 fields" (fieldsEq fields2 (req1 ++ [("cache-control", "no-cache")]))
        match decodeHeaderBlock d2
            (hexBytes "828785bf408825a849e95ba97d7f8925a849e95bb8e8b4bf") with
        | .ok (fields3, _) =>
          check "RFC C.4.3 huffman fields" (fieldsEq fields3
            [(":method", "GET"), (":scheme", "https"), (":path", "/index.html"),
             (":authority", "www.example.com"), ("custom-key", "custom-value")])
        | .error e => check s!"RFC C.4.3 ({e})" false
      | .error e => check s!"RFC C.4.2 ({e})" false
    | .error e => check s!"RFC C.4.1 ({e})" false
    -- RFC 7541 C.6.1（Huffman 回應，動態表上限 256 需先調整：用預設 4096 亦可解）
    match decodeHeaderBlock {} (hexBytes
        "488264025885aec3771a4b6196d07abe941054d444a8200595040b8166e082a62d1bff6e919d29ad171863c78f0b97c8e9ae82ae43d3") with
    | .ok (fields, _) =>
      check "RFC C.6.1 response fields" (fieldsEq fields
        [(":status", "302"), ("cache-control", "private"),
         ("date", "Mon, 21 Oct 2013 20:13:21 GMT"),
         ("location", "https://www.example.com")])
    | .error e => check s!"RFC C.6.1 ({e})" false
    -- Huffman 直接解碼：www.example.com = f1e3 c2e5 f23a 6ba0 ab90 f4ff
    check "huffman www.example.com"
      ((huffmanDecode (hexBytes "f1e3c2e5f23a6ba0ab90f4ff")).toOption
        == some "www.example.com".toUTF8)
    check "huffman bad padding"
      ((huffmanDecode (hexBytes "f1e3c2")).isOk == false)
    -- 回應編碼往返（literal + indexed status）
    let respFields := [(":status", "200"), ("content-type", "text/plain"),
      ("content-length", "5"), ("x-custom", "v1")]
    match decodeHeaderBlock {} (encodeHeaderBlock respFields) with
    | .ok (fields, _) => check "encode/decode roundtrip" (fieldsEq fields respFields)
    | .error e => check s!"encode/decode roundtrip ({e})" false
    -- fieldsToRequest
    let req := fieldsToRequest req1 ByteArray.empty
    check "fieldsToRequest" (req.method == "GET" && req.target == "/"
      && req.version == "HTTP/2" && req.header? "host" == some "www.example.com")
    -- 動態表逐出
    let d := ({} : Decoder).setMaxSize 64 |>.insert "a" "b" |>.insert "c" "d"
    check "dyn eviction" (d.dyn.size == 1 && d.dyn[0]! == ("c", "d"))
    let passed ← passedRef.get
    let failed ← failedRef.get
    IO.println s!"{passed}/{passed + failed} passed"
    return if failed == 0 then 0 else 1
