/* leanux Ipc C shim：memfd/mmap、SCM_RIGHTS fd 傳遞、eventfd/timerfd/
 * signalfd、POSIX mq、容器子集（unshare + hostname + chroot/pivot_root）、
 * 容器 seccomp profile 安裝（v1.8，profile 由 Ipc.Seccomp 生成）。
 * Lean 端只看到 Int32/Int64/UInt32/UInt64/String/ByteArray，不曝露 C 指標；
 * mmap 區域以 registry handle（Int32 索引）表示。
 * 錯誤訊息存 static last_error，Lean 端 leanux_ipc_last_error 取回。
 */
#define _GNU_SOURCE
#include <lean/lean.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <mqueue.h>
#include <pthread.h>
#include <sched.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/eventfd.h>
#include <stddef.h>
#include <sys/mman.h>
#include <sys/prctl.h>
#include <sys/mount.h>
#include <sys/signalfd.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/timerfd.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <time.h>
#include <linux/audit.h>
#include <linux/filter.h>
#include <linux/seccomp.h>
#include <unistd.h>

static char last_error[512];
static void set_errno_error(const char* what) {
  snprintf(last_error, sizeof(last_error), "%s: %s (errno=%d)",
           what, strerror(errno), errno);
}
static lean_obj_res ok_i32(int32_t v) { return lean_io_result_mk_ok(lean_box_uint32((uint32_t)v)); }
static lean_obj_res ok_i64(int64_t v) { return lean_io_result_mk_ok(lean_box_uint64((uint64_t)v)); }
static lean_obj_res ok_bool(int v) { return lean_io_result_mk_ok(lean_box(v ? 1 : 0)); }
static lean_obj_res ok_str(const char* s) { return lean_io_result_mk_ok(lean_mk_string(s)); }
static lean_obj_res ok_bytes(const uint8_t* p, size_t n) {
  lean_obj_res a = lean_alloc_sarray(1, n, n);
  if (n && p) memcpy(lean_sarray_cptr(a), p, n);
  return lean_io_result_mk_ok(a);
}

LEAN_EXPORT lean_obj_res leanux_ipc_last_error(lean_obj_arg w) {
  (void)w; return ok_str(last_error);
}

LEAN_EXPORT lean_obj_res leanux_ipc_close_fd(int32_t fd, lean_obj_arg w) {
  (void)w;
  if (close(fd) != 0) { set_errno_error("close"); return ok_bool(0); }
  return ok_bool(1);
}

/* ---------------- memfd + mmap registry ---------------- */

#define MAX_MAPS 64
static struct { void* ptr; size_t len; } g_maps[MAX_MAPS];

LEAN_EXPORT lean_obj_res leanux_ipc_memfd_create(lean_obj_arg name, uint32_t flags,
                                                 lean_obj_arg w) {
  (void)w; last_error[0] = '\0';
  /* Lean toolchain 連結的 glibc 可能無 memfd_create wrapper，走 syscall */
  int fd = (int)syscall(SYS_memfd_create, lean_string_cstr(name), flags);
  if (fd < 0) set_errno_error("memfd_create");
  return ok_i32(fd);
}

LEAN_EXPORT lean_obj_res leanux_ipc_ftruncate(int32_t fd, uint64_t size,
                                              lean_obj_arg w) {
  (void)w;
  if (ftruncate(fd, (off_t)size) != 0) { set_errno_error("ftruncate"); return ok_bool(0); }
  return ok_bool(1);
}

/* prot: 1=READ 2=WRITE（PROT_* 同值）；shared: 1=MAP_SHARED 0=MAP_PRIVATE。
 * 回 handle >=0，失敗 -1。 */
LEAN_EXPORT lean_obj_res leanux_ipc_mmap_fd(int32_t fd, uint64_t size, uint32_t prot,
                                            uint8_t shared, lean_obj_arg w) {
  (void)w; last_error[0] = '\0';
  int slot = -1;
  for (int i = 0; i < MAX_MAPS; i++) if (!g_maps[i].ptr) { slot = i; break; }
  if (slot < 0) { snprintf(last_error, sizeof(last_error), "mmap registry 已滿（%d）", MAX_MAPS); return ok_i32(-1); }
  void* p = mmap(NULL, (size_t)size, (int)prot,
                 shared ? MAP_SHARED : MAP_PRIVATE, fd, 0);
  if (p == MAP_FAILED) { set_errno_error("mmap"); return ok_i32(-1); }
  g_maps[slot].ptr = p; g_maps[slot].len = (size_t)size;
  return ok_i32(slot);
}

LEAN_EXPORT lean_obj_res leanux_ipc_map_read(int32_t h, uint64_t off, uint32_t len,
                                             lean_obj_arg w) {
  (void)w; last_error[0] = '\0';
  if (h < 0 || h >= MAX_MAPS || !g_maps[h].ptr) {
    snprintf(last_error, sizeof(last_error), "map_read: handle %d 無效", h);
    return ok_bytes(NULL, 0);
  }
  if (off > g_maps[h].len) return ok_bytes(NULL, 0);
  size_t avail = g_maps[h].len - (size_t)off;
  size_t n = len < avail ? len : avail;
  return ok_bytes((const uint8_t*)g_maps[h].ptr + off, n);
}

LEAN_EXPORT lean_obj_res leanux_ipc_map_write(int32_t h, uint64_t off,
                                              lean_obj_arg data, lean_obj_arg w) {
  (void)w; last_error[0] = '\0';
  if (h < 0 || h >= MAX_MAPS || !g_maps[h].ptr) {
    snprintf(last_error, sizeof(last_error), "map_write: handle %d 無效", h);
    return ok_bool(0);
  }
  size_t n = lean_sarray_size(data);
  if (off + n > g_maps[h].len) {
    snprintf(last_error, sizeof(last_error),
             "map_write: 超出映射範圍（off=%llu len=%zu size=%zu）",
             (unsigned long long)off, n, g_maps[h].len);
    return ok_bool(0);
  }
  memcpy((uint8_t*)g_maps[h].ptr + off, lean_sarray_cptr(data), n);
  return ok_bool(1);
}

LEAN_EXPORT lean_obj_res leanux_ipc_map_close(int32_t h, lean_obj_arg w) {
  (void)w;
  if (h < 0 || h >= MAX_MAPS || !g_maps[h].ptr) return ok_bool(0);
  int r = munmap(g_maps[h].ptr, g_maps[h].len);
  g_maps[h].ptr = NULL; g_maps[h].len = 0;
  if (r != 0) { set_errno_error("munmap"); return ok_bool(0); }
  return ok_bool(1);
}

/* ---------------- SCM_RIGHTS fd 傳遞 ---------------- */

LEAN_EXPORT lean_obj_res leanux_ipc_socketpair(lean_obj_arg w) {
  (void)w; last_error[0] = '\0';
  int sv[2];
  if (socketpair(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0, sv) != 0) {
    set_errno_error("socketpair"); return ok_i64(-1);
  }
  return ok_i64(((int64_t)sv[0] << 32) | (uint32_t)sv[1]);
}

/* 送一個 fd + 一個 payload byte。 */
LEAN_EXPORT lean_obj_res leanux_ipc_send_fd(int32_t sock, int32_t fd, uint8_t byte,
                                            lean_obj_arg w) {
  (void)w; last_error[0] = '\0';
  char cmsgbuf[CMSG_SPACE(sizeof(int))];
  struct iovec iov = { &byte, 1 };
  struct msghdr msg;
  memset(&msg, 0, sizeof(msg));
  msg.msg_iov = &iov; msg.msg_iovlen = 1;
  msg.msg_control = cmsgbuf; msg.msg_controllen = sizeof(cmsgbuf);
  struct cmsghdr* cmsg = CMSG_FIRSTHDR(&msg);
  cmsg->cmsg_level = SOL_SOCKET;
  cmsg->cmsg_type = SCM_RIGHTS;
  cmsg->cmsg_len = CMSG_LEN(sizeof(int));
  memcpy(CMSG_DATA(cmsg), &fd, sizeof(int));
  ssize_t n;
  do { n = sendmsg(sock, &msg, MSG_NOSIGNAL); } while (n < 0 && errno == EINTR);
  if (n != 1) { set_errno_error("sendmsg(SCM_RIGHTS)"); return ok_bool(0); }
  return ok_bool(1);
}

/* 收 fd + byte，回 (fd << 8) | byte；失敗/EOF 回 -1。 */
LEAN_EXPORT lean_obj_res leanux_ipc_recv_fd(int32_t sock, lean_obj_arg w) {
  (void)w; last_error[0] = '\0';
  uint8_t byte = 0;
  char cmsgbuf[CMSG_SPACE(sizeof(int))];
  struct iovec iov = { &byte, 1 };
  struct msghdr msg;
  memset(&msg, 0, sizeof(msg));
  msg.msg_iov = &iov; msg.msg_iovlen = 1;
  msg.msg_control = cmsgbuf; msg.msg_controllen = sizeof(cmsgbuf);
  ssize_t n;
  do { n = recvmsg(sock, &msg, 0); } while (n < 0 && errno == EINTR);
  if (n != 1) {
    if (n == 0) snprintf(last_error, sizeof(last_error), "recvmsg: EOF（對端已關閉）");
    else set_errno_error("recvmsg(SCM_RIGHTS)");
    return ok_i64(-1);
  }
  struct cmsghdr* cmsg = CMSG_FIRSTHDR(&msg);
  if (!cmsg || cmsg->cmsg_level != SOL_SOCKET || cmsg->cmsg_type != SCM_RIGHTS) {
    snprintf(last_error, sizeof(last_error), "recvmsg: 無 SCM_RIGHTS 控制訊息");
    return ok_i64(-1);
  }
  int fd;
  memcpy(&fd, CMSG_DATA(cmsg), sizeof(int));
  return ok_i64(((int64_t)fd << 8) | byte);
}

/* ---------------- eventfd / timerfd / signalfd ---------------- */

LEAN_EXPORT lean_obj_res leanux_ipc_eventfd(uint32_t initval, uint8_t nonblock,
                                            lean_obj_arg w) {
  (void)w; last_error[0] = '\0';
  int fd = eventfd(initval, EFD_CLOEXEC | (nonblock ? EFD_NONBLOCK : 0));
  if (fd < 0) set_errno_error("eventfd");
  return ok_i32(fd);
}

LEAN_EXPORT lean_obj_res leanux_ipc_eventfd_write(int32_t fd, uint64_t val,
                                                  lean_obj_arg w) {
  (void)w;
  uint64_t v = val;
  ssize_t n;
  do { n = write(fd, &v, 8); } while (n < 0 && errno == EINTR);
  if (n != 8) { set_errno_error("eventfd write"); return ok_bool(0); }
  return ok_bool(1);
}

/* 回累計計數並歸零；EAGAIN/錯誤回 -1（last_error 說明）。 */
LEAN_EXPORT lean_obj_res leanux_ipc_eventfd_read(int32_t fd, lean_obj_arg w) {
  (void)w; last_error[0] = '\0';
  uint64_t v = 0;
  ssize_t n;
  do { n = read(fd, &v, 8); } while (n < 0 && errno == EINTR);
  if (n != 8) { set_errno_error("eventfd read"); return ok_i64(-1); }
  return ok_i64((int64_t)v);
}

LEAN_EXPORT lean_obj_res leanux_ipc_timerfd_create(uint8_t nonblock, lean_obj_arg w) {
  (void)w; last_error[0] = '\0';
  int fd = timerfd_create(CLOCK_MONOTONIC,
                          TFD_CLOEXEC | (nonblock ? TFD_NONBLOCK : 0));
  if (fd < 0) set_errno_error("timerfd_create");
  return ok_i32(fd);
}

/* initialMs: 首次到期（0 = 解除武裝）；intervalMs: 週期（0 = one-shot）。 */
LEAN_EXPORT lean_obj_res leanux_ipc_timerfd_settime(int32_t fd, uint64_t initialMs,
                                                    uint64_t intervalMs,
                                                    lean_obj_arg w) {
  (void)w;
  struct itimerspec its;
  memset(&its, 0, sizeof(its));
  its.it_value.tv_sec = (time_t)(initialMs / 1000);
  its.it_value.tv_nsec = (long)(initialMs % 1000) * 1000000L;
  its.it_interval.tv_sec = (time_t)(intervalMs / 1000);
  its.it_interval.tv_nsec = (long)(intervalMs % 1000) * 1000000L;
  if (timerfd_settime(fd, 0, &its, NULL) != 0) {
    set_errno_error("timerfd_settime"); return ok_bool(0);
  }
  return ok_bool(1);
}

/* 回到期次數；EAGAIN/錯誤回 -1。 */
LEAN_EXPORT lean_obj_res leanux_ipc_timerfd_read(int32_t fd, lean_obj_arg w) {
  (void)w; last_error[0] = '\0';
  uint64_t v = 0;
  ssize_t n;
  do { n = read(fd, &v, 8); } while (n < 0 && errno == EINTR);
  if (n != 8) { set_errno_error("timerfd read"); return ok_i64(-1); }
  return ok_i64((int64_t)v);
}

/* 封鎖 signo 並建立 signalfd（呼叫端 process 需在其他執行緒產生前呼叫
 * 才能完全避免 race；本 API 在建立當下 sigprocmask 封鎖）。 */
LEAN_EXPORT lean_obj_res leanux_ipc_signalfd_create(int32_t signo, uint8_t nonblock,
                                                    lean_obj_arg w) {
  (void)w; last_error[0] = '\0';
  sigset_t mask;
  sigemptyset(&mask);
  sigaddset(&mask, signo);
  if (sigprocmask(SIG_BLOCK, &mask, NULL) != 0) {
    set_errno_error("sigprocmask"); return ok_i32(-1);
  }
  int fd = signalfd(-1, &mask, SFD_CLOEXEC | (nonblock ? SFD_NONBLOCK : 0));
  if (fd < 0) set_errno_error("signalfd");
  return ok_i32(fd);
}

/* 回收到的訊號編號；EAGAIN/錯誤回 -1。 */
LEAN_EXPORT lean_obj_res leanux_ipc_signalfd_read(int32_t fd, lean_obj_arg w) {
  (void)w; last_error[0] = '\0';
  struct signalfd_siginfo si;
  ssize_t n;
  do { n = read(fd, &si, sizeof(si)); } while (n < 0 && errno == EINTR);
  if (n != (ssize_t)sizeof(si)) { set_errno_error("signalfd read"); return ok_i32(-1); }
  return ok_i32((int32_t)si.ssi_signo);
}

LEAN_EXPORT lean_obj_res leanux_ipc_raise_signal(int32_t signo, lean_obj_arg w) {
  (void)w;
  /* pthread_kill 目前執行緒：該執行緒已封鎖此訊號（signalfd_create），
   * 訊號進 pending 佇列供 signalfd 讀取；kill(getpid()) 則可能被
   * Lean runtime 其他未封鎖執行緒以預設 handler 接收。 */
  int r = pthread_kill(pthread_self(), signo);
  if (r != 0) { errno = r; set_errno_error("pthread_kill(self)"); return ok_bool(0); }
  return ok_bool(1);
}

/* ---------------- POSIX message queue ---------------- */

/* name 須以 '/' 開頭。create=1 時以 maxmsg/msgsize 建立（已存在則開啟）。
 * 回 mqd（當 fd 用）；失敗 -1。 */
LEAN_EXPORT lean_obj_res leanux_ipc_mq_open(lean_obj_arg name, uint32_t maxmsg,
                                            uint32_t msgsize, uint8_t create,
                                            uint8_t nonblock, lean_obj_arg w) {
  (void)w; last_error[0] = '\0';
  int flags = O_RDWR | (nonblock ? O_NONBLOCK : 0);
  mqd_t mq;
  if (create) {
    struct mq_attr attr;
    memset(&attr, 0, sizeof(attr));
    attr.mq_maxmsg = (long)maxmsg;
    attr.mq_msgsize = (long)msgsize;
    mq = mq_open(lean_string_cstr(name), flags | O_CREAT, 0600, &attr);
  } else {
    mq = mq_open(lean_string_cstr(name), flags);
  }
  if (mq == (mqd_t)-1) { set_errno_error("mq_open"); return ok_i32(-1); }
  return ok_i32((int32_t)mq);
}

LEAN_EXPORT lean_obj_res leanux_ipc_mq_send(int32_t mq, lean_obj_arg data,
                                            uint32_t prio, lean_obj_arg w) {
  (void)w;
  if (mq_send((mqd_t)mq, (const char*)lean_sarray_cptr(data),
              lean_sarray_size(data), prio) != 0) {
    set_errno_error("mq_send"); return ok_bool(0);
  }
  return ok_bool(1);
}

/* 回 4 bytes LE priority + payload；錯誤/EAGAIN 回空 ByteArray。 */
LEAN_EXPORT lean_obj_res leanux_ipc_mq_receive(int32_t mq, uint32_t bufsize,
                                               lean_obj_arg w) {
  (void)w; last_error[0] = '\0';
  char* buf = (char*)malloc(bufsize ? bufsize : 1);
  if (!buf) { set_errno_error("malloc"); return ok_bytes(NULL, 0); }
  unsigned prio = 0;
  ssize_t n = mq_receive((mqd_t)mq, buf, bufsize, &prio);
  if (n < 0) { set_errno_error("mq_receive"); free(buf); return ok_bytes(NULL, 0); }
  lean_obj_res a = lean_alloc_sarray(1, 4 + (size_t)n, 4 + (size_t)n);
  uint8_t* p = lean_sarray_cptr(a);
  p[0] = prio & 0xff; p[1] = (prio >> 8) & 0xff;
  p[2] = (prio >> 16) & 0xff; p[3] = (prio >> 24) & 0xff;
  if (n) memcpy(p + 4, buf, (size_t)n);
  free(buf);
  return lean_io_result_mk_ok(a);
}

LEAN_EXPORT lean_obj_res leanux_ipc_mq_close(int32_t mq, lean_obj_arg w) {
  (void)w;
  if (mq_close((mqd_t)mq) != 0) { set_errno_error("mq_close"); return ok_bool(0); }
  return ok_bool(1);
}

LEAN_EXPORT lean_obj_res leanux_ipc_mq_unlink(lean_obj_arg name, lean_obj_arg w) {
  (void)w;
  if (mq_unlink(lean_string_cstr(name)) != 0) {
    set_errno_error("mq_unlink"); return ok_bool(0);
  }
  return ok_bool(1);
}


/* ---------------- 容器 seccomp（v1.8）----------------
 * profile 由 Lean 端 Ipc.Seccomp 生成，規格字串格式：
 *   "off" / ""        不安裝
 *   "errno:<nr,...>"  allowlist 外回 EPERM
 *   "errno<code>:..." allowlist 外回指定 errno
 *   "kill:<nr,...>"   allowlist 外 KILL_PROCESS
 * BPF：arch 檢查（非 x86_64 KILL）→ nr allowlist → 預設動作。
 * 安裝需 PR_SET_NO_NEW_PRIVS（無初始 userns CAP_SYS_ADMIN 時），
 * 副作用 setuid 檔案不再提權。filter 不可逆、子行程繼承；
 * 只在容器 init / exec 子行程 exec 前呼叫，supervisor 不套用。
 * 回 0 成功（含 off），失敗回 -errno。 */
#ifndef SECCOMP_SET_MODE_FILTER
#define SECCOMP_SET_MODE_FILTER 1
#endif
#ifndef SECCOMP_RET_KILL_PROCESS
#define SECCOMP_RET_KILL_PROCESS 0x80000000U
#endif
static int seccomp_install_spec(const char* spec) {
  if (!spec || !spec[0] || strcmp(spec, "off") == 0) return 0;
  const char* colon = strchr(spec, ':');
  if (!colon) return -EINVAL;
  uint32_t defRet;
  if (strncmp(spec, "kill", 4) == 0 && colon == spec + 4) {
    defRet = SECCOMP_RET_KILL_PROCESS;
  } else if (strncmp(spec, "errno", 5) == 0) {
    long code = 1;
    if (colon > spec + 5) {
      code = 0;
      for (const char* q = spec + 5; q < colon; q++) {
        if (*q < '0' || *q > '9') return -EINVAL;
        code = code * 10 + (*q - '0');
      }
      if (code < 1 || code > 4095) return -EINVAL;
    }
    defRet = SECCOMP_RET_ERRNO | ((uint32_t)code & SECCOMP_RET_DATA);
  } else return -EINVAL;
  /* 解析編號清單 */
  int nums[1024]; int nn = 0;
  const char* p = colon + 1;
  while (*p) {
    if (*p < '0' || *p > '9') return -EINVAL;
    long v = 0;
    while (*p >= '0' && *p <= '9') v = v * 10 + (*p++ - '0');
    if (v > 100000) return -EINVAL;
    if (nn >= 1024) return -E2BIG;
    nums[nn++] = (int)v;
    if (*p == ',') p++;
    else if (*p) return -EINVAL;
  }
  struct sock_filter* filt =
      (struct sock_filter*)malloc(sizeof(struct sock_filter) * (5 + 2 * nn));
  if (!filt) return -ENOMEM;
  int n = 0;
  filt[n++] = (struct sock_filter)BPF_STMT(BPF_LD | BPF_W | BPF_ABS,
      offsetof(struct seccomp_data, arch));
  filt[n++] = (struct sock_filter)BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K,
      AUDIT_ARCH_X86_64, 1, 0);
  filt[n++] = (struct sock_filter)BPF_STMT(BPF_RET | BPF_K,
      SECCOMP_RET_KILL_PROCESS);
  filt[n++] = (struct sock_filter)BPF_STMT(BPF_LD | BPF_W | BPF_ABS,
      offsetof(struct seccomp_data, nr));
  for (int i = 0; i < nn; i++) {
    filt[n++] = (struct sock_filter)BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K,
        (uint32_t)nums[i], 0, 1);
    filt[n++] = (struct sock_filter)BPF_STMT(BPF_RET | BPF_K,
        SECCOMP_RET_ALLOW);
  }
  filt[n++] = (struct sock_filter)BPF_STMT(BPF_RET | BPF_K, defRet);
  struct sock_fprog prog = { .len = (unsigned short)n, .filter = filt };
  int rc = 0;
  if (prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) < 0) rc = -errno;
  else if (syscall(__NR_seccomp, SECCOMP_SET_MODE_FILTER, 0, &prog) < 0)
    rc = -errno;
  free(filt);
  return rc;
}

/* ---------------- 容器子集 ----------------
 * run_container: fork 子行程 → unshare(flags) → （USER 時寫 uid/gid map）
 * → （UTS 時 sethostname）→ （rootfs 非空時 chroot 或 pivot_root，
 * MOUNT 時先 make-rprivate 並嘗試 mount proc）→ exec argv。
 * PID namespace 需再 fork 一層（unshare NEWPID 只影響其子行程），
 * 本函數自動處理。stdout+stderr 合併擷取回傳：
 * 回 ByteArray = 4 bytes LE exit code（訊號 128+sig，exec/設定失敗 126/127）
 * + 輸出內容。設定步驟失敗訊息寫入輸出開頭 "[leanux-container] ..."。
 */

static void child_fail(int outfd, const char* what, int code) {
  char buf[512];
  int n = snprintf(buf, sizeof(buf), "[leanux-container] %s: %s (errno=%d)\n",
                   what, strerror(errno), errno);
  if (n > 0) { ssize_t r = write(outfd, buf, (size_t)n); (void)r; }
  _exit(code);
}

static int write_file_str(const char* path, const char* content) {
  int fd = open(path, O_WRONLY);
  if (fd < 0) return -1;
  size_t len = strlen(content);
  ssize_t n = write(fd, content, len);
  close(fd);
  return n == (ssize_t)len ? 0 : -1;
}

/* flags: CLONE_NEW* 位元（Lean 端常數與 Linux 相同）。
 * rootMode: 0=不換 root，1=chroot，2=pivot_root。 */
LEAN_EXPORT lean_obj_res leanux_ipc_run_container(uint32_t flags,
                                                  lean_obj_arg hostname,
                                                  lean_obj_arg rootfs,
                                                  uint32_t rootMode,
                                                  lean_obj_arg argvBytes,
                                                  lean_obj_arg seccompSpec,
                                                  lean_obj_arg w) {
  (void)w; last_error[0] = '\0';
  const char* host = lean_string_cstr(hostname);
  const char* root = lean_string_cstr(rootfs);
  size_t n = lean_sarray_size(argvBytes);
  const char* buf = (const char*)lean_sarray_cptr(argvBytes);
  char* copy = (char*)malloc(n + 1);
  if (!copy) { set_errno_error("malloc"); uint8_t r[4] = {126,0,0,0}; return ok_bytes(r, 4); }
  memcpy(copy, buf, n); copy[n] = '\0';
  size_t argc = 0;
  for (size_t i = 0; i < n; i++) if (copy[i] == '\0' && i + 1 < n) argc++;
  argc += 1;
  char** argv = (char**)calloc(argc + 1, sizeof(char*));
  size_t ai = 0; argv[ai++] = copy;
  for (size_t i = 0; i + 1 < n && ai < argc; i++)
    if (copy[i] == '\0') argv[ai++] = copy + i + 1;
  argv[ai] = NULL;

  /* 複製 host/root 字串（fork 後 Lean 物件仍在，但保險起見用 C 複本） */
  char* hostCopy = strdup(host);
  char* rootCopy = strdup(root);
  char* seccompCopy = strdup(lean_string_cstr(seccompSpec));
  uid_t outerUid = getuid();
  gid_t outerGid = getgid();

  int pipefd[2];
  if (pipe(pipefd) != 0) {
    set_errno_error("pipe"); free(argv); free(copy); free(hostCopy); free(rootCopy);
    uint8_t r[4] = {126,0,0,0}; return ok_bytes(r, 4);
  }

  pid_t pid = fork();
  if (pid < 0) {
    set_errno_error("fork");
    close(pipefd[0]); close(pipefd[1]);
    free(argv); free(copy); free(hostCopy); free(rootCopy);
    uint8_t r[4] = {126,0,0,0}; return ok_bytes(r, 4);
  }
  if (pid == 0) {
    /* 子行程：stdout+stderr → pipe */
    dup2(pipefd[1], STDOUT_FILENO);
    dup2(pipefd[1], STDERR_FILENO);
    close(pipefd[0]); close(pipefd[1]);

    if (flags && unshare((int)flags) != 0)
      child_fail(STDOUT_FILENO, "unshare", 126);

    if (flags & CLONE_NEWUSER) {
      char mapbuf[64];
      /* gid_map 前必須先寫 setgroups=deny */
      if (write_file_str("/proc/self/setgroups", "deny") != 0)
        child_fail(STDOUT_FILENO, "write setgroups", 126);
      snprintf(mapbuf, sizeof(mapbuf), "0 %u 1", (unsigned)outerUid);
      if (write_file_str("/proc/self/uid_map", mapbuf) != 0)
        child_fail(STDOUT_FILENO, "write uid_map", 126);
      snprintf(mapbuf, sizeof(mapbuf), "0 %u 1", (unsigned)outerGid);
      if (write_file_str("/proc/self/gid_map", mapbuf) != 0)
        child_fail(STDOUT_FILENO, "write gid_map", 126);
      if (setgid(0) != 0 || setuid(0) != 0)
        child_fail(STDOUT_FILENO, "setuid/setgid(0) in userns", 126);
    }

    if ((flags & CLONE_NEWUTS) && hostCopy[0]) {
      if (sethostname(hostCopy, strlen(hostCopy)) != 0)
        child_fail(STDOUT_FILENO, "sethostname", 126);
    }

    if (flags & CLONE_NEWPID) {
      /* 再 fork 一層，孫行程才是新 pid ns 的 pid 1 */
      pid_t p2 = fork();
      if (p2 < 0) child_fail(STDOUT_FILENO, "fork (pid ns)", 126);
      if (p2 > 0) {
        int st = 0;
        while (waitpid(p2, &st, 0) < 0 && errno == EINTR) {}
        if (WIFEXITED(st)) _exit(WEXITSTATUS(st));
        if (WIFSIGNALED(st)) _exit(128 + WTERMSIG(st));
        _exit(126);
      }
    }

    if (rootMode != 0 && rootCopy[0]) {
      if (flags & CLONE_NEWNS) {
        /* 避免 mount 事件傳播回父 namespace */
        mount(NULL, "/", NULL, MS_REC | MS_PRIVATE, NULL);
      }
      if (rootMode == 1) {
        if (chroot(rootCopy) != 0) child_fail(STDOUT_FILENO, "chroot", 126);
        if (chdir("/") != 0) child_fail(STDOUT_FILENO, "chdir /", 126);
      } else if (rootMode == 2) {
        /* pivot_root：rootfs 須為 mount point，先 bind 自己 */
        if (mount(rootCopy, rootCopy, NULL, MS_BIND | MS_REC, NULL) != 0)
          child_fail(STDOUT_FILENO, "mount bind rootfs", 126);
        char oldroot[PATH_MAX];
        snprintf(oldroot, sizeof(oldroot), "%s/.oldroot", rootCopy);
        mkdir(oldroot, 0755);
        if (syscall(SYS_pivot_root, rootCopy, oldroot) != 0)
          child_fail(STDOUT_FILENO, "pivot_root", 126);
        if (chdir("/") != 0) child_fail(STDOUT_FILENO, "chdir /", 126);
        umount2("/.oldroot", MNT_DETACH);
        rmdir("/.oldroot");
      }
      if (flags & CLONE_NEWNS) {
        /* 嘗試 mount proc（失敗不致命，輸出註記） */
        mkdir("/proc", 0555);
        if (mount("proc", "/proc", "proc", 0, NULL) != 0) {
          char b[256];
          int m = snprintf(b, sizeof(b),
            "[leanux-container] mount proc 失敗（繼續）: %s (errno=%d)\n",
            strerror(errno), errno);
          if (m > 0) { ssize_t r = write(STDOUT_FILENO, b, (size_t)m); (void)r; }
        }
      }
    }

    /* seccomp：所有 setup（unshare/mount/chroot）完成後、exec 前安裝 */
    {
      int src = seccomp_install_spec(seccompCopy);
      if (src != 0) { errno = -src; child_fail(STDOUT_FILENO, "seccomp", 126); }
    }
    execvp(argv[0], argv);
    child_fail(STDOUT_FILENO, "execvp", 127);
  }

  free(argv); free(copy); free(hostCopy); free(rootCopy); free(seccompCopy);
  close(pipefd[1]);
  uint8_t* out = NULL; size_t outLen = 0, outCap = 0;
  char chunk[4096];
  ssize_t r;
  while ((r = read(pipefd[0], chunk, sizeof(chunk))) > 0) {
    if (outLen + (size_t)r > outCap) {
      outCap = (outLen + (size_t)r) * 2 + 4096;
      out = (uint8_t*)realloc(out, outCap);
    }
    memcpy(out + outLen, chunk, (size_t)r);
    outLen += (size_t)r;
  }
  close(pipefd[0]);
  int st = 0;
  while (waitpid(pid, &st, 0) < 0 && errno == EINTR) {}
  int code = 126;
  if (WIFEXITED(st)) code = WEXITSTATUS(st);
  else if (WIFSIGNALED(st)) code = 128 + WTERMSIG(st);

  lean_obj_res a = lean_alloc_sarray(1, 4 + outLen, 4 + outLen);
  uint8_t* p = lean_sarray_cptr(a);
  p[0] = code & 0xff; p[1] = (code >> 8) & 0xff;
  p[2] = (code >> 16) & 0xff; p[3] = (code >> 24) & 0xff;
  if (outLen) memcpy(p + 4, out, outLen);
  free(out);
  return lean_io_result_mk_ok(a);
}

/* ---------------- 容器 runtime 進階（v1.2） ----------------
 * start: 雙 fork 脫離父行程 → supervisor unshare(USER|UTS|PID|NET|NS|IPC)
 *   → fork init（pid 1）→ overlay/bind mount + ro remount + bind mounts
 *   → netlink 建 veth pair / lo up / IP → pivot_root → exec。
 *   setup 狀態經 pipe 回報（pid=/overlay=/veth=/lo=/ready 或 error=）。
 * exec: setns 加入 init 的 namespaces（nsenter 式）→ fork → chroot → exec，
 *   擷取合併輸出（格式同 run_container）。
 */
#include <arpa/inet.h>
#include <linux/netlink.h>
#include <linux/rtnetlink.h>
#include <linux/if_link.h>
#include <linux/veth.h>
#include <net/if.h>
#include <poll.h>
#include <sys/statvfs.h>
#include <sys/un.h>

static int nl_ack(int fd, void* buf, size_t len) {
  if (send(fd, buf, len, 0) < 0) return -errno;
  char resp[4096];
  ssize_t n = recv(fd, resp, sizeof(resp), 0);
  if (n < 0) return -errno;
  struct nlmsghdr* h = (struct nlmsghdr*)resp;
  if (h->nlmsg_type == NLMSG_ERROR) {
    struct nlmsgerr* e = (struct nlmsgerr*)NLMSG_DATA(h);
    return e->error; /* 0 = ACK，負值 = -errno */
  }
  return 0;
}

static struct rtattr* nl_addattr(struct nlmsghdr* h, size_t maxlen,
                                 int type, const void* data, size_t alen) {
  size_t len = RTA_LENGTH(alen);
  if (NLMSG_ALIGN(h->nlmsg_len) + RTA_ALIGN(len) > maxlen) return NULL;
  struct rtattr* rta = (struct rtattr*)((char*)h + NLMSG_ALIGN(h->nlmsg_len));
  rta->rta_type = (unsigned short)type;
  rta->rta_len = (unsigned short)len;
  if (alen && data) memcpy(RTA_DATA(rta), data, alen);
  h->nlmsg_len = NLMSG_ALIGN(h->nlmsg_len) + RTA_ALIGN(len);
  return rta;
}

static int nl_if_up(int fd, const char* name) {
  struct { struct nlmsghdr h; struct ifinfomsg i; char buf[256]; } req;
  memset(&req, 0, sizeof(req));
  req.h.nlmsg_len = NLMSG_LENGTH(sizeof(struct ifinfomsg));
  req.h.nlmsg_type = RTM_NEWLINK;
  req.h.nlmsg_flags = NLM_F_REQUEST | NLM_F_ACK;
  req.i.ifi_family = AF_UNSPEC;
  req.i.ifi_index = (int)if_nametoindex(name);
  if (req.i.ifi_index == 0) return -ENODEV;
  req.i.ifi_flags = IFF_UP;
  req.i.ifi_change = IFF_UP;
  return nl_ack(fd, &req, req.h.nlmsg_len);
}

static int nl_add_addr(int fd, const char* name, const char* ip, int prefix) {
  struct in_addr addr;
  if (inet_pton(AF_INET, ip, &addr) != 1) return -EINVAL;
  struct { struct nlmsghdr h; struct ifaddrmsg a; char buf[256]; } req;
  memset(&req, 0, sizeof(req));
  req.h.nlmsg_len = NLMSG_LENGTH(sizeof(struct ifaddrmsg));
  req.h.nlmsg_type = RTM_NEWADDR;
  req.h.nlmsg_flags = NLM_F_REQUEST | NLM_F_ACK | NLM_F_CREATE | NLM_F_EXCL;
  req.a.ifa_family = AF_INET;
  req.a.ifa_prefixlen = (unsigned char)prefix;
  req.a.ifa_scope = RT_SCOPE_UNIVERSE;
  req.a.ifa_index = if_nametoindex(name);
  if (req.a.ifa_index == 0) return -ENODEV;
  nl_addattr(&req.h, sizeof(req), IFA_LOCAL, &addr, 4);
  nl_addattr(&req.h, sizeof(req), IFA_ADDRESS, &addr, 4);
  return nl_ack(fd, &req, req.h.nlmsg_len);
}

static int nl_create_veth(int fd, const char* name, const char* peer) {
  struct { struct nlmsghdr h; struct ifinfomsg i; char buf[1024]; } req;
  memset(&req, 0, sizeof(req));
  req.h.nlmsg_len = NLMSG_LENGTH(sizeof(struct ifinfomsg));
  req.h.nlmsg_type = RTM_NEWLINK;
  req.h.nlmsg_flags = NLM_F_REQUEST | NLM_F_ACK | NLM_F_CREATE | NLM_F_EXCL;
  req.i.ifi_family = AF_UNSPEC;
  nl_addattr(&req.h, sizeof(req), IFLA_IFNAME, name, strlen(name) + 1);
  struct rtattr* linkinfo =
      nl_addattr(&req.h, sizeof(req), IFLA_LINKINFO, NULL, 0);
  nl_addattr(&req.h, sizeof(req), IFLA_INFO_KIND, "veth", 5);
  struct rtattr* data =
      nl_addattr(&req.h, sizeof(req), IFLA_INFO_DATA, NULL, 0);
  struct rtattr* peerAttr =
      nl_addattr(&req.h, sizeof(req), VETH_INFO_PEER, NULL,
                 sizeof(struct ifinfomsg));
  struct ifinfomsg* peerInfo = (struct ifinfomsg*)RTA_DATA(peerAttr);
  peerInfo->ifi_family = AF_UNSPEC;
  nl_addattr(&req.h, sizeof(req), IFLA_IFNAME, peer, strlen(peer) + 1);
  peerAttr->rta_len = (unsigned short)(
      (char*)&req + req.h.nlmsg_len - (char*)peerAttr);
  data->rta_len = (unsigned short)((char*)&req + req.h.nlmsg_len - (char*)data);
  linkinfo->rta_len =
      (unsigned short)((char*)&req + req.h.nlmsg_len - (char*)linkinfo);
  return nl_ack(fd, &req, req.h.nlmsg_len);
}

/* spec 解析：key=value 每行一項 */
static int spec_get(const char* spec, const char* key, char* out, size_t cap) {
  size_t klen = strlen(key);
  const char* p = spec;
  while (*p) {
    const char* eol = strchr(p, '\n');
    size_t linelen = eol ? (size_t)(eol - p) : strlen(p);
    if (linelen > klen && strncmp(p, key, klen) == 0 && p[klen] == '=') {
      size_t vlen = linelen - klen - 1;
      if (vlen >= cap) vlen = cap - 1;
      memcpy(out, p + klen + 1, vlen);
      out[vlen] = '\0';
      return 1;
    }
    if (!eol) break;
    p = eol + 1;
  }
  out[0] = '\0';
  return 0;
}

static void status_line(int fd, const char* key, const char* val) {
  char buf[512];
  int n = snprintf(buf, sizeof(buf), "%s=%s\n", key, val);
  if (n > 0) { ssize_t r = write(fd, buf, (size_t)n); (void)r; }
}
static void status_errno(int fd, const char* key, int e) {
  char buf[256];
  snprintf(buf, sizeof(buf), "error:%s (errno=%d)", strerror(e), e);
  status_line(fd, key, buf);
}

static int mkdirs(const char* path) {
  char tmp[PATH_MAX];
  snprintf(tmp, sizeof(tmp), "%s", path);
  for (char* p = tmp + 1; *p; p++) {
    if (*p == '/') { *p = '\0'; mkdir(tmp, 0755); *p = '/'; }
  }
  return mkdir(tmp, 0755);
}

/* remount ro 須保留 locked mount flags（nosuid/nodev/noexec 等），
   否則 userns 內 EPERM。 */
static int remount_ro(const char* path) {
  struct statvfs v;
  unsigned long flags = MS_REMOUNT | MS_BIND | MS_RDONLY;
  if (statvfs(path, &v) == 0)
    flags |= v.f_flag & (MS_NOSUID | MS_NODEV | MS_NOEXEC | MS_SYNCHRONOUS |
                         MS_MANDLOCK | MS_NOATIME | MS_NODIRATIME |
                         MS_RELATIME);
  return mount(NULL, path, NULL, flags, NULL);
}

LEAN_EXPORT lean_obj_res leanux_ipc_container_start(lean_obj_arg specObj,
                                                    lean_obj_arg argvBytes,
                                                    lean_obj_arg w) {
  (void)w; last_error[0] = '\0';
  char* spec = strdup(lean_string_cstr(specObj));
  size_t n = lean_sarray_size(argvBytes);
  char* copy = (char*)malloc(n + 1);
  memcpy(copy, lean_sarray_cptr(argvBytes), n); copy[n] = '\0';
  size_t argc = 1;
  for (size_t i = 0; i + 1 < n; i++) if (copy[i] == '\0') argc++;
  char** argv = (char**)calloc(argc + 1, sizeof(char*));
  size_t ai = 0; argv[ai++] = copy;
  for (size_t i = 0; i + 1 < n && ai < argc; i++)
    if (copy[i] == '\0') argv[ai++] = copy + i + 1;
  argv[ai] = NULL;
  uid_t outerUid = getuid();
  gid_t outerGid = getgid();

  int pipefd[2];
  if (pipe(pipefd) != 0) {
    set_errno_error("pipe");
    char msg[256];
    int m = snprintf(msg, sizeof(msg), "error=pipe: %s (errno=%d)\n",
                     strerror(errno), errno);
    uint8_t* buf = (uint8_t*)malloc(4 + m);
    memset(buf, 0, 4); memcpy(buf + 4, msg, m);
    lean_obj_res r = ok_bytes(buf, 4 + m);
    free(buf); free(spec); free(copy); free(argv);
    return r;
  }

  pid_t a = fork();
  if (a == 0) {
    /* 中介：setsid 後 fork supervisor 即退出，使 supervisor 脫離父行程 */
    setsid();
    pid_t s = fork();
    if (s != 0) _exit(0);
    /* supervisor：unshare + mount/net setup 後 fork init（pid 1）；
       自己留在 namespaces 內經 unix socket 接受 exec 請求
       （VM seccomp 擋 setns，nsenter 式 exec 不可行）。 */
    close(pipefd[0]);
    int stfd = pipefd[1];
    unsigned flags = CLONE_NEWUSER | CLONE_NEWUTS | CLONE_NEWPID |
                     CLONE_NEWNET | CLONE_NEWNS | CLONE_NEWIPC;
    if (unshare((int)flags) != 0) {
      status_errno(stfd, "error", errno);
      _exit(126);
    }
    char mapbuf[64];
    if (write_file_str("/proc/self/setgroups", "deny") != 0) {
      status_errno(stfd, "error", errno); _exit(126);
    }
    snprintf(mapbuf, sizeof(mapbuf), "0 %u 1", (unsigned)outerUid);
    if (write_file_str("/proc/self/uid_map", mapbuf) != 0) {
      status_errno(stfd, "error", errno); _exit(126);
    }
    snprintf(mapbuf, sizeof(mapbuf), "0 %u 1", (unsigned)outerGid);
    if (write_file_str("/proc/self/gid_map", mapbuf) != 0) {
      status_errno(stfd, "error", errno); _exit(126);
    }
    (void)setgid(0); (void)setuid(0);

    char hostname[128], lower[PATH_MAX], upper[PATH_MAX], work[PATH_MAX];
    char merged[PATH_MAX], logfile[PATH_MAX], ip[64], peerIp[64];
    char veth[32], peer[32], binds[2048], workdir[PATH_MAX], tmpv[64];
    char execsock[PATH_MAX];
    char seccompSpec[8192]; seccompSpec[0] = '\0';
    spec_get(spec, "hostname", hostname, sizeof(hostname));
    spec_get(spec, "lower", lower, sizeof(lower));
    spec_get(spec, "upper", upper, sizeof(upper));
    spec_get(spec, "work", work, sizeof(work));
    spec_get(spec, "merged", merged, sizeof(merged));
    spec_get(spec, "logfile", logfile, sizeof(logfile));
    spec_get(spec, "ip", ip, sizeof(ip));
    spec_get(spec, "peerIp", peerIp, sizeof(peerIp));
    spec_get(spec, "veth", veth, sizeof(veth));
    spec_get(spec, "peer", peer, sizeof(peer));
    spec_get(spec, "binds", binds, sizeof(binds));
    spec_get(spec, "workdir", workdir, sizeof(workdir));
    spec_get(spec, "execsock", execsock, sizeof(execsock));
    spec_get(spec, "seccomp", seccompSpec, sizeof(seccompSpec));
    int useOverlay = spec_get(spec, "overlay", tmpv, sizeof(tmpv)) &&
                     tmpv[0] == '1';
    int readonly = spec_get(spec, "readonly", tmpv, sizeof(tmpv)) &&
                   tmpv[0] == '1';
    int prefix = 24;
    if (spec_get(spec, "prefix", tmpv, sizeof(tmpv))) {
      prefix = 0;
      for (const char* q = tmpv; *q >= '0' && *q <= '9'; q++)
        prefix = prefix * 10 + (*q - '0');
      if (prefix == 0) prefix = 24;
    }

    if (hostname[0]) (void)sethostname(hostname, strlen(hostname));
    mount(NULL, "/", NULL, MS_REC | MS_PRIVATE, NULL);
    /* logfile 為 host 路徑，pivot 前先開啟保留 fd */
    int logfd = logfile[0]
        ? open(logfile, O_WRONLY | O_CREAT | O_APPEND, 0644) : -1;
    mkdirs(merged);

    int mounted = 0;
    if (useOverlay && upper[0] && work[0]) {
      mkdirs(upper); mkdirs(work);
      char opts[3 * PATH_MAX];
      snprintf(opts, sizeof(opts), "lowerdir=%s,upperdir=%s,workdir=%s",
               lower, upper, work);
      if (mount("overlay", merged, "overlay", 0, opts) == 0) {
        status_line(stfd, "overlay", "ok");
        mounted = 1;
      } else {
        status_errno(stfd, "overlay", errno);
      }
    }
    if (!mounted) {
      if (mount(lower, merged, NULL, MS_BIND | MS_REC, NULL) != 0) {
        status_errno(stfd, "error", errno);
        _exit(126);
      }
      status_line(stfd, "bindRoot", "ok");
    }
    /* 額外 bind mounts：host:cont:ro|rw 以 ; 分隔 */
    if (binds[0]) {
      char* save = NULL;
      for (char* tok = strtok_r(binds, ";", &save); tok;
           tok = strtok_r(NULL, ";", &save)) {
        char host[PATH_MAX], cont[PATH_MAX], mode[8];
        mode[0] = '\0';
        char* c1 = strchr(tok, ':');
        if (!c1) continue;
        char* c2 = strchr(c1 + 1, ':');
        size_t hlen = (size_t)(c1 - tok);
        if (hlen >= sizeof(host)) continue;
        memcpy(host, tok, hlen); host[hlen] = '\0';
        const char* contStart = c1 + 1;
        size_t clen = c2 ? (size_t)(c2 - contStart) : strlen(contStart);
        if (clen >= sizeof(cont)) continue;
        memcpy(cont, contStart, clen); cont[clen] = '\0';
        if (c2) snprintf(mode, sizeof(mode), "%s", c2 + 1);
        char dest[PATH_MAX];
        snprintf(dest, sizeof(dest), "%s%s", merged, cont);
        struct stat hs;
        if (stat(host, &hs) == 0 && S_ISDIR(hs.st_mode)) mkdirs(dest);
        else {
          char parent[PATH_MAX];
          snprintf(parent, sizeof(parent), "%s", dest);
          char* slash = strrchr(parent, '/');
          if (slash) { *slash = '\0'; mkdirs(parent); }
          int f = open(dest, O_CREAT | O_WRONLY, 0644);
          if (f >= 0) close(f);
        }
        if (mount(host, dest, NULL, MS_BIND | MS_REC, NULL) != 0) {
          status_errno(stfd, "bind", errno);
        } else {
          if (mode[0] == 'r' && mode[1] == 'o') {
            if (remount_ro(dest) != 0) status_errno(stfd, "bindRo", errno);
          }
          status_line(stfd, "bind", cont);
        }
      }
    }
    /* .oldroot 須在 readonly remount 前建立（pivot_root 需要） */
    {
      char oldrootPre[PATH_MAX];
      snprintf(oldrootPre, sizeof(oldrootPre), "%s/.oldroot", merged);
      mkdir(oldrootPre, 0755);
    }
    if (readonly) {
      if (remount_ro(merged) == 0)
        status_line(stfd, "readonly", "ok");
      else
        status_errno(stfd, "readonly", errno);
    }
    /* pivot 後路徑失效，保留 merged fd 供 exec child fchdir+chroot */
    int mergedFd = open(merged, O_DIRECTORY | O_RDONLY);

    /* 網路：lo up + veth pair + IP（netlink） */
    {
      int nl = socket(AF_NETLINK, SOCK_RAW, NETLINK_ROUTE);
      if (nl < 0) {
        status_errno(stfd, "net", errno);
      } else {
        int r = nl_if_up(nl, "lo");
        if (r == 0) status_line(stfd, "lo", "ok");
        else status_errno(stfd, "lo", -r);
        if (veth[0]) {
          r = nl_create_veth(nl, veth, peer[0] ? peer : "veth1");
          if (r == 0) {
            status_line(stfd, "veth", "ok");
            if (ip[0]) {
              r = nl_add_addr(nl, veth, ip, prefix);
              if (r == 0) status_line(stfd, "ip", ip);
              else status_errno(stfd, "ip", -r);
            }
            if (peerIp[0] && peer[0]) {
              r = nl_add_addr(nl, peer, peerIp, prefix);
              if (r != 0) status_errno(stfd, "peerIp", -r);
            }
            nl_if_up(nl, veth);
            if (peer[0]) nl_if_up(nl, peer);
          } else {
            status_errno(stfd, "veth", -r);
          }
        }
        close(nl);
      }
    }

    /* exec socket（bind 在 pivot 前，路徑為 host 路徑） */
    int listenFd = -1;
    if (execsock[0]) {
      unlink(execsock);
      listenFd = socket(AF_UNIX, SOCK_STREAM, 0);
      struct sockaddr_un un;
      memset(&un, 0, sizeof(un));
      un.sun_family = AF_UNIX;
      snprintf(un.sun_path, sizeof(un.sun_path), "%s", execsock);
      if (listenFd < 0 ||
          bind(listenFd, (struct sockaddr*)&un, sizeof(un)) != 0 ||
          listen(listenFd, 4) != 0) {
        status_errno(stfd, "execsock", errno);
        if (listenFd >= 0) close(listenFd);
        listenFd = -1;
      }
    }

    /* env=KEY=VAL 多行：supervisor 設定，init 與 exec child 皆繼承 */
    {
      const char* p = spec;
      while (*p) {
        const char* eol = strchr(p, '\n');
        size_t linelen = eol ? (size_t)(eol - p) : strlen(p);
        if (linelen > 4 && strncmp(p, "env=", 4) == 0) {
          char kv[1024];
          size_t vlen = linelen - 4;
          if (vlen >= sizeof(kv)) vlen = sizeof(kv) - 1;
          memcpy(kv, p + 4, vlen); kv[vlen] = '\0';
          char* eq = strchr(kv, '=');
          if (eq) { *eq = '\0'; setenv(kv, eq + 1, 1); }
        }
        if (!eol) break;
        p = eol + 1;
      }
    }

    pid_t init = fork();
    if (init < 0) { status_errno(stfd, "error", errno); _exit(126); }
    if (init == 0) {
      /* init（新 pid ns 的 pid 1）：pivot_root 後 exec */
      if (listenFd >= 0) close(listenFd);
      char oldroot[PATH_MAX];
      snprintf(oldroot, sizeof(oldroot), "%s/.oldroot", merged);
      if (syscall(SYS_pivot_root, merged, oldroot) != 0) {
        status_errno(stfd, "error", errno);
        _exit(126);
      }
      (void)chdir("/");
      umount2("/.oldroot", MNT_DETACH);
      rmdir("/.oldroot");
      mkdir("/proc", 0555);
      if (mount("proc", "/proc", "proc", 0, NULL) != 0)
        status_errno(stfd, "proc", errno);
      else
        status_line(stfd, "proc", "ok");
      if (workdir[0]) (void)chdir(workdir);
      if (logfd < 0) logfd = open("/dev/null", O_WRONLY);
      if (logfd >= 0) {
        dup2(logfd, STDOUT_FILENO);
        dup2(logfd, STDERR_FILENO);
        if (logfd > 2) close(logfd);
      }
      int devnull = open("/dev/null", O_RDONLY);
      if (devnull >= 0) { dup2(devnull, STDIN_FILENO); close(devnull); }
      /* seccomp：pivot/proc mount 完成後、exec 前安裝（mount 已被擋） */
      {
        int src = seccomp_install_spec(seccompSpec);
        if (src != 0) {
          status_errno(stfd, "seccomp", -src);
          _exit(126);
        }
        status_line(stfd, "seccomp",
                    seccompSpec[0] && strcmp(seccompSpec, "off") != 0
                        ? "ok" : "off");
      }
      status_line(stfd, "ready", "1");
      close(stfd);
      execvp(argv[0], argv);
      _exit(127);
    }
    /* supervisor 主迴圈 */
    {
      char pb[64];
      snprintf(pb, sizeof(pb), "%d", (int)init);
      status_line(stfd, "pid", pb);
      close(stfd);
      int initStatus = 126;
      for (;;) {
        int st = 0;
        pid_t done = waitpid(init, &st, WNOHANG);
        if (done == init) {
          initStatus = WIFEXITED(st) ? WEXITSTATUS(st) : 126;
          break;
        }
        if (listenFd < 0) {
          while (waitpid(init, &st, 0) < 0 && errno == EINTR) {}
          initStatus = WIFEXITED(st) ? WEXITSTATUS(st) : 126;
          break;
        }
        struct pollfd pfd = { .fd = listenFd, .events = POLLIN };
        if (poll(&pfd, 1, 200) <= 0) continue;
        int conn = accept(listenFd, NULL, NULL);
        if (conn < 0) continue;
        uint32_t reqLen = 0;
        ssize_t got = 0;
        while (got < 4) {
          ssize_t r = read(conn, (char*)&reqLen + got, 4 - got);
          if (r <= 0) break;
          got += r;
        }
        if (got != 4 || reqLen == 0 || reqLen > 65536) {
          close(conn);
          continue;
        }
        char* req = (char*)malloc(reqLen + 1);
        got = 0;
        while (got < (ssize_t)reqLen) {
          ssize_t r = read(conn, req + got, reqLen - got);
          if (r <= 0) break;
          got += r;
        }
        req[reqLen] = '\0';
        pid_t child = fork();
        if (child == 0) {
          dup2(conn, STDOUT_FILENO);
          dup2(conn, STDERR_FILENO);
          close(conn); close(listenFd);
          size_t cargc = 1;
          for (size_t i = 0; i + 1 < reqLen; i++)
            if (req[i] == '\0') cargc++;
          char** cargv = (char**)calloc(cargc + 1, sizeof(char*));
          size_t cai = 0; cargv[cai++] = req;
          for (size_t i = 0; i + 1 < reqLen && cai < cargc; i++)
            if (req[i] == '\0') cargv[cai++] = req + i + 1;
          cargv[cai] = NULL;
          if (mergedFd >= 0) {
            if (fchdir(mergedFd) != 0) {
              dprintf(STDERR_FILENO, "[exec] fchdir merged: %s\n",
                      strerror(errno));
              _exit(126);
            }
            if (chroot(".") != 0) {
              dprintf(STDERR_FILENO, "[exec] chroot: %s\n", strerror(errno));
              _exit(126);
            }
            (void)chdir("/");
          }
          /* seccomp：chroot 完成後、exec 前安裝（與 init 同 profile） */
          {
            int src = seccomp_install_spec(seccompSpec);
            if (src != 0) {
              dprintf(STDERR_FILENO, "[exec] seccomp: %s\n",
                      strerror(-src));
              _exit(126);
            }
          }
          execvp(cargv[0], cargv);
          dprintf(STDERR_FILENO, "[exec] execvp %s: %s\n", cargv[0],
                  strerror(errno));
          _exit(127);
        }
        free(req);
        int cst = 0;
        if (child > 0)
          while (waitpid(child, &cst, 0) < 0 && errno == EINTR) {}
        uint32_t code = 126;
        if (WIFEXITED(cst)) code = (uint32_t)WEXITSTATUS(cst);
        else if (WIFSIGNALED(cst)) code = 128 + (uint32_t)WTERMSIG(cst);
        ssize_t wr = write(conn, &code, 4);
        (void)wr;
        close(conn);
      }
      if (listenFd >= 0) close(listenFd);
      if (execsock[0]) unlink(execsock);
      _exit(initStatus);
    }
  }
  /* 父行程 */
  close(pipefd[1]);
  int st = 0;
  while (waitpid(a, &st, 0) < 0 && errno == EINTR) {}
  char* status = NULL; size_t slen = 0, scap = 0;
  char chunk[1024];
  ssize_t r;
  while ((r = read(pipefd[0], chunk, sizeof(chunk))) > 0) {
    if (slen + (size_t)r + 1 > scap) {
      scap = (slen + (size_t)r) * 2 + 1024;
      status = (char*)realloc(status, scap);
    }
    memcpy(status + slen, chunk, (size_t)r);
    slen += (size_t)r;
    status[slen] = '\0';
    if (strstr(status, "ready=1\n")) break;
  }
  close(pipefd[0]);
  int pid = 0;
  if (status) {
    char* pp = strstr(status, "pid=");
    if (pp) {
      pid = 0;
      for (const char* q = pp + 4; *q >= '0' && *q <= '9'; q++)
        pid = pid * 10 + (*q - '0');
    }
  }
  lean_obj_res arr = lean_alloc_sarray(1, 4 + slen, 4 + slen);
  uint8_t* p = lean_sarray_cptr(arr);
  p[0] = pid & 0xff; p[1] = (pid >> 8) & 0xff;
  p[2] = (pid >> 16) & 0xff; p[3] = (pid >> 24) & 0xff;
  if (slen) memcpy(p + 4, status, slen);
  free(status); free(spec); free(copy); free(argv);
  return lean_io_result_mk_ok(arr);
}

/* exec client：連 supervisor 的 unix socket，送 argv（4-byte 長度 +
   NUL 分隔），收輸出 + 結尾 4-byte exit code，回傳格式同 run_container
   （4-byte code 在前）。 */
LEAN_EXPORT lean_obj_res leanux_ipc_container_exec(lean_obj_arg sockObj,
                                                   lean_obj_arg argvBytes,
                                                   lean_obj_arg w) {
  (void)w; last_error[0] = '\0';
  const char* sockPath = lean_string_cstr(sockObj);
  size_t n = lean_sarray_size(argvBytes);
  int fd = socket(AF_UNIX, SOCK_STREAM, 0);
  if (fd < 0) {
    set_errno_error("socket");
    uint8_t r0[4] = {126, 0, 0, 0};
    return ok_bytes(r0, 4);
  }
  struct sockaddr_un un;
  memset(&un, 0, sizeof(un));
  un.sun_family = AF_UNIX;
  snprintf(un.sun_path, sizeof(un.sun_path), "%s", sockPath);
  if (connect(fd, (struct sockaddr*)&un, sizeof(un)) != 0) {
    set_errno_error("connect execsock");
    close(fd);
    uint8_t r0[4] = {126, 0, 0, 0};
    return ok_bytes(r0, 4);
  }
  uint32_t reqLen = (uint32_t)n;
  if (write(fd, &reqLen, 4) != 4 ||
      write(fd, lean_sarray_cptr(argvBytes), n) != (ssize_t)n) {
    set_errno_error("write execsock");
    close(fd);
    uint8_t r0[4] = {126, 0, 0, 0};
    return ok_bytes(r0, 4);
  }
  uint8_t* out = NULL; size_t outLen = 0, outCap = 0;
  char chunk[4096];
  ssize_t r;
  while ((r = read(fd, chunk, sizeof(chunk))) > 0) {
    if (outLen + (size_t)r > outCap) {
      outCap = (outLen + (size_t)r) * 2 + 4096;
      out = (uint8_t*)realloc(out, outCap);
    }
    memcpy(out + outLen, chunk, (size_t)r);
    outLen += (size_t)r;
  }
  close(fd);
  if (outLen < 4) {
    free(out);
    uint8_t r0[4] = {126, 0, 0, 0};
    return ok_bytes(r0, 4);
  }
  /* 結尾 4 bytes 為 exit code，搬到開頭 */
  uint32_t code;
  memcpy(&code, out + outLen - 4, 4);
  lean_obj_res arr = lean_alloc_sarray(1, outLen, outLen);
  uint8_t* p = lean_sarray_cptr(arr);
  p[0] = code & 0xff; p[1] = (code >> 8) & 0xff;
  p[2] = (code >> 16) & 0xff; p[3] = (code >> 24) & 0xff;
  memcpy(p + 4, out, outLen - 4);
  free(out);
  return lean_io_result_mk_ok(arr);
}

LEAN_EXPORT lean_obj_res leanux_ipc_pid_alive(int32_t pid, lean_obj_arg w) {
  (void)w;
  if (pid <= 0) return ok_bool(0);
  if (kill((pid_t)pid, 0) == 0) return ok_bool(1);
  return ok_bool(errno == EPERM);
}

LEAN_EXPORT lean_obj_res leanux_ipc_kill_pid(int32_t pid, int32_t sig,
                                             lean_obj_arg w) {
  (void)w; last_error[0] = '\0';
  if (kill((pid_t)pid, (int)sig) != 0) {
    set_errno_error("kill");
    return ok_bool(0);
  }
  return ok_bool(1);
}
