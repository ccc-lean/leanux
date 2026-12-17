/-! # Ipc.Seccomp — 容器 seccomp profile 生成（leanux v1.8）

純 Lean 生成 allowlist profile，C shim（leanux_ipc_shim.c）只負責
把編號清單組 raw BPF 並在容器 init / exec 子行程 exec 前安裝
（PR_SET_NO_NEW_PRIVS + SECCOMP_SET_MODE_FILTER）。supervisor 本身
不套用（它需要 mount/netlink 完成 setup）。

- `dockerDefault`：比照 Docker 預設 profile 的子集（約 200 個
  syscall）。擋下 mount/umount2/pivot_root/ptrace/bpf/keyctl/
  unshare/setns/reboot/kexec_load/init_module/perf_event_open/
  io_uring_*/open_by_handle_at 等高風險 syscall；預設動作
  ERRNO(EPERM)，程式收到錯誤而非被殺。
- `strict`：最小運算集（無網路、無 openat——exec 後的純運算
  程式用；拿來當容器 init profile 多半跑不動 busybox，屬預期）。
- 自訂：`{ dockerDefault with extraAllow := ["ptrace"],
  extraDeny := ["socket"] }`，deny 優先於 allow。
- 生成物：`resolvedNumbers`（編號清單）、`bpfProgram`（與 shim
  組裝一致的 BPF 指令清單，可稽核）、`toJson`（OCI/Docker 風格
  profile JSON，create 時寫入 bundle/seccomp.json）、
  `specString`（傳給 shim 的 `errno:0,1,...` / `kill:...`）。

誠實限制：
- x86_64 only：BPF 先檢查 arch，非 AUDIT_ARCH_X86_64 直接
  KILL_PROCESS（32 位元相容 syscall 一併擋下）。
- 無參數過濾（Docker 對 clone/personality/ioctl 有 arg 條件，
  本實作只做 syscall 編號 allowlist；clone 因此整體允許，
  新 namespace 建立仍受 userns 權限與 NO_NEW_PRIVS 約束）。
- NO_NEW_PRIVS 為安裝前提（無初始 userns CAP_SYS_ADMIN 時
  必須），副作用：setuid/setgid 檔案在容器內不再提權。
- filter 不可逆、子行程繼承；exec 子行程每次重新安裝同一
  profile（疊加等效 filter，無放寬效果）。
- 未知 syscall 名稱不靜默忽略：`unknownNames` 列出，Runtime
  create/start 會擲例外。
-/

namespace Ipc.Seccomp

/-- x86_64 syscall 名稱 → 編號（asm/unistd_64.h 全表 373 項）。 -/
def syscallNumbers : Array (String × Nat) := #[
    ("read", 0), ("write", 1), ("open", 2), ("close", 3),
    ("stat", 4), ("fstat", 5), ("lstat", 6), ("poll", 7),
    ("lseek", 8), ("mmap", 9), ("mprotect", 10), ("munmap", 11),
    ("brk", 12), ("rt_sigaction", 13), ("rt_sigprocmask", 14), ("rt_sigreturn", 15),
    ("ioctl", 16), ("pread64", 17), ("pwrite64", 18), ("readv", 19),
    ("writev", 20), ("access", 21), ("pipe", 22), ("select", 23),
    ("sched_yield", 24), ("mremap", 25), ("msync", 26), ("mincore", 27),
    ("madvise", 28), ("shmget", 29), ("shmat", 30), ("shmctl", 31),
    ("dup", 32), ("dup2", 33), ("pause", 34), ("nanosleep", 35),
    ("getitimer", 36), ("alarm", 37), ("setitimer", 38), ("getpid", 39),
    ("sendfile", 40), ("socket", 41), ("connect", 42), ("accept", 43),
    ("sendto", 44), ("recvfrom", 45), ("sendmsg", 46), ("recvmsg", 47),
    ("shutdown", 48), ("bind", 49), ("listen", 50), ("getsockname", 51),
    ("getpeername", 52), ("socketpair", 53), ("setsockopt", 54), ("getsockopt", 55),
    ("clone", 56), ("fork", 57), ("vfork", 58), ("execve", 59),
    ("exit", 60), ("wait4", 61), ("kill", 62), ("uname", 63),
    ("semget", 64), ("semop", 65), ("semctl", 66), ("shmdt", 67),
    ("msgget", 68), ("msgsnd", 69), ("msgrcv", 70), ("msgctl", 71),
    ("fcntl", 72), ("flock", 73), ("fsync", 74), ("fdatasync", 75),
    ("truncate", 76), ("ftruncate", 77), ("getdents", 78), ("getcwd", 79),
    ("chdir", 80), ("fchdir", 81), ("rename", 82), ("mkdir", 83),
    ("rmdir", 84), ("creat", 85), ("link", 86), ("unlink", 87),
    ("symlink", 88), ("readlink", 89), ("chmod", 90), ("fchmod", 91),
    ("chown", 92), ("fchown", 93), ("lchown", 94), ("umask", 95),
    ("gettimeofday", 96), ("getrlimit", 97), ("getrusage", 98), ("sysinfo", 99),
    ("times", 100), ("ptrace", 101), ("getuid", 102), ("syslog", 103),
    ("getgid", 104), ("setuid", 105), ("setgid", 106), ("geteuid", 107),
    ("getegid", 108), ("setpgid", 109), ("getppid", 110), ("getpgrp", 111),
    ("setsid", 112), ("setreuid", 113), ("setregid", 114), ("getgroups", 115),
    ("setgroups", 116), ("setresuid", 117), ("getresuid", 118), ("setresgid", 119),
    ("getresgid", 120), ("getpgid", 121), ("setfsuid", 122), ("setfsgid", 123),
    ("getsid", 124), ("capget", 125), ("capset", 126), ("rt_sigpending", 127),
    ("rt_sigtimedwait", 128), ("rt_sigqueueinfo", 129), ("rt_sigsuspend", 130), ("sigaltstack", 131),
    ("utime", 132), ("mknod", 133), ("uselib", 134), ("personality", 135),
    ("ustat", 136), ("statfs", 137), ("fstatfs", 138), ("sysfs", 139),
    ("getpriority", 140), ("setpriority", 141), ("sched_setparam", 142), ("sched_getparam", 143),
    ("sched_setscheduler", 144), ("sched_getscheduler", 145), ("sched_get_priority_max", 146), ("sched_get_priority_min", 147),
    ("sched_rr_get_interval", 148), ("mlock", 149), ("munlock", 150), ("mlockall", 151),
    ("munlockall", 152), ("vhangup", 153), ("modify_ldt", 154), ("pivot_root", 155),
    ("_sysctl", 156), ("prctl", 157), ("arch_prctl", 158), ("adjtimex", 159),
    ("setrlimit", 160), ("chroot", 161), ("sync", 162), ("acct", 163),
    ("settimeofday", 164), ("mount", 165), ("umount2", 166), ("swapon", 167),
    ("swapoff", 168), ("reboot", 169), ("sethostname", 170), ("setdomainname", 171),
    ("iopl", 172), ("ioperm", 173), ("create_module", 174), ("init_module", 175),
    ("delete_module", 176), ("get_kernel_syms", 177), ("query_module", 178), ("quotactl", 179),
    ("nfsservctl", 180), ("getpmsg", 181), ("putpmsg", 182), ("afs_syscall", 183),
    ("tuxcall", 184), ("security", 185), ("gettid", 186), ("readahead", 187),
    ("setxattr", 188), ("lsetxattr", 189), ("fsetxattr", 190), ("getxattr", 191),
    ("lgetxattr", 192), ("fgetxattr", 193), ("listxattr", 194), ("llistxattr", 195),
    ("flistxattr", 196), ("removexattr", 197), ("lremovexattr", 198), ("fremovexattr", 199),
    ("tkill", 200), ("time", 201), ("futex", 202), ("sched_setaffinity", 203),
    ("sched_getaffinity", 204), ("set_thread_area", 205), ("io_setup", 206), ("io_destroy", 207),
    ("io_getevents", 208), ("io_submit", 209), ("io_cancel", 210), ("get_thread_area", 211),
    ("lookup_dcookie", 212), ("epoll_create", 213), ("epoll_ctl_old", 214), ("epoll_wait_old", 215),
    ("remap_file_pages", 216), ("getdents64", 217), ("set_tid_address", 218), ("restart_syscall", 219),
    ("semtimedop", 220), ("fadvise64", 221), ("timer_create", 222), ("timer_settime", 223),
    ("timer_gettime", 224), ("timer_getoverrun", 225), ("timer_delete", 226), ("clock_settime", 227),
    ("clock_gettime", 228), ("clock_getres", 229), ("clock_nanosleep", 230), ("exit_group", 231),
    ("epoll_wait", 232), ("epoll_ctl", 233), ("tgkill", 234), ("utimes", 235),
    ("vserver", 236), ("mbind", 237), ("set_mempolicy", 238), ("get_mempolicy", 239),
    ("mq_open", 240), ("mq_unlink", 241), ("mq_timedsend", 242), ("mq_timedreceive", 243),
    ("mq_notify", 244), ("mq_getsetattr", 245), ("kexec_load", 246), ("waitid", 247),
    ("add_key", 248), ("request_key", 249), ("keyctl", 250), ("ioprio_set", 251),
    ("ioprio_get", 252), ("inotify_init", 253), ("inotify_add_watch", 254), ("inotify_rm_watch", 255),
    ("migrate_pages", 256), ("openat", 257), ("mkdirat", 258), ("mknodat", 259),
    ("fchownat", 260), ("futimesat", 261), ("newfstatat", 262), ("unlinkat", 263),
    ("renameat", 264), ("linkat", 265), ("symlinkat", 266), ("readlinkat", 267),
    ("fchmodat", 268), ("faccessat", 269), ("pselect6", 270), ("ppoll", 271),
    ("unshare", 272), ("set_robust_list", 273), ("get_robust_list", 274), ("splice", 275),
    ("tee", 276), ("sync_file_range", 277), ("vmsplice", 278), ("move_pages", 279),
    ("utimensat", 280), ("epoll_pwait", 281), ("signalfd", 282), ("timerfd_create", 283),
    ("eventfd", 284), ("fallocate", 285), ("timerfd_settime", 286), ("timerfd_gettime", 287),
    ("accept4", 288), ("signalfd4", 289), ("eventfd2", 290), ("epoll_create1", 291),
    ("dup3", 292), ("pipe2", 293), ("inotify_init1", 294), ("preadv", 295),
    ("pwritev", 296), ("rt_tgsigqueueinfo", 297), ("perf_event_open", 298), ("recvmmsg", 299),
    ("fanotify_init", 300), ("fanotify_mark", 301), ("prlimit64", 302), ("name_to_handle_at", 303),
    ("open_by_handle_at", 304), ("clock_adjtime", 305), ("syncfs", 306), ("sendmmsg", 307),
    ("setns", 308), ("getcpu", 309), ("process_vm_readv", 310), ("process_vm_writev", 311),
    ("kcmp", 312), ("finit_module", 313), ("sched_setattr", 314), ("sched_getattr", 315),
    ("renameat2", 316), ("seccomp", 317), ("getrandom", 318), ("memfd_create", 319),
    ("kexec_file_load", 320), ("bpf", 321), ("execveat", 322), ("userfaultfd", 323),
    ("membarrier", 324), ("mlock2", 325), ("copy_file_range", 326), ("preadv2", 327),
    ("pwritev2", 328), ("pkey_mprotect", 329), ("pkey_alloc", 330), ("pkey_free", 331),
    ("statx", 332), ("io_pgetevents", 333), ("rseq", 334), ("pidfd_send_signal", 424),
    ("io_uring_setup", 425), ("io_uring_enter", 426), ("io_uring_register", 427), ("open_tree", 428),
    ("move_mount", 429), ("fsopen", 430), ("fsconfig", 431), ("fsmount", 432),
    ("fspick", 433), ("pidfd_open", 434), ("clone3", 435), ("close_range", 436),
    ("openat2", 437), ("pidfd_getfd", 438), ("faccessat2", 439), ("process_madvise", 440),
    ("epoll_pwait2", 441), ("mount_setattr", 442), ("quotactl_fd", 443), ("landlock_create_ruleset", 444),
    ("landlock_add_rule", 445), ("landlock_restrict_self", 446), ("memfd_secret", 447), ("process_mrelease", 448),
    ("futex_waitv", 449), ("set_mempolicy_home_node", 450), ("cachestat", 451), ("fchmodat2", 452),
    ("map_shadow_stack", 453), ("futex_wake", 454), ("futex_wait", 455), ("futex_requeue", 456),
    ("statmount", 457), ("listmount", 458), ("lsm_get_self_attr", 459), ("lsm_set_self_attr", 460),
    ("lsm_list_modules", 461)
  ]

def numberOf (name : String) : Option Nat :=
  (syscallNumbers.find? (·.1 == name)).map (·.2)

def nameOf (nr : Nat) : Option String :=
  (syscallNumbers.find? (·.2 == nr)).map (·.1)

/-- 預設動作（allowlist 未命中時）。 -/
inductive Action where
  | errno (code : Nat := 1)   -- SECCOMP_RET_ERRNO，預設 EPERM(1)
  | kill                      -- SECCOMP_RET_KILL_PROCESS
deriving Repr, DecidableEq, Inhabited

structure Profile where
  name : String := "custom"
  defaultAction : Action := .errno 1
  allow : List String := []
  extraAllow : List String := []
  extraDeny : List String := []
deriving Repr, Inhabited

/-- Docker 預設 profile 子集的 allowlist（名稱）。 -/
def dockerAllow : List String := [
  "read", "write", "open", "close", "stat", "fstat", "lstat", "poll",
  "lseek", "mmap", "mprotect", "munmap", "brk", "rt_sigaction",
  "rt_sigprocmask", "rt_sigreturn", "ioctl", "pread64", "pwrite64",
  "readv", "writev", "access", "pipe", "select", "sched_yield",
  "mremap", "msync", "mincore", "madvise", "shmget", "shmat", "shmctl",
  "dup", "dup2", "pause", "nanosleep", "getitimer", "alarm", "setitimer",
  "getpid", "sendfile", "socket", "connect", "accept", "sendto",
  "recvfrom", "sendmsg", "recvmsg", "shutdown", "bind", "listen",
  "getsockname", "getpeername", "socketpair", "setsockopt", "getsockopt",
  "clone", "fork", "vfork", "execve", "exit", "wait4", "kill", "uname",
  "semget", "semop", "semctl", "shmdt", "msgget", "msgsnd", "msgrcv",
  "msgctl", "fcntl", "flock", "fsync", "fdatasync", "truncate",
  "ftruncate", "getdents", "getcwd", "chdir", "fchdir", "rename",
  "mkdir", "rmdir", "creat", "link", "unlink", "symlink", "readlink",
  "chmod", "fchmod", "chown", "fchown", "lchown", "umask", "gettimeofday",
  "getrlimit", "getrusage", "sysinfo", "times", "getuid", "getgid",
  "setuid", "setgid", "geteuid", "getegid", "setpgid", "getppid",
  "getpgrp", "setsid", "setreuid", "setregid", "getgroups", "setgroups",
  "setresuid", "getresuid", "setresgid", "getresgid", "getpgid",
  "setfsuid", "setfsgid", "getsid", "capget", "capset", "rt_sigpending",
  "rt_sigtimedwait", "rt_sigqueueinfo", "rt_sigsuspend", "sigaltstack",
  "utime", "mknod", "statfs", "fstatfs", "getpriority", "setpriority",
  "sched_setparam", "sched_getparam", "sched_setscheduler",
  "sched_getscheduler", "sched_get_priority_max", "sched_get_priority_min",
  "sched_rr_get_interval", "mlock", "munlock", "mlockall", "munlockall",
  "prctl", "arch_prctl", "setrlimit", "sync", "gettid", "readahead",
  "setxattr", "lsetxattr", "fsetxattr", "getxattr", "lgetxattr",
  "fgetxattr", "listxattr", "llistxattr", "flistxattr", "removexattr",
  "lremovexattr", "fremovexattr", "tkill", "time", "futex",
  "sched_setaffinity", "sched_getaffinity", "set_thread_area", "io_setup",
  "io_destroy", "io_getevents", "io_submit", "io_cancel",
  "get_thread_area", "lookup_dcookie", "epoll_create", "remap_file_pages",
  "getdents64", "set_tid_address", "restart_syscall", "semtimedop",
  "fadvise64", "timer_create", "timer_settime", "timer_gettime",
  "timer_getoverrun", "timer_delete", "clock_gettime", "clock_getres",
  "clock_nanosleep", "exit_group", "epoll_wait", "epoll_ctl", "tgkill",
  "utimes", "mbind", "set_mempolicy", "get_mempolicy", "mq_open",
  "mq_unlink", "mq_timedsend", "mq_timedreceive", "mq_notify",
  "mq_getsetattr", "waitid", "ioprio_set", "ioprio_get", "inotify_init",
  "inotify_add_watch", "inotify_rm_watch", "migrate_pages", "openat",
  "mkdirat", "mknodat", "fchownat", "futimesat", "newfstatat", "unlinkat",
  "renameat", "linkat", "symlinkat", "readlinkat", "fchmodat", "faccessat",
  "pselect6", "ppoll", "set_robust_list", "get_robust_list", "splice",
  "tee", "sync_file_range", "vmsplice", "move_pages", "utimensat",
  "epoll_pwait", "signalfd", "timerfd_create", "eventfd", "fallocate",
  "timerfd_settime", "timerfd_gettime", "accept4", "signalfd4", "eventfd2",
  "epoll_create1", "dup3", "pipe2", "inotify_init1", "preadv", "pwritev",
  "rt_tgsigqueueinfo", "recvmmsg", "prlimit64", "syncfs", "sendmmsg",
  "getcpu", "seccomp", "getrandom", "memfd_create", "membarrier", "mlock2",
  "copy_file_range", "preadv2", "pwritev2", "pkey_mprotect", "pkey_alloc",
  "pkey_free", "statx", "io_pgetevents", "rseq", "pidfd_send_signal",
  "pidfd_open", "clone3", "close_range", "openat2", "faccessat2",
  "process_madvise", "epoll_pwait2", "landlock_create_ruleset",
  "landlock_add_rule", "landlock_restrict_self", "cachestat", "fchmodat2" ]

/-- Docker 預設風格 profile（容器預設套用）。 -/
def dockerDefault : Profile :=
  { name := "docker-default-ish", allow := dockerAllow }

/-- 最小運算 profile（無網路、無 openat）。 -/
def strict : Profile :=
  { name := "strict",
    allow := ["read", "write", "close", "fstat", "mmap", "mprotect",
      "munmap", "brk", "rt_sigaction", "rt_sigprocmask", "rt_sigreturn",
      "pread64", "writev", "lseek", "nanosleep", "clock_gettime",
      "clock_nanosleep", "exit", "exit_group", "getpid", "gettid",
      "futex", "sched_yield", "getrandom", "rseq", "set_tid_address",
      "set_robust_list", "arch_prctl", "prlimit64", "restart_syscall",
      "sigaltstack", "execve", "getuid", "geteuid", "getgid", "getegid",
      "uname", "gettimeofday", "times", "madvise", "membarrier"] }

/-- 明確擋下的高風險 syscall（文件/測試用；不在 allowlist 即擋）。 -/
def blockedExamples : List String := [
  "mount", "umount2", "pivot_root", "ptrace", "bpf", "keyctl", "add_key",
  "request_key", "unshare", "setns", "reboot", "kexec_load",
  "kexec_file_load", "init_module", "finit_module", "delete_module",
  "perf_event_open", "fanotify_init", "open_by_handle_at",
  "name_to_handle_at", "io_uring_setup", "io_uring_enter",
  "io_uring_register", "swapon", "swapoff", "sethostname", "setdomainname",
  "iopl", "ioperm", "quotactl", "acct", "settimeofday", "adjtimex",
  "clock_settime", "clock_adjtime", "syslog", "chroot", "personality",
  "userfaultfd", "process_vm_readv", "process_vm_writev", "kcmp",
  "open_tree", "move_mount", "fsopen", "fsconfig", "fsmount", "fspick",
  "mount_setattr", "quotactl_fd", "create_module", "get_kernel_syms",
  "query_module", "nfsservctl", "vhangup", "modify_ldt", "_sysctl",
  "uselib", "ustat", "sysfs", "sched_setattr", "pidfd_getfd",
  "memfd_secret", "lsm_set_self_attr" ]

/-- profile 中無法解析的 syscall 名稱（應為空，否則設定錯誤）。 -/
def Profile.unknownNames (p : Profile) : List String :=
  (p.allow ++ p.extraAllow ++ p.extraDeny).filter
    (fun n => (numberOf n).isNone)

/-- 生效的 allow 名稱（allow + extraAllow − extraDeny，去重排序）。 -/
def Profile.allowedNames (p : Profile) : List String :=
  let names := (p.allow ++ p.extraAllow).filter
    (fun n => !p.extraDeny.contains n)
  (names.foldl (fun acc n => if acc.contains n then acc else acc ++ [n]) [])
    |>.mergeSort (· < ·)

/-- 生效的 allow 編號（去重、遞增排序）。 -/
def Profile.resolvedNumbers (p : Profile) : List Nat :=
  let nums := p.allowedNames.filterMap numberOf
  (nums.foldl (fun acc n => if acc.contains n then acc else acc ++ [n]) [])
    |>.mergeSort (· < ·)

def Profile.allows (p : Profile) (name : String) : Bool :=
  p.allowedNames.contains name

/-- BPF 指令（與 shim 組裝一致，供稽核/文件）。 -/
structure BpfInsn where
  code : Nat
  jt : Nat
  jf : Nat
  k : Nat
deriving Repr, DecidableEq, Inhabited

-- BPF 常數（linux/filter.h / linux/seccomp.h / linux/audit.h）
def BPF_LD_W_ABS : Nat := 0x20
def BPF_JMP_JEQ_K : Nat := 0x15
def BPF_RET_K : Nat := 0x06
def AUDIT_ARCH_X86_64 : Nat := 0xC000003E
def SECCOMP_RET_ALLOW : Nat := 0x7fff0000
def SECCOMP_RET_KILL_PROCESS : Nat := 0x80000000
def SECCOMP_RET_ERRNO : Nat := 0x00050000
/-- seccomp_data 欄位 offset：nr=0、arch=4。 -/
def OFF_NR : Nat := 0
def OFF_ARCH : Nat := 4

def Action.retValue : Action → Nat
  | .errno code => SECCOMP_RET_ERRNO ||| (code &&& 0xffff)
  | .kill => SECCOMP_RET_KILL_PROCESS

/-- 由 profile 生成 BPF 程序：
    LD arch → JEQ x86_64（否則 KILL）→ LD nr →
    每個 allow 編號 JEQ→RET ALLOW → RET 預設動作。 -/
def Profile.bpfProgram (p : Profile) : List BpfInsn :=
  [ { code := BPF_LD_W_ABS, jt := 0, jf := 0, k := OFF_ARCH },
    { code := BPF_JMP_JEQ_K, jt := 1, jf := 0, k := AUDIT_ARCH_X86_64 },
    { code := BPF_RET_K, jt := 0, jf := 0, k := SECCOMP_RET_KILL_PROCESS },
    { code := BPF_LD_W_ABS, jt := 0, jf := 0, k := OFF_NR } ]
  ++ p.resolvedNumbers.flatMap (fun nr =>
      [ { code := BPF_JMP_JEQ_K, jt := 0, jf := 1, k := nr },
        { code := BPF_RET_K, jt := 0, jf := 0, k := SECCOMP_RET_ALLOW } ])
  ++ [ { code := BPF_RET_K, jt := 0, jf := 0, k := p.defaultAction.retValue } ]

/-- 傳給 C shim 的規格字串：`errno:<nr,nr,...>` 或 `kill:<...>`。
    errno code 非 1 時寫 `errno<code>:...`。 -/
def Profile.specString (p : Profile) : String :=
  let head := match p.defaultAction with
    | .errno 1 => "errno"
    | .errno code => s!"errno{code}"
    | .kill => "kill"
  head ++ ":" ++ String.intercalate ","
    (p.resolvedNumbers.map toString)

/-- OCI/Docker 風格 profile JSON（寫入 bundle/seccomp.json）。 -/
def Profile.toJson (p : Profile) : String :=
  let action := match p.defaultAction with
    | .errno _ => "SCMP_ACT_ERRNO"
    | .kill => "SCMP_ACT_KILL_PROCESS"
  let names := String.intercalate ", "
    (p.allowedNames.map fun n => s!"\"{n}\"")
  "{\n" ++
  s!"  \"defaultAction\": \"{action}\",\n" ++
  "  \"architectures\": [\"SCMP_ARCH_X86_64\"],\n" ++
  "  \"syscalls\": [\n" ++
  s!"    \{ \"names\": [{names}], \"action\": \"SCMP_ACT_ALLOW\" }\n" ++
  "  ]\n}\n"

theorem numberOf_mount : numberOf "mount" = some 165 := by native_decide
theorem numberOf_execve : numberOf "execve" = some 59 := by native_decide
theorem docker_unknown_empty : dockerDefault.unknownNames = [] := by
  native_decide
theorem strict_unknown_empty : strict.unknownNames = [] := by native_decide
theorem docker_allows_execve : dockerDefault.allows "execve" = true := by
  native_decide
theorem docker_blocks_mount : dockerDefault.allows "mount" = false := by
  native_decide
theorem docker_blocks_all_examples :
    blockedExamples.all (fun n => !dockerDefault.allows n) = true := by
  native_decide
theorem docker_allow_count :
    dockerDefault.resolvedNumbers.length > 180 := by native_decide
theorem deny_overrides_allow :
    ({ dockerDefault with extraDeny := ["socket"] }).allows "socket"
      = false := by native_decide
theorem extra_allow_works :
    ({ dockerDefault with extraAllow := ["ptrace"] }).allows "ptrace"
      = true := by native_decide
theorem strict_blocks_socket : strict.allows "socket" = false := by
  native_decide
theorem bpf_program_length :
    dockerDefault.bpfProgram.length
      = 5 + 2 * dockerDefault.resolvedNumbers.length := by native_decide
theorem bpf_program_head :
    (dockerDefault.bpfProgram[1]?).map (·.k) = some AUDIT_ARCH_X86_64 := by
  native_decide

end Ipc.Seccomp
