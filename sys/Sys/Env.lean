/-! # 系統資訊：uid/gid、uname、sysconf、statvfs。
    環境變數用 Lean 內建 `IO.getEnv` 即可，不需 FFI。 -/
namespace Sys.Env

@[extern "leanux_sys_getuid"] opaque getuidFF : IO Int32
@[extern "leanux_sys_getgid"] opaque getgidFF : IO Int32
@[extern "leanux_sys_uname"] opaque unameFF : IO String
@[extern "leanux_sys_sysconf"] opaque sysconfFF (name : Int32) : IO Int64
@[extern "leanux_sys_statvfs"] opaque statvfsFF (path : @& String) : IO String

def getuid : IO Int32 := getuidFF
def getgid : IO Int32 := getgidFF

structure Uname where
  sysname : String
  nodename : String
  release : String
  version : String
  machine : String
  deriving Repr, Inhabited

def uname : IO Uname := do
  let s ← unameFF
  match s.splitOn "\t" with
  | [a, b, c, d, e] => return ⟨a, b, c, d, e⟩
  | _ => throw (IO.userError "uname 失敗")

/-- sysconf 名稱常數（Linux/glibc）。 -/
def SC_CLK_TCK : Int32 := 2
def SC_PAGESIZE : Int32 := 30
def SC_NPROCESSORS_ONLN : Int32 := 84
def SC_NPROCESSORS_CONF : Int32 := 83
def SC_OPEN_MAX : Int32 := 4

def sysconf (name : Int32) : IO Int64 := sysconfFF name
def clockTicksPerSec : IO Int64 := sysconf SC_CLK_TCK
def pageSize : IO Int64 := sysconf SC_PAGESIZE
def processorsOnline : IO Int64 := sysconf SC_NPROCESSORS_ONLN

structure Statvfs where
  totalBytes : Nat
  freeBytes : Nat
  availBytes : Nat
  blockSize : Nat
  deriving Repr, Inhabited

/-- 檔案系統容量（df 的底層）。 -/
def statvfs (path : String) : IO Statvfs := do
  let s ← statvfsFF path
  match (s.splitOn " ").filter (fun x => !x.isEmpty) with
  | [t, f, a, b] =>
    return ⟨t.toNat?.getD 0, f.toNat?.getD 0, a.toNat?.getD 0, b.toNat?.getD 0⟩
  | _ => throw (IO.userError s!"statvfs({path}) 失敗")

end Sys.Env
