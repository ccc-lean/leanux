import Web.Core

/-! # Web.Gzip — gzip 壓縮 middleware（leanux v0.9，zlib shim）
    連結需 web/build/leanux_web_shim.o + -lz（父層整合）。 -/
namespace Web

@[extern "leanux_web_gzip"]
private opaque gzipFF (data : ByteArray) : IO ByteArray

/-- gzip 壓縮（失敗回空）。 -/
def gzipCompress (data : ByteArray) : IO ByteArray := gzipFF data

/-- gzip middleware：Accept-Encoding 含 gzip、body 為 bytes 且達門檻時壓縮，
    加 Content-Encoding: gzip 與 Vary。已壓縮/檔案 body 不處理。 -/
def gzip (minBytes : Nat := 256) : Middleware := fun app req => do
  let resp ← app req
  let accept := (req.header "accept-encoding").toLower
  if !(Srv.containsStr accept "gzip") then return resp
  match resp.body with
  | .file .. => return resp
  | .bytes data =>
    if data.size < minBytes then return resp
    if (Srv.header? resp.headers "content-encoding").isSome then return resp
    let compressed ← gzipCompress data
    if compressed.isEmpty || compressed.size >= data.size then return resp
    let headers := resp.headers.filter
      (fun (k, _) => k.toLower != "content-length")
    return { resp with
      headers := headers ++ [("Content-Encoding", "gzip"),
                             ("Vary", "Accept-Encoding")],
      body := .bytes compressed }

end Web
