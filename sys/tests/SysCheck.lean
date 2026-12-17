import Sys

open Sys

def main : IO UInt32 := do
  let passRef ← IO.mkRef 0
  let totalRef ← IO.mkRef 0
  let check (name : String) (cond : Bool) : IO Unit := do
    totalRef.modify (· + 1)
    if cond then
      passRef.modify (· + 1)
      IO.println s!"PASS {name}"
    else
      IO.println s!"FAIL {name}"
  check "spawn /bin/true = 0" ((← Process.spawn #["/bin/true"]) == 0)
  check "spawn /bin/false = 1" ((← Process.spawn #["/bin/false"]) == 1)
  check "spawn nonexistent = 127" ((← Process.spawn #["/no/such/cmd-xyz"]) == 127)
  let (code, out) ← Process.spawnCaptureStr #["/bin/echo", "hello leanux"]
  check "spawnCapture echo" (code == 0 && out == "hello leanux\n")
  check "getpid > 0" ((← Process.getpid) > 0)
  check "getppid > 0" ((← Process.getppid) > 0)
  check "getuid >= 0" ((← Env.getuid) >= 0)
  let st ← Env.statvfs "/"
  check "statvfs / total > 0" (st.totalBytes > 0 && st.blockSize > 0)
  let u ← Env.uname
  check "uname sysname = Linux" (u.sysname == "Linux")
  check "sysconf CLK_TCK > 0" ((← Env.clockTicksPerSec) > 0)
  check "sysconf PAGESIZE > 0" ((← Env.pageSize) > 0)
  check "sysconf NPROCESSORS_ONLN > 0" ((← Env.processorsOnline) > 0)
  -- pipe + fd write/read + poll
  let (rfd, wfd) ← Fd.pipe
  let _ ← Fd.writeAll wfd "ping".toUTF8
  let revents ← Fd.poll rfd Fd.POLLIN 1000
  check "poll pipe POLLIN" (revents &&& Fd.POLLIN != 0)
  let data ← Fd.read rfd 16
  check "pipe read" (String.fromUTF8? data == some "ping")
  Fd.close rfd; Fd.close wfd
  -- kill self with sig 0（只檢查存在）
  Signal.kill (← Process.getpid) 0
  check "kill self sig0" true
  let pass ← passRef.get
  let total ← totalRef.get
  IO.println s!"{pass}/{total} passed"
  return if pass == total then 0 else 1
