import Srv.UringServer

open Srv Srv.UringServer

/-! UringServerCheck：純狀態機模擬測試（無 io_uring 也能跑全項）
    + 實機模式：
    - `uringservercheck serve <port> [maxRequests]`：起 io_uring HTTP server
      （/hello、/echo POST、其他 404），實機 curl/wrk 驗證用
    - 無參數：模擬測試 + io_uring 可用性探測（擋住只印 SKIP，不算失敗） -/

def check (name : String) (cond : Bool) : IO Bool := do
  IO.println s!"{if cond then "PASS" else "FAIL"} {name}"
  return cond

/-- Action 摘要字串（測試比對用）。 -/
def actTag : Action → String
  | .armAccept m => s!"armAccept({m})"
  | .armRecv id _ => s!"armRecv({id})"
  | .armSend id _ data => s!"armSend({id},{data.size})"
  | .runHandler id req => s!"runHandler({id},{req.method} {req.target})"
  | .closeConn id _ => s!"closeConn({id})"

def tags (acts : List Action) : List String := acts.map actTag

def reqBytes (target : String) : ByteArray :=
  s!"GET {target} HTTP/1.1\r\nHost: x\r\n\r\n".toUTF8

def simTests : IO (Array Bool) := do
  let mut r : Array Bool := #[]
  -- userData 編解碼
  r := r.push (← check "encode/decode recv"
    (decodeUserData (encodeUserData .recv 42 1000) == some (.recv, 42, 1000)))
  r := r.push (← check "encode/decode send 大 connId"
    (decodeUserData (encodeUserData .send 16777215 4294967295) ==
     some (.send, 16777215, 4294967295)))
  r := r.push (← check "decode 未知 kind"
    (decodeUserData ((99 : UInt64) <<< 56)).isNone)
  -- init + multishot accept 進連線（F_MORE=true 不重 arm）
  let (st, acts) := init
  r := r.push (← check "init armAccept multishot" (tags acts == ["armAccept(true)"]))
  let (st, acts) := step st (.acceptCqe 10 true)
  r := r.push (← check "accept more: armRecv 不重 arm accept"
    (tags acts == ["armRecv(1)"] && st.conns.length == 1 && st.acceptArmed))
  -- 部分 request：needMore -> 重新 armRecv
  let (st, acts) := step st (.recvCqe 1 5 "GET /".toUTF8)
  r := r.push (← check "recv 部分: rearm recv" (tags acts == ["armRecv(1)"]))
  -- 補齊 request -> runHandler
  let rest := "hello HTTP/1.1\r\nHost: x\r\n\r\n".toUTF8
  let (st, acts) := step st (.recvCqe 1 rest.size.toInt32 rest)
  r := r.push (← check "recv 完整: runHandler"
    (tags acts == ["runHandler(1,GET /hello)"]))
  -- handler 完成 keep-alive -> armSend
  let resp := Response.text 200 "hello\n"
  let (st, acts) := step st (.handlerDone 1 resp true)
  let full := renderResponse resp true
  r := r.push (← check "handlerDone: armSend 全文"
    (tags acts == [s!"armSend(1,{full.size})"] && st.served == 1))
  -- 部分送出 -> 續送剩餘
  let (st, acts) := step st (.sendCqe 1 10)
  r := r.push (← check "send 部分: 續送"
    (tags acts == [s!"armSend(1,{full.size - 10})"]))
  -- 送完 keep-alive、無 pipelining 資料 -> armRecv 等下一個
  let (st, acts) := step st (.sendCqe 1 (full.size - 10).toInt32)
  r := r.push (← check "send 完 keep-alive: armRecv"
    (tags acts == ["armRecv(1)"] && st.conns.length == 1))
  -- pipelining：一次 recv 兩個 request，依序處理
  let two := reqBytes "/a" ++ reqBytes "/b"
  let (st, acts) := step st (.recvCqe 1 two.size.toInt32 two)
  r := r.push (← check "pipelining 第一個" (tags acts == ["runHandler(1,GET /a)"]))
  let (st, _) := step st (.handlerDone 1 resp true)
  let (st, acts2) := step st (.sendCqe 1 full.size.toInt32)
  r := r.push (← check "pipelining 第二個（send 完後解析）"
    (tags acts2 == ["runHandler(1,GET /b)"]))
  let (st, _) := step st (.handlerDone 1 resp false)
  let (st, acts) := step st (.sendCqe 1 full.size.toInt32)
  r := r.push (← check "Connection close: 送完關閉"
    (tags acts == ["closeConn(1)"] && st.conns.isEmpty))
  -- multishot accept 終止（F_MORE=false）-> 重新 arm
  let (st, acts) := step st (.acceptCqe 11 false)
  r := r.push (← check "accept 終止: rearm + armRecv"
    (tags acts == ["armRecv(2)", "armAccept(true)"]))
  -- EOF 無資料 -> 關閉
  let (st, acts) := step st (.recvCqe 2 0 ByteArray.empty)
  r := r.push (← check "recv EOF: close" (tags acts == ["closeConn(2)"]))
  -- ENOBUFS -> rearm recv（不關連線）
  let (st, _) := step st (.acceptCqe 12 true)
  let (st, acts) := step st (.recvCqe 3 (-105) ByteArray.empty)
  r := r.push (← check "recv ENOBUFS: rearm" (tags acts == ["armRecv(3)"]))
  -- recv 錯誤 -> 關閉
  let (st, acts) := step st (.recvCqe 3 (-104) ByteArray.empty)
  r := r.push (← check "recv ECONNRESET: close" (tags acts == ["closeConn(3)"]))
  -- parse error -> 400 + closeAfter
  let (st, _) := step st (.acceptCqe 13 true)
  let bad := "GARBAGE\r\n\r\n".toUTF8
  let (st, acts) := step st (.recvCqe 4 bad.size.toInt32 bad)
  let is400 := match acts with
    | [.armSend _ _ data] =>
      (String.fromUTF8? data).getD "" |>.startsWith "HTTP/1.1 400"
    | _ => false
  r := r.push (← check "parse error: 400" is400)
  let (st, acts) := step st (.sendCqe 4 100000)
  r := r.push (← check "400 送完關閉" (tags acts == ["closeConn(4)"]))
  -- accept -EINVAL -> fallback 單發
  let (st, acts) := step st (.acceptCqe (-22) false)
  r := r.push (← check "accept EINVAL: fallback 單發"
    (tags acts == ["armAccept(false)"] && !st.acceptMultishot))
  let (st, acts) := step st (.acceptCqe 14 false)
  r := r.push (← check "單發 accept 後 rearm 單發"
    (tags acts == ["armRecv(5)", "armAccept(false)"]))
  -- accept 其他錯誤且 multishot 已終止 -> rearm（新 state 測）
  let (st2, _) := init
  let (st2, acts) := step st2 (.acceptCqe (-24) false)
  r := r.push (← check "accept EMFILE 終止: rearm multishot"
    (tags acts == ["armAccept(true)"] && st2.acceptErrors == 1))
  -- maxConns 上限
  let (st3, _) := init (maxConns := 1)
  let (st3, _) := step st3 (.acceptCqe 20 true)
  let (st3, acts) := step st3 (.acceptCqe 21 true)
  r := r.push (← check "maxConns 超限直接關"
    (tags acts == ["closeConn(0)"] && st3.conns.length == 1))
  -- half-close：request 後 EOF，handler 完成仍送回應再關
  let (st4, _) := init
  let (st4, _) := step st4 (.acceptCqe 30 true)
  let rb := reqBytes "/hello"
  let (st4, _) := step st4 (.recvCqe 1 rb.size.toInt32 rb)
  let (st4, acts) := step st4 (.recvCqe 1 0 ByteArray.empty)
  r := r.push (← check "half-close handler 中: 不關" (acts.isEmpty))
  let (st4, acts) := step st4 (.handlerDone 1 resp true)
  let fullClose := renderResponse resp false
  r := r.push (← check "half-close handlerDone: 送回應"
    (tags acts == [s!"armSend(1,{fullClose.size})"]))
  let (_, acts) := step st4 (.sendCqe 1 fullClose.size.toInt32)
  r := r.push (← check "half-close 送完關閉" (tags acts == ["closeConn(1)"]))
  -- 未知 connId 事件忽略
  let (_, acts) := step st4 (.recvCqe 999 5 "x".toUTF8)
  r := r.push (← check "未知 connId 忽略" acts.isEmpty)
  return r

def handler (req : Request) : IO Response := do
  if req.target == "/hello" then return Response.text 200 "hello leanux-uring\n"
  else if req.target == "/echo" && req.method == "POST" then
    return { status := 200, headers := [("Content-Type", "application/octet-stream")],
             body := .bytes req.body }
  else return Response.notFound

def main (args : List String) : IO UInt32 := do
  match args with
  | "serve" :: portStr :: rest =>
    let port := portStr.toNat?.getD 18098
    let maxReq := (rest.head?.bind (·.toNat?)).getD 0
    IO.println s!"uring server on 127.0.0.1:{port} maxRequests={maxReq}"
    let served ← serveUring { port, maxRequests := maxReq } handler
      (fun p => IO.println s!"READY {p}")
    IO.println s!"served={served}"
    return 0
  | _ =>
    let results ← simTests
    -- io_uring 可用性探測（擋住 = SKIP，不計失敗）
    let probe ← try
        let ring ← Uring.create 64
        let feats ← ring.features
        ring.close
        pure s!"可用（features=0x{String.ofList (Nat.toDigits 16 feats.toNat)}）"
      catch e => pure s!"SKIP（{e}）"
    IO.println s!"io_uring 探測：{probe}"
    let passed := results.filter id |>.size
    IO.println s!"{passed}/{results.size} passed（純狀態機模擬）"
    return if passed == results.size then 0 else 1
