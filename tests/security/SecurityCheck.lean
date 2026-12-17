import Srv.Http
import Srv.Static
import Srv.Cache
import Srv.H2
import Web.Core
import Web.Crypto
import Fs.Stat

/-! # SecurityCheck — 安全稽核回歸測試（leanux v1.0）
    覆蓋：路徑穿越變體、請求走私、資源上限、HPACK bomb、
    cookie 屬性/注入、session fixation、JWT alg、response splitting。
    執行：`sh tests/security/run.sh`（編譯連結，因 static 需 Fs shim）。 -/

def check (name : String) (cond : Bool) : IO Bool := do
  IO.println s!"{if cond then "PASS" else "FAIL"} {name}"
  return cond

def isErr (r : Srv.ParseResult) : Bool :=
  match r with | .error _ => true | _ => false

def isOk (r : Srv.ParseResult) : Bool :=
  match r with | .ok _ _ => true | _ => false

def main : IO UInt32 := do
  let resultsRef ← IO.mkRef ([] : List Bool)
  let add := fun (b : Bool) => resultsRef.modify (b :: ·)

  -- ── 請求走私 / HTTP 解析嚴格化 ──
  add (← check "CL+TE 同時出現拒絕" (isErr (Srv.parseRequest
    "POST / HTTP/1.1\r\nContent-Length: 5\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n".toUTF8)))
  add (← check "重複 CL 拒絕" (isErr (Srv.parseRequest
    "POST / HTTP/1.1\r\nContent-Length: 5\r\nContent-Length: 6\r\n\r\nhello!".toUTF8)))
  add (← check "TE 非 chunked 拒絕" (isErr (Srv.parseRequest
    "POST / HTTP/1.1\r\nTransfer-Encoding: gzip\r\n\r\n".toUTF8)))
  add (← check "TE 混淆寫法拒絕" (isErr (Srv.parseRequest
    "POST / HTTP/1.1\r\nTransfer-Encoding: chunked \r\nContent-Length: 0\r\n\r\n".toUTF8)))
  add (← check "obs-fold 拒絕" (isErr (Srv.parseRequest
    "GET / HTTP/1.1\r\nHost: x\r\n folded\r\n\r\n".toUTF8)))
  add (← check "無冒號 header 拒絕" (isErr (Srv.parseRequest
    "GET / HTTP/1.1\r\nBadHeaderLine\r\n\r\n".toUTF8)))
  add (← check "空白前冒號拒絕" (isErr (Srv.parseRequest
    "GET / HTTP/1.1\r\nHost : x\r\n\r\n".toUTF8)))
  add (← check "壞版本拒絕" (isErr (Srv.parseRequest
    "GET / HTTP/9.9\r\nHost: x\r\n\r\n".toUTF8)))
  add (← check "CL 非數字拒絕" (isErr (Srv.parseRequest
    "POST / HTTP/1.1\r\nContent-Length: 5x\r\n\r\nhello".toUTF8)))
  add (← check "正常 chunked 通過" (isOk (Srv.parseRequest
    "POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\n\r\n".toUTF8)))
  add (← check "chunked 超 body 上限拒絕" (isErr (Srv.parseRequest
    "POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n5\r\nworld\r\n0\r\n\r\n".toUTF8
    65536 8)))
  add (← check "chunk 資料後缺 CRLF 拒絕" (isErr (Srv.parseRequest
    "POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhelloXX0\r\n\r\n".toUTF8)))
  add (← check "header 過大拒絕" (isErr (Srv.parseRequest
    ("GET / HTTP/1.1\r\nX: " ++ String.ofList (List.replicate 70000 'a') ++
     "\r\n\r\n").toUTF8)))
  add (← check "正常 GET 通過" (isOk (Srv.parseRequest
    "GET /a?b=c HTTP/1.1\r\nHost: x\r\n\r\n".toUTF8)))

  -- response splitting：header 值 CR/LF 剔除
  let resp : Srv.Response :=
    { status := 200, headers := [("X-Test", "a\r\nInjected: 1")] }
  let rendered := String.fromUTF8! (Srv.renderHead resp true)
  add (← check "response splitting 剔除"
    (!(rendered.splitOn "\r\nInjected").length > 1))

  -- ── RESP 上限 ──
  let respErr := fun (b : ByteArray) =>
    match Srv.Cache.parse b with | .error _ => true | _ => false
  add (← check "RESP bulk 宣告過大拒絕"
    (respErr "$999999999\r\n".toUTF8))
  add (← check "RESP array 宣告過大拒絕（不迴圈）"
    (respErr "*999999999\r\n".toUTF8))
  add (← check "RESP bulk 負長度拒絕" (respErr "$-2\r\n".toUTF8))
  add (← check "RESP simple 非 UTF-8 拒絕不 panic"
    (respErr (ByteArray.mk #[43, 0xff, 0xfe, 13, 10])))
  add (← check "RESP 正常通過"
    (match Srv.Cache.parse "*1\r\n$4\r\nPING\r\n".toUTF8 with
     | .ok _ _ => true | _ => false))

  -- ── HPACK bomb ──
  let bomb := ByteArray.mk (Array.replicate 2000 0x82)
  add (← check "HPACK header list 上限"
    (match Srv.H2.decodeHeaderBlock {} bomb with
     | .error _ => true | .ok _ => false))
  add (← check "HPACK 正常通過"
    (match Srv.H2.decodeHeaderBlock {} (ByteArray.mk #[0x82, 0x84, 0x86]) with
     | .ok (fields, _) => fields.length == 3 | .error _ => false))

  -- H2 宣告 frame 過大立即關閉
  let sentRef ← IO.mkRef ByteArray.empty
  let conn : Srv.H2.Conn :=
    { sendFn := fun d => sentRef.modify (· ++ d), prefaceDone := true }
  let bigFrame := ByteArray.mk #[0x0f, 0xff, 0xff, 0x0, 0x0, 0, 0, 0, 1]
  let (_, closed) ← Srv.H2.processBuffer { conn with buf := bigFrame }
    (fun _ => pure (Srv.Response.text 200 "ok"))
  add (← check "H2 宣告 frame 過大關閉" closed)

  -- ── 路徑穿越（真實檔案 + symlink） ──
  let base := "/tmp/leanux-sec-test"
  let _ ← IO.Process.output { cmd := "rm", args := #["-rf", base] }
  let _ ← IO.Process.output { cmd := "mkdir", args := #["-p", base ++ "/root/sub"] }
  IO.FS.writeFile (base ++ "/secret.txt") "SECRET"
  IO.FS.writeFile (base ++ "/root/hello.txt") "hello"
  IO.FS.writeFile (base ++ "/root/sub/inner.txt") "inner"
  let _ ← IO.Process.output
    { cmd := "ln", args := #["-s", "../secret.txt", base ++ "/root/escape.txt"] }
  let _ ← IO.Process.output
    { cmd := "ln", args := #["-s", "..", base ++ "/root/escape-dir"] }
  let handler := Srv.staticHandler (base ++ "/root")
  let get := fun (target : String) => handler
    { method := "GET", target, version := "HTTP/1.1", headers := [],
      body := ByteArray.empty }
  add (← check "static 正常檔案 200" ((← get "/hello.txt").status == 200))
  add (← check "static 子目錄 200" ((← get "/sub/inner.txt").status == 200))
  add (← check "static ../ 穿越 403" ((← get "/../secret.txt").status == 403))
  add (← check "static %2e%2e 穿越 403"
    ((← get "/%2e%2e/secret.txt").status == 403))
  add (← check "static ..%2f 穿越 403"
    ((← get "/..%2fsecret.txt").status == 403))
  add (← check "static %2e%2e%2f 穿越 403"
    ((← get "/%2e%2e%2fsecret.txt").status == 403))
  add (← check "static 雙重編碼不穿越（404）"
    ((← get "/%252e%252e/secret.txt").status == 404))
  add (← check "static %00 拒絕 403" ((← get "/hello.txt%00").status == 403))
  add (← check "static symlink 檔案逃逸 403"
    ((← get "/escape.txt").status == 403))
  add (← check "static symlink 目錄逃逸 403"
    ((← get "/escape-dir/secret.txt").status == 403))
  add (← check "static 不存在 404" ((← get "/nope.txt").status == 404))

  -- ── cookie 屬性 / 注入 ──
  let cresp := (Web.text "ok").withCookie "sid" "abc"
  let cookieVal := (Srv.header? cresp.headers "Set-Cookie").getD ""
  add (← check "cookie HttpOnly+SameSite"
    (Srv.containsStr cookieVal "HttpOnly" &&
     Srv.containsStr cookieVal "SameSite=Lax"))
  let iresp := (Web.text "ok").withCookie "sid" "x; Path=/evil\r\nInjected: 1"
  let ival := (Srv.header? iresp.headers "Set-Cookie").getD ""
  add (← check "cookie 注入剔除"
    (!(Srv.containsStr ival "Injected: 1") || !(Srv.containsStr ival "\r")))

  -- ── session fixation ──
  let mw ← Web.session
  let app : Web.App := mw (fun req => do
    match ← req.session.get "user" with
    | some u => return Web.text ("user=" ++ u)
    | none => do
      req.session.set "user" "alice"
      return Web.text "set")
  let mkReq : String → Web.Request := fun cookie =>
    { method := "GET", path := "/",
      cookies := if cookie.isEmpty then [] else [("sid", cookie)] }
  let r1 ← app (mkReq "sattackercontrolled123456")
  let issued := (Srv.header? r1.headers "Set-Cookie").getD ""
  add (← check "session fixation：未知 sid 重新發放"
    (Srv.containsStr issued "sid=s" &&
     !Srv.containsStr issued "sattackercontrolled"))
  -- 取出新 sid，第二請求應讀到 alice
  let sidVal := ((issued.splitOn ";").headD "").splitOn "=" |>.getLast?.getD ""
  let r2 ← app (mkReq sidVal)
  let body2 := match r2.body with
    | .bytes b => String.fromUTF8! b | .file .. => ""
  add (← check "session 往返讀到資料" (body2 == "user=alice"))
  add (← check "session sid 夠長（urandom hex）" (sidVal.length >= 33))

  -- ── JWT ──
  let tok := Web.jwtSign "secret" (.obj [("sub", .str "alice")])
  add (← check "JWT 正常驗證" (Web.jwtVerify "secret" tok).isSome)
  add (← check "JWT 錯密鑰拒絕" (Web.jwtVerify "wrong" tok).isNone)
  let noneTok := Web.base64UrlEncode "{\"alg\":\"none\"}".toUTF8 ++ "." ++
    Web.base64UrlEncode "{\"sub\":\"mallory\"}".toUTF8 ++ "."
  add (← check "JWT alg=none 拒絕" (Web.jwtVerify "secret" noneTok).isNone)

  let results ← resultsRef.get
  let passed := results.filter id |>.length
  IO.println s!"SecurityCheck {passed}/{results.length} passed"
  return if passed == results.length then 0 else 1
