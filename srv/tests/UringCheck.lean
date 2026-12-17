import Srv.Uring

open Srv

def check (name : String) (cond : Bool) : IO Bool := do
  IO.println s!"{if cond then "PASS" else "FAIL"} {name}"
  return cond

def main : IO UInt32 := do
  let mut results : Array Bool := #[]
  let ring ← try
      let r ← Uring.create 64
      results := results.push (← check "io_uring_setup" true)
      pure (some r)
    catch e =>
      IO.println s!"io_uring 不可用：{e}"
      results := results.push (← check "io_uring_setup" false)
      pure none
  match ring with
  | Option.none =>
    IO.println s!"{results.filter id |>.size}/{results.size} passed (sandbox 可能擋 io_uring)"
    return 1
  | some r =>
    -- nop 單發
    r.submitNop 42
    match ← r.waitCqe 2000 with
    | some c =>
      results := results.push (← check "nop userData/res" (c.userData == 42 && c.res == 0))
    | Option.none =>
      results := results.push (← check "nop userData/res" false)
    -- 批次 8 nop 一次 flush
    for i in [0:8] do r.submitNop (100 + i.toUInt64)
    let submitted ← r.flush
    let cqes ← r.waitCqes 8 2000
    let ids := cqes.map (·.userData) |>.qsort (· < ·)
    results := results.push (← check "batch 8 nop"
      (submitted == 8 && cqes.size == 8 &&
       ids == #[100, 101, 102, 103, 104, 105, 106, 107] &&
       cqes.all (·.res == 0)))
    -- timeout：無事件時 waitCqe 100ms 回 none
    let t0 ← IO.monoMsNow
    let noCqe ← r.waitCqe 100
    let t1 ← IO.monoMsNow
    results := results.push (← check "waitCqe timeout"
      (noCqe.isNone && t1 - t0 >= 90 && t1 - t0 < 2000))
    -- 檔案 write + read via uring
    let path := "/tmp/leanux_uring_check.txt"
    let payload := "hello io_uring from leanux\n".toUTF8
    let wfd ← openFileFd path true
    r.submitWrite wfd payload 201 (offset := 0)
    match ← r.waitCqe 2000 with
    | some c =>
      results := results.push (← check "file write"
        (c.userData == 201 && c.res == payload.size.toInt32))
    | Option.none => results := results.push (← check "file write" false)
    closeFd wfd
    let rfd ← openFileFd path
    r.submitRead rfd 4096 202 (offset := 0)
    match ← r.waitCqe 2000 with
    | some c =>
      results := results.push (← check "file read"
        (c.userData == 202 && c.data == payload))
    | Option.none => results := results.push (← check "file read" false)
    -- fixed buffers read
    r.registerBuffers 4 4096
    r.submitReadFixed rfd 1 payload.size.toUInt32 203 (offset := 0)
    match ← r.waitCqe 2000 with
    | some c =>
      let got ← r.fixedGet 1 c.res.toUInt32
      results := results.push (← check "fixed buffer read"
        (c.userData == 203 && got == payload))
    | Option.none => results := results.push (← check "fixed buffer read" false)
    closeFd rfd
    -- TCP accept + read + write echo（127.0.0.1）
    let (lfd, port) ← tcpListenFd 0
    r.submitAccept lfd 301
    let _ ← r.flush
    let cfd ← tcpConnectFd port
    let connFd ← match ← r.waitCqe 2000 with
      | some c =>
        results := results.push (← check "tcp accept"
          (c.userData == 301 && c.res >= 0))
        pure c.res
      | Option.none =>
        results := results.push (← check "tcp accept" false)
        pure (-1 : Int32)
    let msg := "ping-uring".toUTF8
    let _ ← sendFd cfd msg
    r.submitRead connFd 4096 302
    let echoed ← match ← r.waitCqe 2000 with
      | some c =>
        results := results.push (← check "tcp read" (c.userData == 302 && c.data == msg))
        pure c.data
      | Option.none =>
        results := results.push (← check "tcp read" false)
        pure ByteArray.empty
    r.submitWrite connFd echoed 303
    match ← r.waitCqe 2000 with
    | some c =>
      results := results.push (← check "tcp write"
        (c.userData == 303 && c.res == msg.size.toInt32))
    | Option.none => results := results.push (← check "tcp write" false)
    let back ← recvFd cfd 4096
    results := results.push (← check "echo roundtrip" (back == msg))
    closeFd cfd; closeFd connFd; closeFd lfd
    -- v1.2：multishot accept（一個 SQE 收兩個連線）
    let (lfd2, port2) ← tcpListenFd2 0
    r.submitAcceptMultishot lfd2 401
    let _ ← r.flush
    let c1 ← tcpConnectFd port2
    let c2 ← tcpConnectFd port2
    let a1 ← r.waitCqe 2000
    let a2 ← r.waitCqe 2000
    results := results.push (← check "multishot accept x2"
      (match a1, a2 with
       | some x, some y =>
         x.userData == 401 && y.userData == 401 && x.res >= 0 && y.res >= 0 &&
         x.res != y.res && x.hasMore
       | _, _ => false))
    let conn1 := (a1.map (·.res)).getD (-1)
    let conn2 := (a2.map (·.res)).getD (-1)
    -- v1.2：provided buffer ring recv + recycle
    r.registerPbufRing 7 16 4096
    let _ ← sendFd c1 msg
    r.submitRecvProvided conn1 7 402
    match ← r.waitCqe 2000 with
    | some c =>
      let data ← match c.bufferId? with
        | some bid =>
          let d ← r.pbufGet 7 bid c.res.toUInt32
          r.pbufRecycle 7 bid
          pure d
        | none => pure ByteArray.empty
      results := results.push (← check "pbuf recv"
        (c.userData == 402 && data == msg))
    | Option.none => results := results.push (← check "pbuf recv" false)
    -- v1.2：linked SQE（nop -> nop chain）+ cancel 不存在 op
    r.submitNop 403
    r.linkLast
    r.submitNop 404
    r.submitCancel 999999 405
    let cqes2 ← r.waitCqes 3 2000
    let byId := fun (id : UInt64) => cqes2.find? (·.userData == id)
    results := results.push (← check "linked nop chain"
      ((byId 403).isSome && (byId 404).isSome &&
       ((byId 403).map (·.res) == some 0) && ((byId 404).map (·.res) == some 0)))
    results := results.push (← check "cancel 不存在 op 回 -ENOENT"
      ((byId 405).map (·.res) == some (-2)))
    -- v1.2：submitClose 非同步關閉
    r.submitClose conn2 406
    match ← r.waitCqe 2000 with
    | some c =>
      results := results.push (← check "submitClose"
        (c.userData == 406 && c.res == 0))
    | Option.none => results := results.push (← check "submitClose" false)
    closeFd c1; closeFd c2; closeFd conn1; closeFd lfd2
    r.close
    let passed := results.filter id |>.size
    IO.println s!"{passed}/{results.size} passed"
    return if passed == results.size then 0 else 1
