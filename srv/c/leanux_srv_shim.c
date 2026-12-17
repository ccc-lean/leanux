/* leanux Srv C shim：高效能 server 用 Linux 專屬 syscall 薄層（v0.2.5）。
 * 補 Net 層未涵蓋者：非阻塞 recv/send（區分 EAGAIN/EOF/錯誤）、
 * accept4(SOCK_NONBLOCK)、sendfile/splice 零拷貝、TCP_CORK/TCP_FASTOPEN。
 * Lean 端只看到 Int32(fd)/Int64/String/ByteArray。
 * 回傳慣例：Int64 >=0 成功量、-1 = EAGAIN（稍後再試）、-2 = 錯誤
 * （訊息存 last_error，leanux_srv_last_error 取回）。
 * recv 回 ByteArray，首 byte 為狀態：0=有資料、1=EAGAIN、2=EOF、3=錯誤。
 */
#define _GNU_SOURCE
#include <lean/lean.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/sendfile.h>
#include <sys/socket.h>
#include <sys/types.h>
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

LEAN_EXPORT lean_obj_res leanux_srv_last_error(lean_obj_arg w) {
  (void)w; return ok_str(last_error);
}

/* accept4 非阻塞：回新 fd；-1=EAGAIN、-2=錯誤。 */
LEAN_EXPORT lean_obj_res leanux_srv_accept4(int32_t fd, lean_obj_arg w) {
  (void)w;
  int c;
  do { c = accept4(fd, NULL, NULL, SOCK_NONBLOCK | SOCK_CLOEXEC); }
  while (c < 0 && errno == EINTR);
  if (c < 0) {
    if (errno == EAGAIN || errno == EWOULDBLOCK) return ok_i32(-1);
    set_errno_error("accept4"); return ok_i32(-2);
  }
  return ok_i32(c);
}

/* 非阻塞 recv：回 [狀態 byte] ++ 資料。 */
LEAN_EXPORT lean_obj_res leanux_srv_recv(int32_t fd, uint32_t n, lean_obj_arg w) {
  (void)w;
  uint8_t* buf = (uint8_t*)malloc((size_t)n + 1);
  if (!buf) { set_errno_error("malloc"); uint8_t s = 3; return ok_bytes(&s, 1); }
  ssize_t r;
  do { r = recv(fd, buf + 1, n, 0); } while (r < 0 && errno == EINTR);
  if (r < 0) {
    uint8_t s = (errno == EAGAIN || errno == EWOULDBLOCK) ? 1 : 3;
    if (s == 3) set_errno_error("recv");
    buf[0] = s;
    lean_obj_res res = ok_bytes(buf, 1);
    free(buf);
    return res;
  }
  buf[0] = (r == 0) ? 2 : 0;
  lean_obj_res res = ok_bytes(buf, (size_t)r + 1);
  free(buf);
  return res;
}

/* 非阻塞 send（data 從 offset 起送，避免 Lean 端 extract 拷貝）。 */
LEAN_EXPORT lean_obj_res leanux_srv_send(int32_t fd, lean_obj_arg data,
    uint64_t offset, lean_obj_arg w) {
  (void)w;
  size_t size = lean_sarray_size(data);
  if (offset >= size) return ok_i64(0);
  ssize_t n;
  do {
    n = send(fd, lean_sarray_cptr(data) + offset, size - (size_t)offset, MSG_NOSIGNAL);
  } while (n < 0 && errno == EINTR);
  if (n < 0) {
    if (errno == EAGAIN || errno == EWOULDBLOCK) return ok_i64(-1);
    set_errno_error("send"); return ok_i64(-2);
  }
  return ok_i64(n);
}

/* sendfile 零拷貝：檔案 in_fd 從 offset 起送 count bytes 到 socket out_fd。 */
LEAN_EXPORT lean_obj_res leanux_srv_sendfile(int32_t out_fd, int32_t in_fd,
    int64_t offset, uint64_t count, lean_obj_arg w) {
  (void)w;
  off_t off = (off_t)offset;
  ssize_t n;
  do { n = sendfile(out_fd, in_fd, &off, (size_t)count); }
  while (n < 0 && errno == EINTR);
  if (n < 0) {
    if (errno == EAGAIN || errno == EWOULDBLOCK) return ok_i64(-1);
    set_errno_error("sendfile"); return ok_i64(-2);
  }
  return ok_i64(n);
}

/* splice 零拷貝轉發（proxy 用；in/out 至少一端為 pipe）。 */
LEAN_EXPORT lean_obj_res leanux_srv_splice(int32_t in_fd, int32_t out_fd,
    uint64_t count, lean_obj_arg w) {
  (void)w;
  ssize_t n;
  do { n = splice(in_fd, NULL, out_fd, NULL, (size_t)count,
                  SPLICE_F_MOVE | SPLICE_F_NONBLOCK); }
  while (n < 0 && errno == EINTR);
  if (n < 0) {
    if (errno == EAGAIN || errno == EWOULDBLOCK) return ok_i64(-1);
    set_errno_error("splice"); return ok_i64(-2);
  }
  return ok_i64(n);
}

/* 開唯讀檔案 fd（sendfile 來源）。失敗回 -1。 */
LEAN_EXPORT lean_obj_res leanux_srv_open_ro(lean_obj_arg path, lean_obj_arg w) {
  (void)w; last_error[0] = '\0';
  int fd = open(lean_string_cstr(path), O_RDONLY | O_CLOEXEC);
  if (fd < 0) { set_errno_error("open"); return ok_i32(-1); }
  return ok_i32(fd);
}

LEAN_EXPORT lean_obj_res leanux_srv_close(int32_t fd, lean_obj_arg w) {
  (void)w;
  return ok_bool(close(fd) == 0);
}

/* TCP_CORK：攢小封包（headers+body 合送時用）。 */
LEAN_EXPORT lean_obj_res leanux_srv_set_cork(int32_t fd, uint8_t on, lean_obj_arg w) {
  (void)w;
  int v = on ? 1 : 0;
  if (setsockopt(fd, IPPROTO_TCP, TCP_CORK, &v, sizeof(v)) != 0) {
    set_errno_error("setsockopt(TCP_CORK)"); return ok_bool(0);
  }
  return ok_bool(1);
}

/* TCP_FASTOPEN：listener 上啟用（qlen = TFO 佇列長度）。 */
LEAN_EXPORT lean_obj_res leanux_srv_set_fastopen(int32_t fd, int32_t qlen,
    lean_obj_arg w) {
  (void)w;
  int v = qlen > 0 ? qlen : 5;
  if (setsockopt(fd, IPPROTO_TCP, TCP_FASTOPEN, &v, sizeof(v)) != 0) {
    set_errno_error("setsockopt(TCP_FASTOPEN)"); return ok_bool(0);
  }
  return ok_bool(1);
}

/* ---- v0.5：多 worker（fork/wait/signal）與 splice proxy（pipe） ---- */
#include <signal.h>
#include <sys/prctl.h>
#include <sys/stat.h>
#include <sys/wait.h>

static volatile sig_atomic_t term_flag = 0;

/* fork：回子 pid（父）、0（子）、-1 錯誤。子行程設 PR_SET_PDEATHSIG=SIGTERM，
 * 父行程被殺（含 SIGKILL）時子行程自動收到 SIGTERM，不留孤兒 worker。 */
LEAN_EXPORT lean_obj_res leanux_srv_fork(lean_obj_arg w) {
  (void)w;
  pid_t pid = fork();
  if (pid < 0) { set_errno_error("fork"); return ok_i32(-1); }
  if (pid == 0) prctl(PR_SET_PDEATHSIG, SIGTERM);
  return ok_i32((int32_t)pid);
}

LEAN_EXPORT lean_obj_res leanux_srv_getpid(lean_obj_arg w) {
  (void)w; return ok_i32((int32_t)getpid());
}

/* waitpid(-1)：blocking!=0 阻塞等任一子行程結束；回 pid、0=尚無（WNOHANG）、
 * -1=無子行程/錯誤。 */
LEAN_EXPORT lean_obj_res leanux_srv_waitpid_any(uint8_t blocking, lean_obj_arg w) {
  (void)w;
  int status;
  pid_t pid;
  do { pid = waitpid(-1, &status, blocking ? 0 : WNOHANG); }
  while (pid < 0 && errno == EINTR && !term_flag);
  if (pid < 0) {
    if (errno != ECHILD) set_errno_error("waitpid");
    return ok_i32(-1);
  }
  return ok_i32((int32_t)pid);
}

LEAN_EXPORT lean_obj_res leanux_srv_kill(int32_t pid, int32_t sig, lean_obj_arg w) {
  (void)w;
  if (kill((pid_t)pid, (int)sig) != 0) { set_errno_error("kill"); return ok_bool(0); }
  return ok_bool(1);
}

/* SIGTERM/SIGINT handler：只設旗標（async-signal-safe），Lean 迴圈輪詢。
 * handler 不帶 SA_RESTART，讓阻塞中的 waitpid/epoll_wait 被 EINTR 打斷。 */
static void term_handler(int sig) { (void)sig; term_flag = 1; }

LEAN_EXPORT lean_obj_res leanux_srv_install_term_handler(lean_obj_arg w) {
  (void)w;
  struct sigaction sa;
  memset(&sa, 0, sizeof(sa));
  sa.sa_handler = term_handler;
  sigemptyset(&sa.sa_mask);
  sa.sa_flags = 0;
  if (sigaction(SIGTERM, &sa, NULL) != 0 || sigaction(SIGINT, &sa, NULL) != 0) {
    set_errno_error("sigaction"); return ok_bool(0);
  }
  /* 寫入已關閉 socket 用 MSG_NOSIGNAL 防護；pipe splice 端仍可能 SIGPIPE */
  signal(SIGPIPE, SIG_IGN);
  return ok_bool(1);
}

LEAN_EXPORT lean_obj_res leanux_srv_term_received(lean_obj_arg w) {
  (void)w; return ok_bool(term_flag != 0);
}

/* _exit：worker 子行程結束用，避免重複 flush 父行程的 stdio buffer。 */
LEAN_EXPORT lean_obj_res leanux_srv_exit_process(int32_t code, lean_obj_arg w) {
  (void)w; _exit((int)code);
  return ok_bool(1); /* unreachable */
}

/* sysconf(_SC_NPROCESSORS_ONLN)：線上核數，失敗回 1。 */
LEAN_EXPORT lean_obj_res leanux_srv_nproc(lean_obj_arg w) {
  (void)w;
  long n = sysconf(_SC_NPROCESSORS_ONLN);
  return ok_i32(n > 0 ? (int32_t)n : 1);
}

/* 非阻塞 pipe（splice 中繼）：回 (read_fd << 32) | write_fd，失敗 -1。
 * 嘗試把 pipe 容量拉到 1MB（失敗不致命，維持預設 64KB）。 */
LEAN_EXPORT lean_obj_res leanux_srv_pipe(lean_obj_arg w) {
  (void)w;
  int fds[2];
  if (pipe2(fds, O_NONBLOCK | O_CLOEXEC) != 0) {
    set_errno_error("pipe2"); return ok_i64(-1);
  }
  fcntl(fds[1], F_SETPIPE_SZ, 1048576);
  return ok_i64(((int64_t)fds[0] << 32) | (uint32_t)fds[1]);
}

/* dup fd（靜態檔 fd 快取：快取持有原 fd，每次 sendfile 用 dup 出的 fd）。 */
LEAN_EXPORT lean_obj_res leanux_srv_dup(int32_t fd, lean_obj_arg w) {
  (void)w;
  int nfd = fcntl(fd, F_DUPFD_CLOEXEC, 0);
  if (nfd < 0) { set_errno_error("dup"); return ok_i32(-1); }
  return ok_i32(nfd);
}

/* fstat 驗證快取 fd 仍對應同一檔案：回 "ino size mtimeSec mtimeNsec"，失敗空字串。 */
LEAN_EXPORT lean_obj_res leanux_srv_fstat(int32_t fd, lean_obj_arg w) {
  (void)w;
  struct stat st;
  if (fstat(fd, &st) != 0) { set_errno_error("fstat"); return ok_str(""); }
  char buf[128];
  snprintf(buf, sizeof(buf), "%llu %lld %lld %lld",
           (unsigned long long)st.st_ino, (long long)st.st_size,
           (long long)st.st_mtim.tv_sec, (long long)st.st_mtim.tv_nsec);
  return ok_str(buf);
}

/* 連線池 checkout 驗證：MSG_PEEK 非阻塞窺看。
 * 回 1=存活且無待讀資料（EAGAIN）、0=EOF、2=有未讀資料（狀態不明，棄用）、-1=錯誤。 */
LEAN_EXPORT lean_obj_res leanux_srv_peek(int32_t fd, lean_obj_arg w) {
  (void)w;
  char c;
  ssize_t n;
  do { n = recv(fd, &c, 1, MSG_PEEK | MSG_DONTWAIT); }
  while (n < 0 && errno == EINTR);
  if (n == 0) return ok_i32(0);
  if (n > 0) return ok_i32(2);
  if (errno == EAGAIN || errno == EWOULDBLOCK) return ok_i32(1);
  set_errno_error("recv(MSG_PEEK)");
  return ok_i32(-1);
}
