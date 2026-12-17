import Srv.Http
import Srv.Uring

/-! # Srv.UringServer — io_uring 完整 HTTP server（leanux v1.2）

accept/read/write 全走 io_uring：multishot accept（一個 SQE 多個 CQE）、
provided buffer ring recv（核心選 buffer，零額外配置）、write 批次提交。
handler 介面與 epoll 版 `Srv.serve` 相同：`Request → IO Response`。

架構：純函數狀態機 `UringServer.step : State → Event → State × List Action`
（CQE 進、動作出），IO 迴圈只負責把 CQE 翻成 Event、把 Action 翻成
SQE submit。狀態機可在無 io_uring 的環境完整單元測試（SQE/CQE 模擬）。

⚠️ 誠實標示：開發 VM 的 sandbox seccomp 擋 io_uring_setup（EPERM），
本檔案的 IO 路徑**未在 VM 實測**；純狀態機有模擬測試全覆蓋，
實機驗證跑 `srv/tests/run-uring-server.sh`（見 README-uring.md）。
核心需求：multishot accept / pbuf ring >= 5.19；舊核心 accept 以
-EINVAL 完成時狀態機自動 fallback 單發 accept。 -/
namespace Srv
namespace UringServer

/-! ## userData 編碼：kind(8) | connId(24) | seq(32)

seq 保證 in-flight op 的 userData 唯一（shim pending buffer 以
userData 為鍵，重複會互相覆蓋）。 -/

inductive OpKind where
  | accept | recv | send | closeOp | cancelOp
deriving DecidableEq, Repr, Inhabited

def OpKind.code : OpKind → UInt64
  | .accept => 1 | .recv => 2 | .send => 3 | .closeOp => 4 | .cancelOp => 5

def OpKind.ofCode : UInt64 → Option OpKind
  | 1 => some .accept | 2 => some .recv | 3 => some .send
  | 4 => some .closeOp | 5 => some .cancelOp | _ => none

def encodeUserData (kind : OpKind) (connId seq : Nat) : UInt64 :=
  (kind.code <<< 56) ||| ((connId.toUInt64 &&& 0xffffff) <<< 32) |||
    (seq.toUInt64 &&& 0xffffffff)

def decodeUserData (ud : UInt64) : Option (OpKind × Nat × Nat) :=
  match OpKind.ofCode (ud >>> 56) with
  | none => none
  | some kind =>
    some (kind, ((ud >>> 32) &&& 0xffffff).toNat, (ud &&& 0xffffffff).toNat)

theorem encode_decode_sample :
    decodeUserData (encodeUserData .recv 42 1000) = some (.recv, 42, 1000) := by
  native_decide

theorem encode_decode_accept :
    decodeUserData (encodeUserData .accept 0 7) = some (.accept, 0, 7) := by
  native_decide

/-! ## 狀態機型別 -/

/-- 單一連線狀態。 -/
structure ConnState where
  id : Nat
  fd : Int32
  inBuf : ByteArray := ByteArray.empty
  outBuf : ByteArray := ByteArray.empty
  outOff : Nat := 0
  /-- 送完 outBuf 後關閉（Connection: close / parse error / peer EOF）。 -/
  closeAfter : Bool := false
  /-- handler 執行中（同連線同時只處理一個 request，保 pipelining 順序）。 -/
  handlerBusy : Bool := false
  recvArmed : Bool := false
  sendArmed : Bool := false
  peerEof : Bool := false
deriving Inhabited

structure State where
  conns : List ConnState := []
  nextId : Nat := 1
  /-- multishot accept 是否啟用（-EINVAL 後 fallback 單發）。 -/
  acceptMultishot : Bool := true
  acceptArmed : Bool := false
  acceptErrors : Nat := 0
  served : Nat := 0
  maxConns : Nat := 4096
  maxHeaderBytes : Nat := 65536
  maxBodyBytes : Nat := 16777216
deriving Inhabited

/-- CQE / handler 完成事件（IO 迴圈翻譯後餵入）。 -/
inductive Event where
  /-- accept CQE：res = 新 fd 或 -errno；more = F_MORE（multishot 還活著）。 -/
  | acceptCqe (res : Int32) (more : Bool)
  /-- recv CQE：res = bytes（0 = EOF，負 = -errno，-105 = ENOBUFS）；data 已自 pbuf 複製。 -/
  | recvCqe (connId : Nat) (res : Int32) (data : ByteArray)
  /-- send CQE：res = 已送 bytes 或 -errno。 -/
  | sendCqe (connId : Nat) (res : Int32)
  /-- handler 完成（body 已由 IO 層轉 bytes）。 -/
  | handlerDone (connId : Nat) (resp : Response) (keepAlive : Bool)
  | closeCqe (connId : Nat) (res : Int32)

/-- 狀態機要求 IO 層執行的動作。 -/
inductive Action where
  | armAccept (multishot : Bool)
  | armRecv (connId : Nat) (fd : Int32)
  | armSend (connId : Nat) (fd : Int32) (data : ByteArray)
  | runHandler (connId : Nat) (req : Request)
  | closeConn (connId : Nat) (fd : Int32)
deriving Inhabited

def State.findConn (st : State) (id : Nat) : Option ConnState :=
  st.conns.find? (·.id == id)

def State.putConn (st : State) (c : ConnState) : State :=
  { st with conns := st.conns.map (fun x => if x.id == c.id then c else x) }

def State.dropConn (st : State) (id : Nat) : State :=
  { st with conns := st.conns.filter (·.id != id) }

/-- 初始狀態與啟動動作（arm multishot accept）。 -/
def init (maxConns : Nat := 4096) (maxHeaderBytes : Nat := 65536)
    (maxBodyBytes : Nat := 16777216) : State × List Action :=
  ({ maxConns, maxHeaderBytes, maxBodyBytes, acceptArmed := true },
   [.armAccept true])

/-- 把 bytes 排入 outBuf；未送出且無 send 在途時 arm 一次 send。 -/
private def queueOut (st : State) (c : ConnState) (data : ByteArray) :
    State × List Action :=
  let c := { c with outBuf := c.outBuf ++ data }
  if c.sendArmed || c.outOff >= c.outBuf.size then
    (st.putConn c, [])
  else
    let c := { c with sendArmed := true }
    (st.putConn c, [.armSend c.id c.fd (c.outBuf.extract c.outOff c.outBuf.size)])

/-- 嘗試從 inBuf 解析下一個 request（handlerBusy 時不解析，保順序）。 -/
private def tryParse (st : State) (c : ConnState) : State × List Action :=
  if c.handlerBusy then (st, [])
  else match parseRequest c.inBuf st.maxHeaderBytes st.maxBodyBytes with
  | .needMore =>
    if c.peerEof then
      -- peer 已 EOF 且 request 不完整：直接關閉
      (st.dropConn c.id, [.closeConn c.id c.fd])
    else if c.recvArmed then (st, [])
    else
      let c := { c with recvArmed := true }
      (st.putConn c, [.armRecv c.id c.fd])
  | .ok req consumed =>
    let c := { c with
      inBuf := c.inBuf.extract consumed c.inBuf.size, handlerBusy := true }
    (st.putConn c, [.runHandler c.id req])
  | .error _ =>
    let c := { c with closeAfter := true, inBuf := ByteArray.empty }
    queueOut st c (renderResponse (Response.text 400 "400 Bad Request\n") false)

/-- accept 終止（無 F_MORE）時重新 arm 的動作。 -/
private def rearmAccept (st : State) (more : Bool) : State × List Action :=
  if more then (st, [])
  else ({ st with acceptArmed := true }, [.armAccept st.acceptMultishot])

/-- 純狀態機：一個 Event 進、新狀態與動作出。 -/
def step (st : State) : Event → State × List Action
  | .acceptCqe res more =>
    let st := if more then st else { st with acceptArmed := false }
    if res >= 0 then
      if st.conns.length >= st.maxConns then
        -- 連線洪水防護：超過上限直接關閉新連線
        let (st, acts) := rearmAccept st more
        (st, .closeConn 0 res :: acts)
      else
        let c : ConnState := { id := st.nextId, fd := res, recvArmed := true }
        let st := { st with conns := c :: st.conns, nextId := st.nextId + 1 }
        let (st, acts) := rearmAccept st more
        (st, .armRecv c.id c.fd :: acts)
    else if res == -22 && st.acceptMultishot then
      -- -EINVAL：核心不支援 multishot accept，fallback 單發
      ({ st with acceptMultishot := false, acceptArmed := true },
       [.armAccept false])
    else
      -- 其他 accept 錯誤（EMFILE 等）：multishot 還活著就不管，
      -- 已終止則重新 arm（IO 層可加延遲防忙迴圈）
      let st := { st with acceptErrors := st.acceptErrors + 1 }
      rearmAccept st more
  | .recvCqe connId res data =>
    match st.findConn connId with
    | none => (st, [])
    | some c =>
      let c := { c with recvArmed := false }
      if res > 0 then
        tryParse st { c with inBuf := c.inBuf ++ data }
      else if res == 0 then
        -- EOF：有完整 request / handler 在途則送完回應再關，否則直接關
        let c := { c with peerEof := true, closeAfter := true }
        if c.handlerBusy || c.sendArmed then (st.putConn c, [])
        else tryParse st c
      else if res == -105 || res == -11 then
        -- -ENOBUFS（pbuf ring 空）/ -EAGAIN：recycle 後重送 recv
        let c := { c with recvArmed := true }
        (st.putConn c, [.armRecv c.id c.fd])
      else
        (st.dropConn connId, [.closeConn connId c.fd])
  | .sendCqe connId res =>
    match st.findConn connId with
    | none => (st, [])
    | some c =>
      let c := { c with sendArmed := false }
      if res > 0 then
        let c := { c with outOff := c.outOff + res.toNatClampNeg }
        if c.outOff < c.outBuf.size then
          -- 部分送出：續送剩餘
          let c := { c with sendArmed := true }
          (st.putConn c,
           [.armSend c.id c.fd (c.outBuf.extract c.outOff c.outBuf.size)])
        else
          let c := { c with outBuf := ByteArray.empty, outOff := 0 }
          if c.closeAfter then
            (st.dropConn connId, [.closeConn connId c.fd])
          else tryParse st c
      else
        (st.dropConn connId, [.closeConn connId c.fd])
  | .handlerDone connId resp keepAlive =>
    match st.findConn connId with
    | none => (st, [])
    | some c =>
      let st := { st with served := st.served + 1 }
      let c := { c with
        handlerBusy := false,
        closeAfter := c.closeAfter || !keepAlive }
      queueOut st c (renderResponse resp (keepAlive && !c.peerEof))
  | .closeCqe _ _ => (st, [])

/-! ## IO 事件迴圈 -/

structure UringConfig where
  port : Nat := 8080
  entries : UInt32 := 1024
  bgid : UInt32 := 1
  bufCount : UInt32 := 256
  bufSize : UInt32 := 16384
  backlog : UInt32 := 512
  reusePort : Bool := false
  maxConns : Nat := 4096
  maxHeaderBytes : Nat := 65536
  maxBodyBytes : Nat := 16777216
  /-- 處理滿此 request 數後停止並回傳（0 = 無限；測試/benchmark 用）。 -/
  maxRequests : Nat := 0
deriving Repr

/-- file body 轉 bytes（io_uring 版不走 sendfile；大檔請用 epoll 版）。 -/
private def materialize (resp : Response) : IO Response := do
  match resp.body with
  | .bytes _ => return resp
  | .file path offset count =>
    let data ← IO.FS.readBinFile path
    let seg := data.extract offset (min data.size (offset + count))
    return { resp with body := .bytes seg }

/-- io_uring HTTP server。handler 與 `Srv.serve` 相同介面。
    `onReady` 在 bind 完成後以實際 port 呼叫（port = 0 時有用）。
    回傳處理的 request 數（maxRequests > 0 時）。 -/
def serveUring (cfg : UringConfig) (handler : Request → IO Response)
    (onReady : Nat → IO Unit := fun _ => pure ()) : IO Nat := do
  let ring ← Uring.create cfg.entries
  try
    let (listenFd, actualPort) ←
      tcpListenFd2 cfg.port.toUInt32 cfg.backlog cfg.reusePort
    ring.registerPbufRing cfg.bgid cfg.bufCount cfg.bufSize
    onReady actualPort.toNat
    let (st0, acts0) := init cfg.maxConns cfg.maxHeaderBytes cfg.maxBodyBytes
    let stateRef ← IO.mkRef st0
    let seqRef ← IO.mkRef (0 : Nat)
    let nextSeq : IO Nat := do
      let n ← seqRef.get; seqRef.set (n + 1); return n
    -- 執行一串 Action；runHandler 產生的 handlerDone 事件回傳待處理
    let execActions : List Action → IO (List Event) := fun acts => do
      let mut evs : List Event := []
      for act in acts do
        match act with
        | .armAccept multishot =>
          let ud := encodeUserData .accept 0 (← nextSeq)
          if multishot then ring.submitAcceptMultishot listenFd ud
          else ring.submitAccept listenFd ud
        | .armRecv connId fd =>
          ring.submitRecvProvided fd cfg.bgid
            (encodeUserData .recv connId (← nextSeq))
        | .armSend connId fd data =>
          ring.submitWrite fd data (encodeUserData .send connId (← nextSeq))
        | .runHandler connId req =>
          let resp ← try handler req
            catch _ => pure (Response.text 500 "500 Internal Server Error\n")
          let resp ← materialize resp
          evs := evs ++ [.handlerDone connId resp req.keepAlive]
        | .closeConn connId fd =>
          try ring.submitClose fd (encodeUserData .closeOp connId (← nextSeq))
          catch _ => closeFd fd
      let _ ← ring.flush
      return evs
    let mut pending ← execActions acts0
    let mut done := false
    while !done do
      -- 先消化 handlerDone 等內部事件
      let mut draining := true
      while draining do
        match pending with
        | [] => draining := false
        | ev :: rest =>
          pending := rest
          let st ← stateRef.get
          let (st', acts) := step st ev
          stateRef.set st'
          pending := pending ++ (← execActions acts)
      let st ← stateRef.get
      if cfg.maxRequests > 0 && st.served >= cfg.maxRequests then
        closeFd listenFd
        done := true
      else
        match ← ring.waitCqe 1000 with
        | none => pure ()
        | some cqe =>
          match decodeUserData cqe.userData with
          | none => pure ()
          | some (kind, connId, _) =>
            let ev : Event ← match kind with
            | .accept => pure (.acceptCqe cqe.res cqe.hasMore)
            | .recv =>
              let data ← match cqe.bufferId? with
                | some bid =>
                  let d ← if cqe.res > 0
                    then ring.pbufGet cfg.bgid bid cqe.res.toUInt32
                    else pure ByteArray.empty
                  ring.pbufRecycle cfg.bgid bid
                  pure d
                | none => pure cqe.data
              pure (.recvCqe connId cqe.res data)
            | .send => pure (.sendCqe connId cqe.res)
            | .closeOp => pure (.closeCqe connId cqe.res)
            | .cancelOp => pure (.closeCqe connId cqe.res)
            pending := pending ++ [ev]
    return (← stateRef.get).served
  finally
    ring.close

end UringServer
end Srv
