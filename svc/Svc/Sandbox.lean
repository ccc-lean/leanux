/-!
# Svc.Sandbox — seccomp / landlock 自我沙箱（leanux v0.6）

- `seccompInstall profile killMode`：raw BPF allowlist 套到目前 process
  （不可逆）。profile `.strict` 無 open/openat；`.server` 允許 openat。
  違規回 EPERM（killMode=false）或 SECCOMP_RET_KILL_PROCESS。
- `landlockVersion`：ABI 版本探測（負值 = -errno，不支援/被擋）。
- `landlockReadonly path`：只允許讀 path 底下（不可逆）。
- `seccompTest` / `landlockTest`：fork 子行程實測，回 exit code
  （42 = 如預期擋住）或 1000+signal 或負 errno。
-/

namespace Svc.Sandbox

inductive Profile where
  | strict  -- 無 open/openat
  | server  -- 允許 openat/open/faccessat（靜態檔 server 用）
deriving Repr

@[extern "leanux_sandbox_seccomp_install"]
private opaque seccompInstallFF (profile : Int32) (killMode : Int32) : IO Int32

@[extern "leanux_sandbox_seccomp_test"]
private opaque seccompTestFF (killMode : Int32) : IO Int32

@[extern "leanux_sandbox_landlock_version"]
private opaque landlockVersionFF : IO Int32

@[extern "leanux_sandbox_landlock_readonly"]
private opaque landlockReadonlyFF (path : @& String) : IO Int32

@[extern "leanux_sandbox_landlock_test"]
private opaque landlockTestFF (allowPath allowFile denyFile : @& String) : IO Int32

/-- 套 seccomp allowlist 到目前 process（不可逆，之後無法放寬）。
    回 0 成功、負值 -errno。 -/
def seccompInstall (profile : Profile) (killMode : Bool := false) : IO Int32 :=
  seccompInstallFF (match profile with | .strict => 0 | .server => 1)
    (if killMode then 1 else 0)

/-- 子行程實測 strict seccomp 試 open /etc/hostname。
    errno 模式預期回 42（EPERM）；kill 模式預期 1000+SIGSYS(31)。 -/
def seccompTest (killMode : Bool := false) : IO Int32 :=
  seccompTestFF (if killMode then 1 else 0)

/-- landlock ABI 版本（>=1 可用；負值 -errno 如 -38 ENOSYS / -1 EPERM）。 -/
def landlockVersion : IO Int32 := landlockVersionFF

/-- 套唯讀 landlock：只允許讀/執行 path 底下（不可逆）。回 0 或 -errno。 -/
def landlockReadonly (path : String) : IO Int32 := landlockReadonlyFF path

/-- 子行程實測 landlock：允許讀 allowPath，denyFile 應被擋、allowFile 應可讀。
    回 42 如預期；負值 = landlock 不支援。 -/
def landlockTest (allowPath allowFile denyFile : String) : IO Int32 :=
  landlockTestFF allowPath allowFile denyFile

end Svc.Sandbox
