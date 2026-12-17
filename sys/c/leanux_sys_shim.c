/* leanux Sys C shim：Linux syscall 薄層。
 * Lean 端只看到 Int32/Int64/UInt32/String/ByteArray，不曝露 C 指標。
 * 所有函數對應 Lean IO α，回傳 lean_io_result_mk_ok 包裝。
 * 錯誤訊息存 static last_error，Lean 端 leanux_sys_last_error 取回。
 */
#define _GNU_SOURCE
#include <lean/lean.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/statvfs.h>
#include <sys/types.h>
#include <sys/utsname.h>
#include <sys/wait.h>
#include <unistd.h>

static char last_error[512];
static void set_errno_error(const char* what) {
  snprintf(last_error, sizeof(last_error), "%s: %s (errno=%d)", what, strerror(errno), errno);
}
static lean_obj_res ok_i32(int32_t v) { return lean_io_result_mk_ok(lean_box_uint32((uint32_t)v)); }
static lean_obj_res ok_i64(int64_t v) { return lean_io_result_mk_ok(lean_box_uint64((uint64_t)v)); }
static lean_obj_res ok_bool(int v) { return lean_io_result_mk_ok(lean_box(v ? 1 : 0)); }
static lean_obj_res ok_str(const char* s) { return lean_io_result_mk_ok(lean_mk_string(s)); }
static lean_obj_res ok_bytes(const uint8_t* p, size_t n) {
  lean_obj_res a = lean_alloc_sarray(1, n, n);
  if (n) memcpy(lean_sarray_cptr(a), p, n);
  return lean_io_result_mk_ok(a);
}

LEAN_EXPORT lean_obj_res leanux_sys_last_error(lean_obj_arg w) {
  (void)w; return ok_str(last_error);
}

/* spawn：argvBytes 為以 '\0' 分隔、結尾亦有 '\0' 的 ByteArray。
 * capture=0：回傳 4 bytes LE exit code（訊號結束為 128+sig，exec 失敗 127）。
 * capture=1：同上 + 子行程 stdout 全部內容（stderr 繼承父行程）。 */
LEAN_EXPORT lean_obj_res leanux_sys_spawn(lean_obj_arg argvBytes, uint8_t capture, lean_obj_arg w) {
  (void)w; last_error[0] = '\0';
  size_t n = lean_sarray_size(argvBytes);
  const char* buf = (const char*)lean_sarray_cptr(argvBytes);
  /* 複製一份可寫緩衝並切 argv */
  char* copy = (char*)malloc(n + 1);
  if (!copy) { set_errno_error("malloc"); uint8_t r[4] = {127,0,0,0}; return ok_bytes(r, 4); }
  memcpy(copy, buf, n); copy[n] = '\0';
  size_t argc = 0;
  for (size_t i = 0; i < n; i++) if (copy[i] == '\0' && i + 1 < n) argc++;
  argc += 1;
  char** argv = (char**)calloc(argc + 1, sizeof(char*));
  size_t ai = 0; argv[ai++] = copy;
  for (size_t i = 0; i + 1 < n && ai < argc; i++)
    if (copy[i] == '\0') argv[ai++] = copy + i + 1;
  argv[ai] = NULL;

  int pipefd[2] = {-1, -1};
  if (capture && pipe(pipefd) != 0) set_errno_error("pipe");

  pid_t pid = fork();
  if (pid < 0) {
    set_errno_error("fork");
    if (pipefd[0] >= 0) { close(pipefd[0]); close(pipefd[1]); }
    free(argv); free(copy);
    uint8_t r[4] = {127,0,0,0}; return ok_bytes(r, 4);
  }
  if (pid == 0) {
    if (capture && pipefd[1] >= 0) {
      dup2(pipefd[1], STDOUT_FILENO);
      close(pipefd[0]); close(pipefd[1]);
    }
    execvp(argv[0], argv);
    _exit(127);
  }
  free(argv); free(copy);
  uint8_t* out = NULL; size_t outLen = 0, outCap = 0;
  if (capture && pipefd[0] >= 0) {
    close(pipefd[1]);
    uint8_t chunk[8192]; ssize_t r;
    while ((r = read(pipefd[0], chunk, sizeof(chunk))) > 0) {
      if (outLen + (size_t)r > outCap) {
        outCap = (outLen + (size_t)r) * 2 + 8192;
        out = (uint8_t*)realloc(out, outCap);
      }
      memcpy(out + outLen, chunk, (size_t)r); outLen += (size_t)r;
    }
    close(pipefd[0]);
  }
  int status = 0;
  while (waitpid(pid, &status, 0) < 0 && errno == EINTR) {}
  int code;
  if (WIFEXITED(status)) code = WEXITSTATUS(status);
  else if (WIFSIGNALED(status)) code = 128 + WTERMSIG(status);
  else code = 127;
  lean_obj_res a = lean_alloc_sarray(1, 4 + outLen, 4 + outLen);
  uint8_t* p = lean_sarray_cptr(a);
  p[0] = code & 0xff; p[1] = (code >> 8) & 0xff; p[2] = (code >> 16) & 0xff; p[3] = (code >> 24) & 0xff;
  if (outLen) memcpy(p + 4, out, outLen);
  free(out);
  return lean_io_result_mk_ok(a);
}

LEAN_EXPORT lean_obj_res leanux_sys_kill(int32_t pid, int32_t sig, lean_obj_arg w) {
  (void)w;
  if (kill((pid_t)pid, (int)sig) != 0) { set_errno_error("kill"); return ok_bool(0); }
  return ok_bool(1);
}
LEAN_EXPORT lean_obj_res leanux_sys_getpid(lean_obj_arg w) { (void)w; return ok_i32((int32_t)getpid()); }
LEAN_EXPORT lean_obj_res leanux_sys_getppid(lean_obj_arg w) { (void)w; return ok_i32((int32_t)getppid()); }
LEAN_EXPORT lean_obj_res leanux_sys_getuid(lean_obj_arg w) { (void)w; return ok_i32((int32_t)getuid()); }
LEAN_EXPORT lean_obj_res leanux_sys_getgid(lean_obj_arg w) { (void)w; return ok_i32((int32_t)getgid()); }

/* pipe：回傳 (readFd << 32) | writeFd，失敗 -1。 */
LEAN_EXPORT lean_obj_res leanux_sys_pipe(lean_obj_arg w) {
  (void)w; int fds[2];
  if (pipe(fds) != 0) { set_errno_error("pipe"); return ok_i64(-1); }
  return ok_i64(((int64_t)fds[0] << 32) | (uint32_t)fds[1]);
}
LEAN_EXPORT lean_obj_res leanux_sys_fd_open(lean_obj_arg path, int32_t flags, int32_t mode, lean_obj_arg w) {
  (void)w;
  int fd = open(lean_string_cstr(path), (int)flags, (mode_t)mode);
  if (fd < 0) set_errno_error("open");
  return ok_i32(fd);
}
LEAN_EXPORT lean_obj_res leanux_sys_fd_read(int32_t fd, uint32_t n, lean_obj_arg w) {
  (void)w;
  uint8_t* buf = (uint8_t*)malloc(n ? n : 1);
  ssize_t r;
  do { r = read(fd, buf, n); } while (r < 0 && errno == EINTR);
  if (r < 0) { set_errno_error("read"); free(buf); return ok_bytes(NULL, 0); }
  lean_obj_res res = ok_bytes(buf, (size_t)r);
  free(buf);
  return res;
}
LEAN_EXPORT lean_obj_res leanux_sys_fd_write(int32_t fd, lean_obj_arg data, lean_obj_arg w) {
  (void)w;
  ssize_t r;
  do { r = write(fd, lean_sarray_cptr(data), lean_sarray_size(data)); }
  while (r < 0 && errno == EINTR);
  if (r < 0) set_errno_error("write");
  return ok_i64((int64_t)r);
}
LEAN_EXPORT lean_obj_res leanux_sys_fd_close(int32_t fd, lean_obj_arg w) {
  (void)w;
  if (close(fd) != 0) { set_errno_error("close"); return ok_bool(0); }
  return ok_bool(1);
}
LEAN_EXPORT lean_obj_res leanux_sys_dup2(int32_t oldfd, int32_t newfd, lean_obj_arg w) {
  (void)w;
  int r = dup2(oldfd, newfd);
  if (r < 0) set_errno_error("dup2");
  return ok_i32(r);
}
/* poll 單一 fd：回傳 revents，逾時 0，錯誤 -1。 */
LEAN_EXPORT lean_obj_res leanux_sys_poll(int32_t fd, int32_t events, int32_t timeoutMs, lean_obj_arg w) {
  (void)w;
  struct pollfd pfd = { .fd = fd, .events = (short)events, .revents = 0 };
  int r;
  do { r = poll(&pfd, 1, (int)timeoutMs); } while (r < 0 && errno == EINTR);
  if (r < 0) { set_errno_error("poll"); return ok_i32(-1); }
  if (r == 0) return ok_i32(0);
  return ok_i32(pfd.revents);
}
/* statvfs：回傳 "totalBytes freeBytes availBytes blockSize"，失敗空字串。 */
LEAN_EXPORT lean_obj_res leanux_sys_statvfs(lean_obj_arg path, lean_obj_arg w) {
  (void)w;
  struct statvfs st;
  if (statvfs(lean_string_cstr(path), &st) != 0) { set_errno_error("statvfs"); return ok_str(""); }
  char buf[256];
  snprintf(buf, sizeof(buf), "%llu %llu %llu %llu",
    (unsigned long long)st.f_blocks * st.f_frsize,
    (unsigned long long)st.f_bfree * st.f_frsize,
    (unsigned long long)st.f_bavail * st.f_frsize,
    (unsigned long long)st.f_frsize);
  return ok_str(buf);
}
/* uname：回傳 "sysname\tnodename\trelease\tversion\tmachine"，失敗空字串。 */
LEAN_EXPORT lean_obj_res leanux_sys_uname(lean_obj_arg w) {
  (void)w;
  struct utsname u;
  if (uname(&u) != 0) { set_errno_error("uname"); return ok_str(""); }
  char buf[1024];
  snprintf(buf, sizeof(buf), "%s\t%s\t%s\t%s\t%s",
    u.sysname, u.nodename, u.release, u.version, u.machine);
  return ok_str(buf);
}
LEAN_EXPORT lean_obj_res leanux_sys_sysconf(int32_t name, lean_obj_arg w) {
  (void)w;
  errno = 0;
  long r = sysconf((int)name);
  if (r < 0 && errno != 0) set_errno_error("sysconf");
  return ok_i64((int64_t)r);
}
