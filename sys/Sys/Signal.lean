/-! # 訊號常數（Linux x86_64/aarch64 通用編號）與 kill 封裝。 -/
namespace Sys.Signal

def SIGHUP : Int32 := 1
def SIGINT : Int32 := 2
def SIGQUIT : Int32 := 3
def SIGILL : Int32 := 4
def SIGTRAP : Int32 := 5
def SIGABRT : Int32 := 6
def SIGBUS : Int32 := 7
def SIGFPE : Int32 := 8
def SIGKILL : Int32 := 9
def SIGUSR1 : Int32 := 10
def SIGSEGV : Int32 := 11
def SIGUSR2 : Int32 := 12
def SIGPIPE : Int32 := 13
def SIGALRM : Int32 := 14
def SIGTERM : Int32 := 15
def SIGCHLD : Int32 := 17
def SIGCONT : Int32 := 18
def SIGSTOP : Int32 := 19
def SIGTSTP : Int32 := 20

/-- 訊號編號 → 名稱（未知回 "SIG<n>"）。 -/
def name (sig : Int32) : String :=
  match sig with
  | 1 => "SIGHUP" | 2 => "SIGINT" | 3 => "SIGQUIT" | 4 => "SIGILL"
  | 5 => "SIGTRAP" | 6 => "SIGABRT" | 7 => "SIGBUS" | 8 => "SIGFPE"
  | 9 => "SIGKILL" | 10 => "SIGUSR1" | 11 => "SIGSEGV" | 12 => "SIGUSR2"
  | 13 => "SIGPIPE" | 14 => "SIGALRM" | 15 => "SIGTERM" | 17 => "SIGCHLD"
  | 18 => "SIGCONT" | 19 => "SIGSTOP" | 20 => "SIGTSTP"
  | n => s!"SIG{n}"

@[extern "leanux_sys_kill"]
opaque killFF (pid : Int32) (sig : Int32) : IO Bool

@[extern "leanux_sys_last_error"]
opaque lastErrorFF : IO String

/-- 送訊號給行程；sig=0 只檢查行程是否存在。失敗擲 IO 例外。 -/
def kill (pid : Int32) (sig : Int32) : IO Unit := do
  unless ← killFF pid sig do
    throw (IO.userError s!"kill({pid}, {name sig}) 失敗：{← lastErrorFF}")

end Sys.Signal
