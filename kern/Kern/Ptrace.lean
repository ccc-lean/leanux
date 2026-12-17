import Kern.Elf
import Kern.StructDecode

/-! # Kern.Ptrace — strace 子集（leanux v1.3）

PTRACE_TRACEME/ATTACH + PTRACE_SYSCALL 進出追蹤（x86_64）：
- syscall 名稱表（/usr/include asm/unistd_64.h 全表）
- 字串參數讀取（pathname 類 syscall）與 read/write buf 預覽
- -f 跟隨 fork/vfork/clone（PTRACE_O_TRACE* + 事件訊息）
- -e trace= 名稱過濾、-c 統計（次數/錯誤數）
- attach 既有行程、detach

struct 參數解碼（v1.8，Kern.StructDecode）：sockaddr_in/in6/un、
stat/statx、timespec/timeval/itimerspec、pollfd 陣列、iovec 預覽；
input struct 在 enter 停點解、output struct（stat buf、accept 的
sockaddr、poll revents、read buf 等）在 exit 停點重解。

限制：x86_64 only（orig_rax/引數暫存器、struct 佈局）；訊號注入沿用 strace 慣例
（SIGSTOP/SIGTRAP 吞掉、其餘轉交）；restart_syscall 等
核心內部停點照常呈現；32 位元相容 syscall 未區分。
-/

namespace Kern

@[extern "leanux_kern_last_error"] opaque kernLastErrorFF : IO String
@[extern "leanux_kern_spawn_traced"]
opaque spawnTracedFF (argvJoined : @& String) : IO Int32
@[extern "leanux_kern_spawn"] opaque spawnFF (argvJoined : @& String) : IO Int32
@[extern "leanux_kern_wait_any"] opaque waitAnyFF : IO String
@[extern "leanux_kern_wait_pid"] opaque waitPidFF (pid : Int32) : IO Int32
@[extern "leanux_kern_attach"] opaque attachFF (pid : Int32) : IO Bool
@[extern "leanux_kern_detach"]
opaque detachFF (pid : Int32) (signo : Int32) : IO Bool
@[extern "leanux_kern_setoptions"]
opaque setoptionsFF (pid : Int32) (follow : UInt8) : IO Bool
@[extern "leanux_kern_syscall_cont"]
opaque syscallContFF (pid : Int32) (signo : Int32) : IO Bool
@[extern "leanux_kern_cont"]
opaque contFF (pid : Int32) (signo : Int32) : IO Bool
@[extern "leanux_kern_event_msg"] opaque eventMsgFF (pid : Int32) : IO Int64
@[extern "leanux_kern_getregs"] opaque getregsFF (pid : Int32) : IO String
@[extern "leanux_kern_peek_string"]
opaque peekStringFF (pid : Int32) (addr : UInt64) (maxlen : UInt32) : IO String
@[extern "leanux_kern_peek_bytes"]
opaque peekBytesFF (pid : Int32) (addr : UInt64) (len : UInt32) : IO String
@[extern "leanux_kern_kill"]
opaque killFF (pid : Int32) (signo : Int32) : IO Bool

/-- x86_64 syscall 名稱表（編號 → 名稱）。 -/
def syscallTable : Array (Nat × String) := #[
  (0, "read"),
  (1, "write"),
  (2, "open"),
  (3, "close"),
  (4, "stat"),
  (5, "fstat"),
  (6, "lstat"),
  (7, "poll"),
  (8, "lseek"),
  (9, "mmap"),
  (10, "mprotect"),
  (11, "munmap"),
  (12, "brk"),
  (13, "rt_sigaction"),
  (14, "rt_sigprocmask"),
  (15, "rt_sigreturn"),
  (16, "ioctl"),
  (17, "pread64"),
  (18, "pwrite64"),
  (19, "readv"),
  (20, "writev"),
  (21, "access"),
  (22, "pipe"),
  (23, "select"),
  (24, "sched_yield"),
  (25, "mremap"),
  (26, "msync"),
  (27, "mincore"),
  (28, "madvise"),
  (29, "shmget"),
  (30, "shmat"),
  (31, "shmctl"),
  (32, "dup"),
  (33, "dup2"),
  (34, "pause"),
  (35, "nanosleep"),
  (36, "getitimer"),
  (37, "alarm"),
  (38, "setitimer"),
  (39, "getpid"),
  (40, "sendfile"),
  (41, "socket"),
  (42, "connect"),
  (43, "accept"),
  (44, "sendto"),
  (45, "recvfrom"),
  (46, "sendmsg"),
  (47, "recvmsg"),
  (48, "shutdown"),
  (49, "bind"),
  (50, "listen"),
  (51, "getsockname"),
  (52, "getpeername"),
  (53, "socketpair"),
  (54, "setsockopt"),
  (55, "getsockopt"),
  (56, "clone"),
  (57, "fork"),
  (58, "vfork"),
  (59, "execve"),
  (60, "exit"),
  (61, "wait4"),
  (62, "kill"),
  (63, "uname"),
  (64, "semget"),
  (65, "semop"),
  (66, "semctl"),
  (67, "shmdt"),
  (68, "msgget"),
  (69, "msgsnd"),
  (70, "msgrcv"),
  (71, "msgctl"),
  (72, "fcntl"),
  (73, "flock"),
  (74, "fsync"),
  (75, "fdatasync"),
  (76, "truncate"),
  (77, "ftruncate"),
  (78, "getdents"),
  (79, "getcwd"),
  (80, "chdir"),
  (81, "fchdir"),
  (82, "rename"),
  (83, "mkdir"),
  (84, "rmdir"),
  (85, "creat"),
  (86, "link"),
  (87, "unlink"),
  (88, "symlink"),
  (89, "readlink"),
  (90, "chmod"),
  (91, "fchmod"),
  (92, "chown"),
  (93, "fchown"),
  (94, "lchown"),
  (95, "umask"),
  (96, "gettimeofday"),
  (97, "getrlimit"),
  (98, "getrusage"),
  (99, "sysinfo"),
  (100, "times"),
  (101, "ptrace"),
  (102, "getuid"),
  (103, "syslog"),
  (104, "getgid"),
  (105, "setuid"),
  (106, "setgid"),
  (107, "geteuid"),
  (108, "getegid"),
  (109, "setpgid"),
  (110, "getppid"),
  (111, "getpgrp"),
  (112, "setsid"),
  (113, "setreuid"),
  (114, "setregid"),
  (115, "getgroups"),
  (116, "setgroups"),
  (117, "setresuid"),
  (118, "getresuid"),
  (119, "setresgid"),
  (120, "getresgid"),
  (121, "getpgid"),
  (122, "setfsuid"),
  (123, "setfsgid"),
  (124, "getsid"),
  (125, "capget"),
  (126, "capset"),
  (127, "rt_sigpending"),
  (128, "rt_sigtimedwait"),
  (129, "rt_sigqueueinfo"),
  (130, "rt_sigsuspend"),
  (131, "sigaltstack"),
  (132, "utime"),
  (133, "mknod"),
  (134, "uselib"),
  (135, "personality"),
  (136, "ustat"),
  (137, "statfs"),
  (138, "fstatfs"),
  (139, "sysfs"),
  (140, "getpriority"),
  (141, "setpriority"),
  (142, "sched_setparam"),
  (143, "sched_getparam"),
  (144, "sched_setscheduler"),
  (145, "sched_getscheduler"),
  (146, "sched_get_priority_max"),
  (147, "sched_get_priority_min"),
  (148, "sched_rr_get_interval"),
  (149, "mlock"),
  (150, "munlock"),
  (151, "mlockall"),
  (152, "munlockall"),
  (153, "vhangup"),
  (154, "modify_ldt"),
  (155, "pivot_root"),
  (156, "_sysctl"),
  (157, "prctl"),
  (158, "arch_prctl"),
  (159, "adjtimex"),
  (160, "setrlimit"),
  (161, "chroot"),
  (162, "sync"),
  (163, "acct"),
  (164, "settimeofday"),
  (165, "mount"),
  (166, "umount2"),
  (167, "swapon"),
  (168, "swapoff"),
  (169, "reboot"),
  (170, "sethostname"),
  (171, "setdomainname"),
  (172, "iopl"),
  (173, "ioperm"),
  (174, "create_module"),
  (175, "init_module"),
  (176, "delete_module"),
  (177, "get_kernel_syms"),
  (178, "query_module"),
  (179, "quotactl"),
  (180, "nfsservctl"),
  (181, "getpmsg"),
  (182, "putpmsg"),
  (183, "afs_syscall"),
  (184, "tuxcall"),
  (185, "security"),
  (186, "gettid"),
  (187, "readahead"),
  (188, "setxattr"),
  (189, "lsetxattr"),
  (190, "fsetxattr"),
  (191, "getxattr"),
  (192, "lgetxattr"),
  (193, "fgetxattr"),
  (194, "listxattr"),
  (195, "llistxattr"),
  (196, "flistxattr"),
  (197, "removexattr"),
  (198, "lremovexattr"),
  (199, "fremovexattr"),
  (200, "tkill"),
  (201, "time"),
  (202, "futex"),
  (203, "sched_setaffinity"),
  (204, "sched_getaffinity"),
  (205, "set_thread_area"),
  (206, "io_setup"),
  (207, "io_destroy"),
  (208, "io_getevents"),
  (209, "io_submit"),
  (210, "io_cancel"),
  (211, "get_thread_area"),
  (212, "lookup_dcookie"),
  (213, "epoll_create"),
  (214, "epoll_ctl_old"),
  (215, "epoll_wait_old"),
  (216, "remap_file_pages"),
  (217, "getdents64"),
  (218, "set_tid_address"),
  (219, "restart_syscall"),
  (220, "semtimedop"),
  (221, "fadvise64"),
  (222, "timer_create"),
  (223, "timer_settime"),
  (224, "timer_gettime"),
  (225, "timer_getoverrun"),
  (226, "timer_delete"),
  (227, "clock_settime"),
  (228, "clock_gettime"),
  (229, "clock_getres"),
  (230, "clock_nanosleep"),
  (231, "exit_group"),
  (232, "epoll_wait"),
  (233, "epoll_ctl"),
  (234, "tgkill"),
  (235, "utimes"),
  (236, "vserver"),
  (237, "mbind"),
  (238, "set_mempolicy"),
  (239, "get_mempolicy"),
  (240, "mq_open"),
  (241, "mq_unlink"),
  (242, "mq_timedsend"),
  (243, "mq_timedreceive"),
  (244, "mq_notify"),
  (245, "mq_getsetattr"),
  (246, "kexec_load"),
  (247, "waitid"),
  (248, "add_key"),
  (249, "request_key"),
  (250, "keyctl"),
  (251, "ioprio_set"),
  (252, "ioprio_get"),
  (253, "inotify_init"),
  (254, "inotify_add_watch"),
  (255, "inotify_rm_watch"),
  (256, "migrate_pages"),
  (257, "openat"),
  (258, "mkdirat"),
  (259, "mknodat"),
  (260, "fchownat"),
  (261, "futimesat"),
  (262, "newfstatat"),
  (263, "unlinkat"),
  (264, "renameat"),
  (265, "linkat"),
  (266, "symlinkat"),
  (267, "readlinkat"),
  (268, "fchmodat"),
  (269, "faccessat"),
  (270, "pselect6"),
  (271, "ppoll"),
  (272, "unshare"),
  (273, "set_robust_list"),
  (274, "get_robust_list"),
  (275, "splice"),
  (276, "tee"),
  (277, "sync_file_range"),
  (278, "vmsplice"),
  (279, "move_pages"),
  (280, "utimensat"),
  (281, "epoll_pwait"),
  (282, "signalfd"),
  (283, "timerfd_create"),
  (284, "eventfd"),
  (285, "fallocate"),
  (286, "timerfd_settime"),
  (287, "timerfd_gettime"),
  (288, "accept4"),
  (289, "signalfd4"),
  (290, "eventfd2"),
  (291, "epoll_create1"),
  (292, "dup3"),
  (293, "pipe2"),
  (294, "inotify_init1"),
  (295, "preadv"),
  (296, "pwritev"),
  (297, "rt_tgsigqueueinfo"),
  (298, "perf_event_open"),
  (299, "recvmmsg"),
  (300, "fanotify_init"),
  (301, "fanotify_mark"),
  (302, "prlimit64"),
  (303, "name_to_handle_at"),
  (304, "open_by_handle_at"),
  (305, "clock_adjtime"),
  (306, "syncfs"),
  (307, "sendmmsg"),
  (308, "setns"),
  (309, "getcpu"),
  (310, "process_vm_readv"),
  (311, "process_vm_writev"),
  (312, "kcmp"),
  (313, "finit_module"),
  (314, "sched_setattr"),
  (315, "sched_getattr"),
  (316, "renameat2"),
  (317, "seccomp"),
  (318, "getrandom"),
  (319, "memfd_create"),
  (320, "kexec_file_load"),
  (321, "bpf"),
  (322, "execveat"),
  (323, "userfaultfd"),
  (324, "membarrier"),
  (325, "mlock2"),
  (326, "copy_file_range"),
  (327, "preadv2"),
  (328, "pwritev2"),
  (329, "pkey_mprotect"),
  (330, "pkey_alloc"),
  (331, "pkey_free"),
  (332, "statx"),
  (333, "io_pgetevents"),
  (334, "rseq"),
  (424, "pidfd_send_signal"),
  (425, "io_uring_setup"),
  (426, "io_uring_enter"),
  (427, "io_uring_register"),
  (428, "open_tree"),
  (429, "move_mount"),
  (430, "fsopen"),
  (431, "fsconfig"),
  (432, "fsmount"),
  (433, "fspick"),
  (434, "pidfd_open"),
  (435, "clone3"),
  (436, "close_range"),
  (437, "openat2"),
  (438, "pidfd_getfd"),
  (439, "faccessat2"),
  (440, "process_madvise"),
  (441, "epoll_pwait2"),
  (442, "mount_setattr"),
  (443, "quotactl_fd"),
  (444, "landlock_create_ruleset"),
  (445, "landlock_add_rule"),
  (446, "landlock_restrict_self"),
  (447, "memfd_secret"),
  (448, "process_mrelease"),
  (449, "futex_waitv"),
  (450, "set_mempolicy_home_node"),
  (451, "cachestat"),
  (452, "fchmodat2"),
  (453, "map_shadow_stack"),
  (454, "futex_wake"),
  (455, "futex_wait"),
  (456, "futex_requeue"),
  (457, "statmount"),
  (458, "listmount"),
  (459, "lsm_get_self_attr"),
  (460, "lsm_set_self_attr"),
  (461, "lsm_list_modules"),
]

def syscallName (nr : Nat) : String :=
  match syscallTable.find? (·.1 == nr) with
  | some (_, name) => name
  | none => s!"syscall_{nr}"

def syscallNumber (name : String) : Option Nat :=
  (syscallTable.find? (·.2 == name)).map (·.1)

structure Regs where
  origRax : Int
  args : Array Int   -- rdi rsi rdx r10 r8 r9
  rax : Int
  rip : Int
deriving Repr, Inhabited

def parseRegs (s : String) : Option Regs :=
  let parts := (s.splitOn " ").filterMap String.toInt?
  if parts.length == 9 then
    some { origRax := parts[0]!, args := (parts.drop 1 |>.take 6).toArray, rax := parts[7]!, rip := parts[8]! }
  else none

structure TraceOptions where
  followFork : Bool := false
  filter : List String := []       -- 空 = 全部；-e trace=a,b
  summaryOnly : Bool := false      -- -c
  maxEvents : Nat := 100000
  print : Bool := true
deriving Repr, Inhabited

structure TraceEvent where
  pid : Int32
  nr : Nat
  name : String
  argsText : String
  ret : Int
  isError : Bool
deriving Repr, Inhabited

structure TraceResult where
  exitCode : Int32        -- 主行程 exit code；被訊號殺為 128+sig
  events : Array TraceEvent
  stats : Array (String × Nat × Nat)  -- 名稱, 次數, 錯誤數（依名稱排序）
deriving Repr, Inhabited

/-- pathname 在第幾個引數（0-based）；不在表內回 none。 -/
def pathArgIndex (name : String) : Option Nat :=
  match name with
  | "open" | "creat" | "stat" | "lstat" | "access" | "execve" | "chdir"
  | "mkdir" | "rmdir" | "unlink" | "readlink" | "chmod" | "chown"
  | "truncate" | "mknod" | "utime" | "mount" | "umount2" | "swapon"
  | "swapoff" | "acct" | "chroot" | "lchown" | "lgetxattr" | "llistxattr"
  | "lremovexattr" | "lsetxattr" | "getxattr" | "listxattr" | "removexattr"
  | "setxattr" | "statfs" | "uselib" | "personality" => some 0
  | "openat" | "newfstatat" | "faccessat" | "mkdirat" | "unlinkat"
  | "readlinkat" | "fchmodat" | "fchownat" | "mknodat" | "utimensat"
  | "execveat" | "name_to_handle_at" | "open_by_handle_at" | "statx" => some 1
  | "rename" | "link" | "symlink" => some 0
  | "renameat" | "linkat" | "symlinkat" | "renameat2" => some 1
  | _ => none

/-- 常見 syscall 引數個數（顯示用）；未列者顯示至多 4 個非零引數。 -/
def syscallArity (name : String) : Nat :=
  match name with
  | "nanosleep" | "clock_gettime" | "clock_getres" | "clock_settime"
  | "gettimeofday" | "timerfd_gettime" | "accept" | "listen" => 2
  | "statx" | "select" => 5
  | "ppoll" | "pselect6" | "accept4" | "clock_nanosleep"
  | "timerfd_settime" | "utimensat" | "preadv" | "pwritev" => 4
  | "sendto" | "recvfrom" | "sendmsg" | "recvmsg" => 6
  | "connect" | "bind" | "getsockname" | "getpeername" | "poll"
  | "readv" | "writev" | "futimesat" => 3
  | "exit" | "exit_group" | "close" | "brk" | "dup" | "fsync" | "fdatasync"
  | "getpid" | "getuid" | "geteuid" | "getgid" | "getegid" | "gettid"
  | "sched_yield" | "pause" | "sync" | "umask" | "chdir" | "rmdir"
  | "unlink" | "getppid" | "setsid" | "vfork" | "fork" => 1
  | "read" | "write" | "open" | "lseek" | "mprotect" | "ioctl" | "fcntl"
  | "execve" | "mmap" | "munmap" | "rt_sigaction" | "rt_sigprocmask"
  | "getcwd" | "pipe" | "pipe2"
  | "socket" | "setsockopt" | "getsockopt" | "clone" | "wait4"
  | "kill" | "tgkill" | "access" | "stat" | "fstat" | "lstat"
  | "readlink" | "mkdir" | "rename" | "link" | "symlink" | "chmod"
  | "fchmod" | "chown" | "truncate" | "ftruncate" | "getdents64"
  | "pread64" | "pwrite64"
  | "epoll_wait" | "epoll_ctl" | "futex" | "set_tid_address"
  | "set_robust_list" | "prlimit64" | "getrandom" | "rseq" => 3
  | "openat" | "newfstatat" | "faccessat" | "mkdirat" | "unlinkat"
  | "readlinkat" | "renameat" | "linkat" | "symlinkat" | "arch_prctl"
  | "prctl" | "seccomp" | "landlock_create_ruleset" => 4
  | _ => 4

private def hexAddr (v : Int) : String :=
  if v == 0 then "NULL" else s!"0x{String.ofList (Nat.toDigits 16 v.toNat)}"

private def fmtArg (v : Int) : String :=
  if v == 4294967196 || v == -100 then "AT_FDCWD"
  else if v >= 0 && v < 100000 then toString v else hexAddr v

/-- struct 引數種類（v1.8 解碼）。 -/
inductive StructKind where
  | sockaddr (lenIdx : Nat) (lenIsPtr : Bool)  -- 長度引數位置/是否指標
  | stat | statx | timespec | timeval | itimerspec
  | timespec2 | timeval2                       -- 陣列 2 個（utimensat 等）
  | pollfds (countIdx : Nat)
  | iovec (countIdx : Nat)
deriving Repr, DecidableEq, Inhabited

/-- syscall 的 struct 引數表：(引數索引, 種類, 在 exit 停點解碼)。
    exit=true 為 output struct（enter 時內容未定）。 -/
def structArgs (name : String) : List (Nat × StructKind × Bool) :=
  match name with
  | "connect" | "bind" => [(1, .sockaddr 2 false, false)]
  | "sendto" => [(4, .sockaddr 5 false, false)]
  | "accept" | "accept4" | "getsockname" | "getpeername" =>
      [(1, .sockaddr 2 true, true)]
  | "recvfrom" => [(4, .sockaddr 5 true, true)]
  | "stat" | "lstat" | "fstat" => [(1, .stat, true)]
  | "newfstatat" => [(2, .stat, true)]
  | "statx" => [(4, .statx, true)]
  | "nanosleep" => [(0, .timespec, false), (1, .timespec, true)]
  | "clock_nanosleep" => [(2, .timespec, false), (3, .timespec, true)]
  | "clock_gettime" | "clock_getres" => [(1, .timespec, true)]
  | "clock_settime" => [(1, .timespec, false)]
  | "gettimeofday" => [(0, .timeval, true)]
  | "utimensat" => [(2, .timespec2, false)]
  | "futimesat" => [(2, .timeval2, false)]
  | "timerfd_settime" => [(2, .itimerspec, false), (3, .itimerspec, true)]
  | "timerfd_gettime" => [(1, .itimerspec, true)]
  | "poll" => [(0, .pollfds 1, true)]
  | "ppoll" => [(0, .pollfds 1, true), (2, .timespec, false)]
  | "select" => [(4, .timeval, false)]
  | "pselect6" => [(4, .timespec, false)]
  | "writev" | "pwritev" | "pwritev2" => [(1, .iovec 2, false)]
  | "readv" | "preadv" | "preadv2" => [(1, .iovec 2, true)]
  | _ => []

/-- 是否有 exit 停點要重解的 output struct（或 read buf）。 -/
def hasExitStruct (name : String) : Bool :=
  name == "read" || (structArgs name).any (·.2.2)

private def decodeStructArg (pid : Int32) (regs : Regs) (idx : Nat)
    (kind : StructKind) (isExit : Bool) : IO String := do
  let addr := regs.args[idx]?.getD 0
  if addr == 0 then return "NULL"
  match kind with
  | .sockaddr lenIdx lenIsPtr =>
    let lenVal := regs.args[lenIdx]?.getD 0
    let addrLen ← if lenIsPtr then do
        let raw ← peekRaw pid lenVal 4
        pure (rdU32 raw 0)
      else pure lenVal.toNat
    let raw ← peekRaw pid addr 128
    if raw.size < 2 then return hexAddr addr
    return decodeSockaddr raw addrLen
  | .stat =>
    let raw ← peekRaw pid addr 144
    return if raw.size < 120 then hexAddr addr else decodeStat raw
  | .statx =>
    let raw ← peekRaw pid addr 256
    return if raw.size < 144 then hexAddr addr else decodeStatx raw
  | .timespec =>
    let raw ← peekRaw pid addr 16
    return if raw.size < 16 then hexAddr addr else decodeTimespec raw
  | .timeval =>
    let raw ← peekRaw pid addr 16
    return if raw.size < 16 then hexAddr addr else decodeTimeval raw
  | .itimerspec =>
    let raw ← peekRaw pid addr 32
    return if raw.size < 32 then hexAddr addr else decodeItimerspec raw
  | .timespec2 =>
    let raw ← peekRaw pid addr 32
    return if raw.size < 32 then hexAddr addr
      else s!"[{decodeTimespec raw 0}, {decodeTimespec raw 16}]"
  | .timeval2 =>
    let raw ← peekRaw pid addr 32
    return if raw.size < 32 then hexAddr addr
      else s!"[{decodeTimeval raw 0}, {decodeTimeval raw 16}]"
  | .pollfds countIdx =>
    let count := (regs.args[countIdx]?.getD 0).toNat
    let raw ← peekRaw pid addr (min count 16 * 8)
    return if raw.isEmpty && count > 0 then hexAddr addr
      else decodePollfds raw count isExit
  | .iovec countIdx =>
    let count := (regs.args[countIdx]?.getD 0).toNat
    let raw ← peekRaw pid addr (min count 8 * 16)
    if raw.isEmpty && count > 0 then return hexAddr addr
    let mut items : List String := []
    for (base, len) in decodeIovecHeaders raw count do
      let preview ← if base == 0 then pure ""
        else peekBytesFF pid base.toUInt64 (min len 32).toUInt32
      items := items ++ [s!"\{iov_base=\"{preview}\", iov_len={len}}"]
    let suffix := if count > 8 then ", ..." else ""
    return s!"[{String.intercalate ", " items}{suffix}]"

/-- 組裝引數字串：pathname 類讀字串、read/write 預覽 buf、
    struct 引數解碼（enter 解 input、exit 解 output）、其餘數字/位址。
    ret 僅 exit 停點用（read buf 長度）。 -/
def formatArgsAt (pid : Int32) (name : String) (regs : Regs)
    (isExit : Bool) (ret : Int := 0) : IO String := do
  let mut parts : Array String := #[]
  for i in [0:syscallArity name] do
    let v := regs.args[i]?.getD 0
    match (structArgs name).find? (·.1 == i) with
    | some (_, kind, decodeAtExit) =>
      -- pollfds enter 也先解 events（revents exit 才補）
      if decodeAtExit && !isExit && kind != .pollfds 1 then
        parts := parts.push (hexAddr v)
      else
        parts := parts.push (← decodeStructArg pid regs i kind isExit)
    | none =>
      if pathArgIndex name == some i && v != 0 then
        let s ← peekStringFF pid v.toNat.toUInt64 256
        parts := parts.push s!"\"{s}\""
      else if (name == "write" && i == 1) && v != 0 then
        let len := min (regs.args[2]?.getD 0).toNat 64
        let s ← peekBytesFF pid v.toNat.toUInt64 len.toUInt32
        parts := parts.push s!"\"{s}\""
      else if isExit && name == "read" && i == 1 && v != 0 && ret > 0 then
        let s ← peekBytesFF pid v.toNat.toUInt64
          (min ret.toNat 64).toUInt32
        parts := parts.push s!"\"{s}\""
      else
        parts := parts.push (fmtArg v)
  return String.intercalate ", " parts.toList

/-- enter 停點引數字串（相容舊 API）。 -/
def formatArgs (pid : Int32) (name : String) (regs : Regs) : IO String :=
  formatArgsAt pid name regs false

private structure Pending where
  nr : Nat
  name : String
  argsText : String
  regs : Regs

/-- 追蹤迴圈核心：mainPid 已處於 stopped 狀態且已 setoptions。
    直到所有被追蹤行程結束（wait 回 ECHILD）或達 maxEvents。 -/
private def traceLoop (mainPid : Int32) (opts : TraceOptions) :
    IO TraceResult := do
  let mut pending : Array (Int32 × Pending) := #[]
  let mut events : Array TraceEvent := #[]
  let mut exitCode : Int32 := 0
  let mut alive : Array Int32 := #[mainPid]
  -- 先讓主行程跑到第一個 syscall 停點
  let _ ← syscallContFF mainPid 0
  let mut steps := 0
  while !alive.isEmpty && steps < opts.maxEvents * 4 + 1000 do
    steps := steps + 1
    let w ← waitAnyFF
    if w.isEmpty then break
    let parts := w.splitOn " "
    let pid : Int32 := (parts[0]?.bind String.toInt?).getD 0 |>.toInt32
    let status : Nat := (parts[1]?.bind String.toNat?).getD 0
    if status % 256 == 0x7f then
      -- stopped：signal = (status >> 8) & 0xff
      let sig := (status / 256) % 256
      let event := (status / 65536) % 256
      if event != 0 then
        -- PTRACE_EVENT_*：1 FORK, 2 VFORK, 3 CLONE, 4 EXEC, 6 EXIT
        if event == 1 || event == 2 || event == 3 then
          let child ← eventMsgFF pid
          if child > 0 && !alive.contains child.toInt32 then
            alive := alive.push child.toInt32
            -- 新子行程出生即 stopped（SIGSTOP），由迴圈統一續跑
        let _ ← syscallContFF pid 0
      else if sig == 0x85 then
        -- SIGTRAP|0x80：syscall 停點
        match pending.find? (·.1 == pid) with
        | none =>
          -- enter
          let regsStr ← getregsFF pid
          match parseRegs regsStr with
          | some regs =>
            let nr := regs.origRax.toNat
            let name := syscallName nr
            let argsText ← formatArgs pid name regs
            pending := pending.push (pid, { nr, name, argsText, regs })
          | none => pure ()
          let _ ← syscallContFF pid 0
        | some (_, p) =>
          -- exit
          pending := pending.filter (·.1 != pid)
          let regsStr ← getregsFF pid
          let ret := (parseRegs regsStr).map (·.rax) |>.getD 0
          let isError := ret < 0 && ret >= -4095
          -- output struct 在 exit 停點重解（成功時內容才有效）
          let argsText ← if hasExitStruct p.name && !isError then
              formatArgsAt pid p.name p.regs true ret
            else pure p.argsText
          if opts.filter.isEmpty || opts.filter.contains p.name then
            let ev : TraceEvent := { pid := pid, nr := p.nr, name := p.name, argsText := argsText, ret := ret, isError := isError }
            events := events.push ev
            if opts.print && !opts.summaryOnly then
              let pfx := if opts.followFork then s!"[{pid}] " else ""
              IO.println s!"{pfx}{p.name}({argsText}) = {ret}"
          let _ ← syscallContFF pid 0
      else if sig == 5 || sig == 19 then
        -- SIGTRAP / SIGSTOP：吞掉（exec 後 trap、fork 子行程初始 stop）
        let _ ← syscallContFF pid 0
      else
        -- 其他訊號：轉交給 tracee
        if opts.print && !opts.summaryOnly then
          IO.println s!"--- SIG{sig} ---"
        let _ ← syscallContFF pid sig.toInt32
    else if status % 128 == 0 then
      -- exited：code = status >> 8；pending（如 exit_group）補記事件
      match pending.find? (·.1 == pid) with
      | some (_, p) =>
        if opts.filter.isEmpty || opts.filter.contains p.name then
          events := events.push { pid := pid, nr := p.nr, name := p.name, argsText := p.argsText, ret := 0, isError := false }
          if opts.print && !opts.summaryOnly then
            IO.println s!"{p.name}({p.argsText}) = ?"
      | none => pure ()
      let code := (status / 256) % 256
      if pid == mainPid then exitCode := code.toInt32
      alive := alive.filter (· != pid)
      pending := pending.filter (·.1 != pid)
      if opts.print && !opts.summaryOnly then
        IO.println s!"+++ exited with {code} +++"
    else
      -- killed by signal：sig = status & 0x7f
      let sig := status % 128
      if pid == mainPid then exitCode := 128 + sig.toInt32
      alive := alive.filter (· != pid)
      pending := pending.filter (·.1 != pid)
      if opts.print && !opts.summaryOnly then
        IO.println s!"+++ killed by SIG{sig} +++"
  -- 統計
  let mut stats : Array (String × Nat × Nat) := #[]
  for ev in events do
    match stats.findIdx? (·.1 == ev.name) with
    | some i =>
      let (n, c, e) := stats[i]!
      stats := stats.set! i (n, c + 1, e + (if ev.isError then 1 else 0))
    | none => stats := stats.push (ev.name, 1, if ev.isError then 1 else 0)
  stats := stats.qsort (·.1 < ·.1)
  if opts.summaryOnly && opts.print then
    IO.println "% calls errors syscall"
    IO.println "------ ------ ------ ----------------"
    for (n, c, e) in stats do
      IO.println s!"{c}\t{e}\t{n}"
  return { exitCode, events, stats }

/-- 追蹤執行命令（strace cmd args...）。 -/
def traceCommand (argv : List String) (opts : TraceOptions := {}) :
    IO TraceResult := do
  if argv.isEmpty then throw (IO.userError "traceCommand: 空 argv")
  let pid ← spawnTracedFF (String.intercalate "\x1f" argv)
  if pid < 0 then
    throw (IO.userError s!"spawn_traced 失敗：{← kernLastErrorFF}")
  let _ ← waitPidFF pid          -- 初始 SIGSTOP
  let _ ← setoptionsFF pid (if opts.followFork then 1 else 0)
  traceLoop pid opts

/-- attach 既有行程追蹤至其結束（strace -p pid）。 -/
def traceAttach (pid : Int32) (opts : TraceOptions := {}) :
    IO TraceResult := do
  unless ← attachFF pid do
    throw (IO.userError s!"PTRACE_ATTACH {pid} 失敗：{← kernLastErrorFF}")
  let _ ← waitPidFF pid          -- attach 觸發的 SIGSTOP
  let _ ← setoptionsFF pid (if opts.followFork then 1 else 0)
  traceLoop pid opts

/-- spawn 不追蹤（attach 測試/工具用）。 -/
def spawnPlain (argv : List String) : IO Int32 := do
  let pid ← spawnFF (String.intercalate "\x1f" argv)
  if pid < 0 then throw (IO.userError s!"spawn 失敗：{← kernLastErrorFF}")
  return pid

theorem syscallName_read : syscallName 0 = "read" := by native_decide
theorem syscallName_execve : syscallName 59 = "execve" := by native_decide
theorem syscallNumber_write : syscallNumber "write" = some 1 := by native_decide
theorem syscallTable_size : syscallTable.size > 300 := by native_decide
theorem pathArg_openat : pathArgIndex "openat" = some 1 := by native_decide

end Kern
