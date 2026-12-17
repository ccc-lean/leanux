import Sys.Signal
import Sys.Process
import Sys.Fd
import Sys.Env

/-! # Sys：Linux syscall 薄層（leanux v0.1）
    Process（spawn/kill/pid）、Fd（pipe/open/read/write/poll）、
    Env（uid/gid/uname/sysconf/statvfs）、Signal（常數表）。
    底層 C shim：sys/c/leanux_sys_shim.c，建置 `sh sys/build.sh`。 -/
