/* leanux_sandbox_shim.c — seccomp / landlock / dbus unix connect 薄 shim（v0.6）
 * 符號前綴 leanux_sandbox_。seccomp 用 raw BPF（不依賴 libseccomp）。 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/prctl.h>
#include <sys/socket.h>
#include <sys/syscall.h>
#include <sys/types.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <unistd.h>
#include <lean/lean.h>
static lean_obj_res ok_i32(int32_t v){return lean_io_result_mk_ok(lean_box_uint32((uint32_t)v));}
#include <linux/audit.h>
#include <linux/filter.h>
#include <linux/seccomp.h>

#ifndef SECCOMP_SET_MODE_FILTER
#define SECCOMP_SET_MODE_FILTER 1
#endif
#ifndef SECCOMP_RET_KILL_PROCESS
#define SECCOMP_RET_KILL_PROCESS 0x80000000U
#endif

/* ---- unix connect（path 或 abstract）---- */
static int32_t unix_connect_impl(const char *path, int abstract_) {
  int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
  if (fd < 0) return -1;
  struct sockaddr_un addr; memset(&addr, 0, sizeof addr);
  addr.sun_family = AF_UNIX;
  size_t len = strlen(path);
  if (len >= sizeof addr.sun_path - 1) { close(fd); return -1; }
  socklen_t alen;
  if (abstract_) {
    addr.sun_path[0] = '\0';
    memcpy(addr.sun_path + 1, path, len);
    alen = (socklen_t)(offsetof(struct sockaddr_un, sun_path) + 1 + len);
  } else {
    memcpy(addr.sun_path, path, len + 1);
    alen = (socklen_t)(offsetof(struct sockaddr_un, sun_path) + len + 1);
  }
  if (connect(fd, (struct sockaddr *)&addr, alen) < 0) { close(fd); return -1; }
  return fd;
}


/* ---- seccomp ---- */
/* profile 0 strict：無 open/openat；profile 1 server：允許 openat 等唯讀檔案操作 */
static const int allow_base[] = {
  __NR_read, __NR_write, __NR_close, __NR_fstat, __NR_mmap, __NR_mprotect,
  __NR_munmap, __NR_brk, __NR_rt_sigaction, __NR_rt_sigprocmask, __NR_rt_sigreturn,
  __NR_ioctl, __NR_pread64, __NR_writev, __NR_access, __NR_pipe, __NR_pipe2,
  __NR_select, __NR_pselect6, __NR_poll, __NR_ppoll, __NR_sched_yield,
  __NR_mremap, __NR_madvise, __NR_dup, __NR_dup2, __NR_dup3, __NR_nanosleep,
  __NR_clock_gettime, __NR_clock_nanosleep, __NR_getpid, __NR_gettid,
  __NR_getuid, __NR_geteuid, __NR_getgid, __NR_getegid, __NR_getppid,
  __NR_socket, __NR_connect, __NR_accept, __NR_accept4, __NR_sendto,
  __NR_recvfrom, __NR_sendmsg, __NR_recvmsg, __NR_shutdown, __NR_bind,
  __NR_listen, __NR_getsockname, __NR_getpeername, __NR_socketpair,
  __NR_setsockopt, __NR_getsockopt, __NR_clone, __NR_fork, __NR_vfork,
  __NR_execve, __NR_exit, __NR_exit_group, __NR_wait4, __NR_kill, __NR_tgkill,
  __NR_uname, __NR_fcntl, __NR_fsync, __NR_fdatasync, __NR_getcwd,
  __NR_readlink, __NR_readlinkat, __NR_gettimeofday, __NR_times,
  __NR_getpgid, __NR_setpgid, __NR_setsid, __NR_prctl, __NR_arch_prctl,
  __NR_set_tid_address, __NR_futex, __NR_sched_getaffinity,
  __NR_sched_setaffinity, __NR_epoll_create, __NR_epoll_create1,
  __NR_epoll_wait, __NR_epoll_pwait, __NR_epoll_ctl, __NR_eventfd2,
  __NR_timerfd_create, __NR_timerfd_settime, __NR_signalfd4,
  __NR_set_robust_list, __NR_get_robust_list, __NR_getcpu, __NR_rseq,
  __NR_membarrier, __NR_getrandom, __NR_statx, __NR_newfstatat, __NR_lseek,
  __NR_getdents64, __NR_sendfile, __NR_splice, __NR_tee, __NR_vmsplice,
  __NR_restart_syscall, __NR_sigaltstack, __NR_prlimit64, __NR_clone3,
  __NR_openat2, /* openat2 兩 profile 皆擋？strict 擋：見下方組裝時排除 */
};
static const int allow_server_extra[] = {
  __NR_openat, __NR_open, __NR_faccessat, __NR_faccessat2,
};

static int32_t seccomp_install_impl(int32_t profile, int32_t kill_mode) {
  /* 組 BPF：arch 檢查 → nr allowlist → 預設 ERRNO(EPERM) 或 KILL_PROCESS */
  struct sock_filter filt[512];
  int n = 0;
  filt[n++] = (struct sock_filter)BPF_STMT(BPF_LD | BPF_W | BPF_ABS,
      offsetof(struct seccomp_data, arch));
  filt[n++] = (struct sock_filter)BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K,
      AUDIT_ARCH_X86_64, 1, 0);
  filt[n++] = (struct sock_filter)BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_KILL_PROCESS);
  filt[n++] = (struct sock_filter)BPF_STMT(BPF_LD | BPF_W | BPF_ABS,
      offsetof(struct seccomp_data, nr));
  int total = (int)(sizeof allow_base / sizeof allow_base[0]);
  if (profile == 1) total += (int)(sizeof allow_server_extra / sizeof allow_server_extra[0]);
  /* 先放預設動作在 allow 跳躍之後：JEQ 命中跳到 allow RET */
  for (size_t i = 0; i < sizeof allow_base / sizeof allow_base[0]; i++) {
    if (profile == 0 && allow_base[i] == __NR_openat2) continue;
    filt[n++] = (struct sock_filter)BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K,
        (uint32_t)allow_base[i], 0, 1);
    filt[n++] = (struct sock_filter)BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ALLOW);
  }
  if (profile == 1) {
    for (size_t i = 0; i < sizeof allow_server_extra / sizeof allow_server_extra[0]; i++) {
      filt[n++] = (struct sock_filter)BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K,
          (uint32_t)allow_server_extra[i], 0, 1);
      filt[n++] = (struct sock_filter)BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ALLOW);
    }
  }
  (void)total;
  filt[n++] = (struct sock_filter)BPF_STMT(BPF_RET | BPF_K,
      kill_mode ? SECCOMP_RET_KILL_PROCESS
                : (SECCOMP_RET_ERRNO | (EPERM & SECCOMP_RET_DATA)));
  struct sock_fprog prog = { .len = (unsigned short)n, .filter = filt };
  if (prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) < 0) return -errno;
  if (syscall(__NR_seccomp, SECCOMP_SET_MODE_FILTER, 0, &prog) < 0) return -errno;
  return 0;
}

/* 子行程實測：fork → strict filter → 試 openat。
 * errno 模式：openat 回 EPERM 則 exit 42；kill 模式：被 SIGSYS 殺。
 * 回傳：exit code（0-255），或 1000+signal，或負 errno。 */
static int32_t seccomp_test_impl(int32_t kill_mode) {
  pid_t pid = fork();
  if (pid < 0) return -errno;
  if (pid == 0) {
    if (seccomp_install_impl(0, kill_mode) != 0) _exit(43);
    int fd = open("/etc/hostname", O_RDONLY);
    if (fd >= 0) _exit(44);            /* 沒擋住 */
    _exit(errno == EPERM ? 42 : 45);
  }
  int st; if (waitpid(pid, &st, 0) < 0) return -errno;
  if (WIFEXITED(st)) return WEXITSTATUS(st);
  if (WIFSIGNALED(st)) return 1000 + WTERMSIG(st);
  return -1;
}

/* ---- landlock ---- */
#ifndef __NR_landlock_create_ruleset
#define __NR_landlock_create_ruleset 444
#define __NR_landlock_add_rule 445
#define __NR_landlock_restrict_self 446
#endif
struct ll_ruleset_attr { uint64_t handled_access_fs; };
struct ll_path_beneath_attr { uint64_t allowed_access; int32_t parent_fd; } __attribute__((packed));
#define LL_FS_EXECUTE     (1ULL << 0)
#define LL_FS_WRITE_FILE  (1ULL << 1)
#define LL_FS_READ_FILE   (1ULL << 2)
#define LL_FS_READ_DIR    (1ULL << 3)
#define LL_FS_REMOVE_DIR  (1ULL << 4)
#define LL_FS_REMOVE_FILE (1ULL << 5)
#define LL_FS_MAKE_CHAR   (1ULL << 6)
#define LL_FS_MAKE_DIR    (1ULL << 7)
#define LL_FS_MAKE_REG    (1ULL << 8)
#define LL_FS_MAKE_SOCK   (1ULL << 9)
#define LL_FS_MAKE_FIFO   (1ULL << 10)
#define LL_FS_MAKE_BLOCK  (1ULL << 11)
#define LL_FS_MAKE_SYM    (1ULL << 12)
#define LL_FS_REFER       (1ULL << 13)
#define LL_FS_TRUNCATE    (1ULL << 14)
#define LL_CREATE_VERSION (1U << 0)

/* 回 ABI 版本（>=1），或負 errno（不支援/被擋） */
static int32_t landlock_version_impl(void) {
  long r = syscall(__NR_landlock_create_ruleset, NULL, 0, LL_CREATE_VERSION);
  if (r < 0) return -errno;
  return (int32_t)r;
}

/* 在目前 process 套唯讀 landlock：只允許讀 path 底下（不可逆）。
 * 回 0 成功、負 errno 失敗。 */
static int32_t landlock_readonly_impl(const char *path) {
  uint64_t handled = LL_FS_EXECUTE | LL_FS_WRITE_FILE | LL_FS_READ_FILE |
    LL_FS_READ_DIR | LL_FS_REMOVE_DIR | LL_FS_REMOVE_FILE | LL_FS_MAKE_CHAR |
    LL_FS_MAKE_DIR | LL_FS_MAKE_REG | LL_FS_MAKE_SOCK | LL_FS_MAKE_FIFO |
    LL_FS_MAKE_BLOCK | LL_FS_MAKE_SYM;
  struct ll_ruleset_attr attr = { .handled_access_fs = handled };
  int rs = (int)syscall(__NR_landlock_create_ruleset, &attr, sizeof attr, 0);
  if (rs < 0) return -errno;
  int pfd = open(path, O_PATH | O_CLOEXEC);
  if (pfd < 0) { int e = errno; close(rs); return -e; }
  struct ll_path_beneath_attr rule = {
    .allowed_access = LL_FS_EXECUTE | LL_FS_READ_FILE | LL_FS_READ_DIR,
    .parent_fd = pfd };
  /* LANDLOCK_RULE_PATH_BENEATH = 1 */
  if (syscall(__NR_landlock_add_rule, rs, 1, &rule, 0) < 0) {
    int e = errno; close(pfd); close(rs); return -e;
  }
  close(pfd);
  if (prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) < 0) { int e = errno; close(rs); return -e; }
  if (syscall(__NR_landlock_restrict_self, rs, 0) < 0) {
    int e = errno; close(rs); return -e;
  }
  close(rs);
  return 0;
}

/* 子行程實測 landlock：只允許讀 allow_path，試讀 deny_path 應失敗、
 * 讀 allow_path 底下檔案應成功。exit 42 = 全如預期；負值 = 不支援。 */
static int32_t landlock_test_impl(const char *allow_path, const char *allow_file,
                                     const char *deny_file) {
  int32_t v = landlock_version_impl();
  if (v < 0) return v;
  pid_t pid = fork();
  if (pid < 0) return -errno;
  if (pid == 0) {
    if (landlock_readonly_impl(allow_path) != 0) _exit(43);
    int fd = open(deny_file, O_RDONLY);
    if (fd >= 0) _exit(44);                    /* 沒擋住 */
    int fd2 = open(allow_file, O_RDONLY);
    if (fd2 < 0) _exit(45);                    /* 誤擋 */
    _exit(42);
  }
  int st; if (waitpid(pid, &st, 0) < 0) return -errno;
  if (WIFEXITED(st)) return WEXITSTATUS(st);
  if (WIFSIGNALED(st)) return 1000 + WTERMSIG(st);
  return -1;
}

/* ---- Lean IO 包裝 ---- */
LEAN_EXPORT lean_obj_res leanux_sandbox_unix_connect(lean_obj_arg path, uint8_t abstract_, lean_obj_arg w) {
  (void)w; return ok_i32(unix_connect_impl(lean_string_cstr(path), abstract_));
}
LEAN_EXPORT lean_obj_res leanux_sandbox_seccomp_install(uint32_t profile, uint32_t kill_mode, lean_obj_arg w) {
  (void)w; return ok_i32(seccomp_install_impl((int32_t)profile, (int32_t)kill_mode));
}
LEAN_EXPORT lean_obj_res leanux_sandbox_seccomp_test(uint32_t kill_mode, lean_obj_arg w) {
  (void)w; return ok_i32(seccomp_test_impl((int32_t)kill_mode));
}
LEAN_EXPORT lean_obj_res leanux_sandbox_landlock_version(lean_obj_arg w) {
  (void)w; return ok_i32(landlock_version_impl());
}
LEAN_EXPORT lean_obj_res leanux_sandbox_landlock_readonly(lean_obj_arg path, lean_obj_arg w) {
  (void)w; return ok_i32(landlock_readonly_impl(lean_string_cstr(path)));
}
LEAN_EXPORT lean_obj_res leanux_sandbox_landlock_test(lean_obj_arg a, lean_obj_arg b, lean_obj_arg c, lean_obj_arg w) {
  (void)w; return ok_i32(landlock_test_impl(lean_string_cstr(a), lean_string_cstr(b), lean_string_cstr(c)));
}
