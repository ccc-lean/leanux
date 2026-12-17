import Web

/-! 檔案上傳範例（v0.9）：multipart/form-data 解析。
    執行：./upload [port]，瀏覽器開首頁選檔上傳；
    或 curl -F file=@README.md http://127.0.0.1:8080/upload -/

def indexHtml : String :=
  "<h1>上傳</h1><form method=\"post\" action=\"/upload\" " ++
  "enctype=\"multipart/form-data\">" ++
  "<input type=\"file\" name=\"file\"><input name=\"note\">" ++
  "<button>送出</button></form>"

def app : Web.App := Web.router [
  Web.get "/" fun _ => return Web.html indexHtml,
  Web.post "/upload" fun req => do
    match req.file? "file" with
    | some part =>
      let note := ((req.multipart.find? (·.name == "note")).map
        Web.Part.text).getD ""
      return Web.json (.obj [
        ("filename", .str (part.filename.getD "")),
        ("contentType", .str part.contentType),
        ("size", .num (toString part.data.size)),
        ("note", .str note)])
    | none =>
      return Web.status 400 (Web.json (.obj [("error", .str "file field required")]))
]

def main (args : List String) : IO Unit :=
  Web.serve ((args.head?.bind (·.toNat?)).getD 8080) app
