import Sys.Signal

/-! # 行程：spawn（fork+exec+wait）、擷取 stdout、pid 查詢。
    spawn 的 argv[0] 經 execvp 以 PATH 搜尋；exit code 為訊號結束時
    回 128+sig（shell 慣例），exec 失敗回 127。 -/
namespace Sys.Process

@[extern "leanux_sys_spawn"]
opaque spawnFF (argvBytes : @& ByteArray) (capture : Bool) : IO ByteArray

@[extern "leanux_sys_getpid"] opaque getpidFF : IO Int32
@[extern "leanux_sys_getppid"] opaque getppidFF : IO Int32

def getpid : IO Int32 := getpidFF
def getppid : IO Int32 := getppidFF

private def argvBytes (argv : Array String) : ByteArray :=
  argv.foldl (fun acc s => acc ++ s.toUTF8 ++ ByteArray.mk #[0]) ByteArray.empty

private def exitCodeOf (b : ByteArray) : UInt32 :=
  if b.size ≥ 4 then
    b[0]!.toUInt32 + b[1]!.toUInt32 * (256 : UInt32) + b[2]!.toUInt32 * (65536 : UInt32)
      + b[3]!.toUInt32 * (16777216 : UInt32)
  else 127

/-- 執行命令並等待結束，回 exit code。stdout/stderr 繼承父行程。 -/
def spawn (argv : Array String) : IO UInt32 := do
  if argv.isEmpty then throw (IO.userError "spawn: argv 不可為空")
  return exitCodeOf (← spawnFF (argvBytes argv) false)

/-- 執行命令，擷取 stdout（stderr 繼承），回 (exit code, stdout bytes)。 -/
def spawnCapture (argv : Array String) : IO (UInt32 × ByteArray) := do
  if argv.isEmpty then throw (IO.userError "spawnCapture: argv 不可為空")
  let b ← spawnFF (argvBytes argv) true
  return (exitCodeOf b, b.extract 4 b.size)

/-- spawnCapture 的字串版（stdout 以 UTF-8 解碼，失敗回空字串）。 -/
def spawnCaptureStr (argv : Array String) : IO (UInt32 × String) := do
  let (code, bytes) ← spawnCapture argv
  return (code, String.fromUTF8? bytes |>.getD "")

end Sys.Process
