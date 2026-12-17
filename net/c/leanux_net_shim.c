/* leanux Net C shim：Linux socket/epoll 薄層（v0.2）。
 * Lean 端只看到 Int32(fd)/Int64/UInt32/String/ByteArray，不曝露 C 指標。
 * 失敗回 -1/空，錯誤訊息存 static last_error（leanux_net_last_error 取回）。
 * IPv4 為主（getaddrinfo 解析主機名後取第一個 IPv4）；unix socket 用路徑。
 * v0.5：IPv6（*6 函數，getaddrinfo 取第一個 IPv6）+ netlink 原始訊息傳輸
 * （請求 bytes 由 Lean 組裝、回應 bytes 交 Lean 解析，shim 不解讀內容）。
 */
#define _GNU_SOURCE
#include <lean/lean.h>
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netdb.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/epoll.h>
#include <poll.h>
#include <linux/netlink.h>
#include <linux/rtnetlink.h>
#include <sys/socket.h>
#include <sys/types.h>
#include <sys/un.h>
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

LEAN_EXPORT lean_obj_res leanux_net_last_error(lean_obj_arg w) {
  (void)w; return ok_str(last_error);
}

/* 解析 host（"" = 0.0.0.0）+ port 成 sockaddr_in。成功回 0。 */
static int resolve_in(const char* host, uint32_t port, struct sockaddr_in* out) {
  memset(out, 0, sizeof(*out));
  out->sin_family = AF_INET;
  out->sin_port = htons((uint16_t)port);
  if (!host || host[0] == '\0') { out->sin_addr.s_addr = htonl(INADDR_ANY); return 0; }
  if (inet_pton(AF_INET, host, &out->sin_addr) == 1) return 0;
  struct addrinfo hints, *res = NULL;
  memset(&hints, 0, sizeof(hints));
  hints.ai_family = AF_INET; hints.ai_socktype = SOCK_STREAM;
  int gai = getaddrinfo(host, NULL, &hints, &res);
  if (gai != 0 || !res) {
    snprintf(last_error, sizeof(last_error), "getaddrinfo(%s): %s", host, gai_strerror(gai));
    if (res) freeaddrinfo(res);
    return -1;
  }
  out->sin_addr = ((struct sockaddr_in*)res->ai_addr)->sin_addr;
  freeaddrinfo(res);
  return 0;
}

static int set_opt_int(int fd, int level, int name, int val) {
  return setsockopt(fd, level, name, &val, sizeof(val));
}

/* tcp_listen：socket + SO_REUSEADDR（+SO_REUSEPORT）+ bind + listen。 */
LEAN_EXPORT lean_obj_res leanux_net_tcp_listen(lean_obj_arg host, uint32_t port,
    int32_t backlog, uint8_t reuse_port, lean_obj_arg w) {
  (void)w; last_error[0] = '\0';
  struct sockaddr_in addr;
  if (resolve_in(lean_string_cstr(host), port, &addr) != 0) return ok_i32(-1);
  int fd = socket(AF_INET, SOCK_STREAM | SOCK_CLOEXEC, 0);
  if (fd < 0) { set_errno_error("socket"); return ok_i32(-1); }
  set_opt_int(fd, SOL_SOCKET, SO_REUSEADDR, 1);
  if (reuse_port) set_opt_int(fd, SOL_SOCKET, SO_REUSEPORT, 1);
  if (bind(fd, (struct sockaddr*)&addr, sizeof(addr)) != 0) {
    set_errno_error("bind"); close(fd); return ok_i32(-1);
  }
  if (listen(fd, backlog > 0 ? backlog : 128) != 0) {
    set_errno_error("listen"); close(fd); return ok_i32(-1);
  }
  return ok_i32(fd);
}

LEAN_EXPORT lean_obj_res leanux_net_tcp_connect(lean_obj_arg host, uint32_t port, lean_obj_arg w) {
  (void)w; last_error[0] = '\0';
  struct sockaddr_in addr;
  if (resolve_in(lean_string_cstr(host), port, &addr) != 0) return ok_i32(-1);
  int fd = socket(AF_INET, SOCK_STREAM | SOCK_CLOEXEC, 0);
  if (fd < 0) { set_errno_error("socket"); return ok_i32(-1); }
  if (connect(fd, (struct sockaddr*)&addr, sizeof(addr)) != 0) {
    set_errno_error("connect"); close(fd); return ok_i32(-1);
  }
  return ok_i32(fd);
}

/* accept（TCP/unix 共用）。 */
LEAN_EXPORT lean_obj_res leanux_net_accept(int32_t fd, lean_obj_arg w) {
  (void)w;
  int c;
  do { c = accept4(fd, NULL, NULL, SOCK_CLOEXEC); } while (c < 0 && errno == EINTR);
  if (c < 0) { set_errno_error("accept"); return ok_i32(-1); }
  return ok_i32(c);
}

LEAN_EXPORT lean_obj_res leanux_net_udp_bind(lean_obj_arg host, uint32_t port, lean_obj_arg w) {
  (void)w; last_error[0] = '\0';
  struct sockaddr_in addr;
  if (resolve_in(lean_string_cstr(host), port, &addr) != 0) return ok_i32(-1);
  int fd = socket(AF_INET, SOCK_DGRAM | SOCK_CLOEXEC, 0);
  if (fd < 0) { set_errno_error("socket"); return ok_i32(-1); }
  set_opt_int(fd, SOL_SOCKET, SO_REUSEADDR, 1);
  if (bind(fd, (struct sockaddr*)&addr, sizeof(addr)) != 0) {
    set_errno_error("bind"); close(fd); return ok_i32(-1);
  }
  return ok_i32(fd);
}

/* udp_connect：未 bind 的 UDP socket connect 到對端（之後可用 send/recv）。 */
LEAN_EXPORT lean_obj_res leanux_net_udp_connect(lean_obj_arg host, uint32_t port, lean_obj_arg w) {
  (void)w; last_error[0] = '\0';
  struct sockaddr_in addr;
  if (resolve_in(lean_string_cstr(host), port, &addr) != 0) return ok_i32(-1);
  int fd = socket(AF_INET, SOCK_DGRAM | SOCK_CLOEXEC, 0);
  if (fd < 0) { set_errno_error("socket"); return ok_i32(-1); }
  if (connect(fd, (struct sockaddr*)&addr, sizeof(addr)) != 0) {
    set_errno_error("connect"); close(fd); return ok_i32(-1);
  }
  return ok_i32(fd);
}

/* udp_connect_fd：把既有 UDP socket connect 到對端（之後可用 send/recv；
 * 某些 sandbox 禁 sendto syscall 時這是唯一可用的回覆路徑）。 */
LEAN_EXPORT lean_obj_res leanux_net_udp_connect_fd(int32_t fd, lean_obj_arg host,
    uint32_t port, lean_obj_arg w) {
  (void)w;
  struct sockaddr_in addr;
  if (resolve_in(lean_string_cstr(host), port, &addr) != 0) return ok_bool(0);
  if (connect(fd, (struct sockaddr*)&addr, sizeof(addr)) != 0) {
    set_errno_error("connect"); return ok_bool(0);
  }
  return ok_bool(1);
}

LEAN_EXPORT lean_obj_res leanux_net_send(int32_t fd, lean_obj_arg data, lean_obj_arg w) {
  (void)w;
  ssize_t n;
  do { n = send(fd, lean_sarray_cptr(data), lean_sarray_size(data), MSG_NOSIGNAL); }
  while (n < 0 && errno == EINTR);
  if (n < 0) { set_errno_error("send"); return ok_i64(-1); }
  return ok_i64(n);
}

/* recv：空 ByteArray = EOF 或錯誤（EAGAIN 亦空，last_error 可查）。 */
LEAN_EXPORT lean_obj_res leanux_net_recv(int32_t fd, uint32_t n, lean_obj_arg w) {
  (void)w;
  uint8_t* buf = (uint8_t*)malloc(n ? n : 1);
  if (!buf) { set_errno_error("malloc"); return ok_bytes(NULL, 0); }
  ssize_t r;
  do { r = recv(fd, buf, n, 0); } while (r < 0 && errno == EINTR);
  if (r < 0) { set_errno_error("recv"); free(buf); return ok_bytes(NULL, 0); }
  lean_obj_res res = ok_bytes(buf, (size_t)r);
  free(buf);
  return res;
}

LEAN_EXPORT lean_obj_res leanux_net_sendto(int32_t fd, lean_obj_arg host, uint32_t port,
    lean_obj_arg data, lean_obj_arg w) {
  (void)w;
  struct sockaddr_in addr;
  if (resolve_in(lean_string_cstr(host), port, &addr) != 0) return ok_i64(-1);
  ssize_t n;
  do { n = sendto(fd, lean_sarray_cptr(data), lean_sarray_size(data), MSG_NOSIGNAL,
                  (struct sockaddr*)&addr, sizeof(addr)); }
  while (n < 0 && errno == EINTR);
  if (n < 0) { set_errno_error("sendto"); return ok_i64(-1); }
  return ok_i64(n);
}

/* recvfrom：回 "ip port\0" + payload（IPv4/IPv6 共用，ip 不含括號）；
 * 錯誤回空。 */
LEAN_EXPORT lean_obj_res leanux_net_recvfrom(int32_t fd, uint32_t n, lean_obj_arg w) {
  (void)w;
  uint8_t* buf = (uint8_t*)malloc(n ? n : 1);
  if (!buf) { set_errno_error("malloc"); return ok_bytes(NULL, 0); }
  struct sockaddr_storage addr; socklen_t alen = sizeof(addr);
  ssize_t r;
  do { r = recvfrom(fd, buf, n, 0, (struct sockaddr*)&addr, &alen); }
  while (r < 0 && errno == EINTR);
  if (r < 0) { set_errno_error("recvfrom"); free(buf); return ok_bytes(NULL, 0); }
  char ip[INET6_ADDRSTRLEN] = ""; unsigned port = 0;
  if (addr.ss_family == AF_INET) {
    struct sockaddr_in* a = (struct sockaddr_in*)&addr;
    inet_ntop(AF_INET, &a->sin_addr, ip, sizeof(ip)); port = ntohs(a->sin_port);
  } else if (addr.ss_family == AF_INET6) {
    struct sockaddr_in6* a = (struct sockaddr_in6*)&addr;
    inet_ntop(AF_INET6, &a->sin6_addr, ip, sizeof(ip)); port = ntohs(a->sin6_port);
  }
  char hdr[96];
  int hlen = snprintf(hdr, sizeof(hdr), "%s %u", ip, port) + 1; /* 含 \0 */
  lean_obj_res a = lean_alloc_sarray(1, hlen + (size_t)r, hlen + (size_t)r);
  uint8_t* p = lean_sarray_cptr(a);
  memcpy(p, hdr, hlen);
  if (r) memcpy(p + hlen, buf, (size_t)r);
  free(buf);
  return lean_io_result_mk_ok(a);
}

LEAN_EXPORT lean_obj_res leanux_net_close(int32_t fd, lean_obj_arg w) {
  (void)w;
  if (close(fd) != 0) { set_errno_error("close"); return ok_bool(0); }
  return ok_bool(1);
}

LEAN_EXPORT lean_obj_res leanux_net_shutdown(int32_t fd, int32_t how, lean_obj_arg w) {
  (void)w;
  if (shutdown(fd, how) != 0) { set_errno_error("shutdown"); return ok_bool(0); }
  return ok_bool(1);
}

LEAN_EXPORT lean_obj_res leanux_net_set_nonblock(int32_t fd, uint8_t on, lean_obj_arg w) {
  (void)w;
  int flags = fcntl(fd, F_GETFL, 0);
  if (flags < 0) { set_errno_error("fcntl(F_GETFL)"); return ok_bool(0); }
  flags = on ? (flags | O_NONBLOCK) : (flags & ~O_NONBLOCK);
  if (fcntl(fd, F_SETFL, flags) != 0) { set_errno_error("fcntl(F_SETFL)"); return ok_bool(0); }
  return ok_bool(1);
}

/* 通用 setsockopt(int)：level/name 用 Linux 常數（SOL_SOCKET=1, IPPROTO_TCP=6,
 * SO_REUSEADDR=2, SO_REUSEPORT=15, TCP_NODELAY=1）。 */
LEAN_EXPORT lean_obj_res leanux_net_set_opt(int32_t fd, int32_t level, int32_t name,
    int32_t val, lean_obj_arg w) {
  (void)w;
  if (set_opt_int(fd, level, name, val) != 0) { set_errno_error("setsockopt"); return ok_bool(0); }
  return ok_bool(1);
}

/* 本地埠（bind port=0 後查實際埠）；失敗 -1。 */
LEAN_EXPORT lean_obj_res leanux_net_local_port(int32_t fd, lean_obj_arg w) {
  (void)w;
  struct sockaddr_storage addr; socklen_t alen = sizeof(addr);
  if (getsockname(fd, (struct sockaddr*)&addr, &alen) != 0) {
    set_errno_error("getsockname"); return ok_i32(-1);
  }
  if (addr.ss_family == AF_INET6)
    return ok_i32(ntohs(((struct sockaddr_in6*)&addr)->sin6_port));
  if (addr.ss_family == AF_INET)
    return ok_i32(ntohs(((struct sockaddr_in*)&addr)->sin_port));
  return ok_i32(-1);
}

/* 對端位址 "ip:port"（unix socket 回路徑或空字串）。 */
LEAN_EXPORT lean_obj_res leanux_net_peer_addr(int32_t fd, lean_obj_arg w) {
  (void)w;
  struct sockaddr_storage ss; socklen_t alen = sizeof(ss);
  if (getpeername(fd, (struct sockaddr*)&ss, &alen) != 0) {
    set_errno_error("getpeername"); return ok_str("");
  }
  if (ss.ss_family == AF_INET) {
    struct sockaddr_in* a = (struct sockaddr_in*)&ss;
    char ip[INET_ADDRSTRLEN], out[64];
    inet_ntop(AF_INET, &a->sin_addr, ip, sizeof(ip));
    snprintf(out, sizeof(out), "%s:%u", ip, ntohs(a->sin_port));
    return ok_str(out);
  }
  if (ss.ss_family == AF_INET6) {
    struct sockaddr_in6* a = (struct sockaddr_in6*)&ss;
    char ip[INET6_ADDRSTRLEN], out[96];
    inet_ntop(AF_INET6, &a->sin6_addr, ip, sizeof(ip));
    snprintf(out, sizeof(out), "[%s]:%u", ip, ntohs(a->sin6_port));
    return ok_str(out);
  }
  if (ss.ss_family == AF_UNIX) {
    struct sockaddr_un* u = (struct sockaddr_un*)&ss;
    return ok_str(u->sun_path);
  }
  return ok_str("");
}

/* getaddrinfo 簡化：主機名 -> 第一個 IPv4 字串；失敗回空。 */
LEAN_EXPORT lean_obj_res leanux_net_resolve(lean_obj_arg host, lean_obj_arg w) {
  (void)w; last_error[0] = '\0';
  struct sockaddr_in addr;
  if (resolve_in(lean_string_cstr(host), 0, &addr) != 0) return ok_str("");
  char ip[INET_ADDRSTRLEN];
  inet_ntop(AF_INET, &addr.sin_addr, ip, sizeof(ip));
  return ok_str(ip);
}

static int unix_addr(const char* path, struct sockaddr_un* out) {
  memset(out, 0, sizeof(*out));
  out->sun_family = AF_UNIX;
  if (strlen(path) >= sizeof(out->sun_path)) {
    snprintf(last_error, sizeof(last_error), "unix socket 路徑過長: %s", path);
    return -1;
  }
  strcpy(out->sun_path, path);
  return 0;
}

/* unix_listen：先 unlink 舊 socket 檔再 bind+listen。 */
LEAN_EXPORT lean_obj_res leanux_net_unix_listen(lean_obj_arg path, int32_t backlog, lean_obj_arg w) {
  (void)w; last_error[0] = '\0';
  const char* p = lean_string_cstr(path);
  struct sockaddr_un addr;
  if (unix_addr(p, &addr) != 0) return ok_i32(-1);
  int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
  if (fd < 0) { set_errno_error("socket"); return ok_i32(-1); }
  unlink(p);
  if (bind(fd, (struct sockaddr*)&addr, sizeof(addr)) != 0) {
    set_errno_error("bind"); close(fd); return ok_i32(-1);
  }
  if (listen(fd, backlog > 0 ? backlog : 128) != 0) {
    set_errno_error("listen"); close(fd); return ok_i32(-1);
  }
  return ok_i32(fd);
}

LEAN_EXPORT lean_obj_res leanux_net_unix_connect(lean_obj_arg path, lean_obj_arg w) {
  (void)w; last_error[0] = '\0';
  struct sockaddr_un addr;
  if (unix_addr(lean_string_cstr(path), &addr) != 0) return ok_i32(-1);
  int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
  if (fd < 0) { set_errno_error("socket"); return ok_i32(-1); }
  if (connect(fd, (struct sockaddr*)&addr, sizeof(addr)) != 0) {
    set_errno_error("connect"); close(fd); return ok_i32(-1);
  }
  return ok_i32(fd);
}

/* socketpair：回 (fd0 << 32) | fd1，失敗 -1（測試/epoll 用）。 */
LEAN_EXPORT lean_obj_res leanux_net_socketpair(lean_obj_arg w) {
  (void)w;
  int fds[2];
  if (socketpair(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0, fds) != 0) {
    set_errno_error("socketpair"); return ok_i64(-1);
  }
  return ok_i64(((int64_t)fds[0] << 32) | (uint32_t)fds[1]);
}

/* ---- epoll ---- */
LEAN_EXPORT lean_obj_res leanux_net_epoll_create(lean_obj_arg w) {
  (void)w;
  int fd = epoll_create1(EPOLL_CLOEXEC);
  if (fd < 0) { set_errno_error("epoll_create1"); return ok_i32(-1); }
  return ok_i32(fd);
}

/* op：EPOLL_CTL_ADD=1, DEL=2, MOD=3；data.fd = fd。 */
LEAN_EXPORT lean_obj_res leanux_net_epoll_ctl(int32_t epfd, int32_t op, int32_t fd,
    uint32_t events, lean_obj_arg w) {
  (void)w;
  struct epoll_event ev;
  memset(&ev, 0, sizeof(ev));
  ev.events = events;
  ev.data.fd = fd;
  if (epoll_ctl(epfd, op, fd, op == EPOLL_CTL_DEL ? NULL : &ev) != 0) {
    set_errno_error("epoll_ctl"); return ok_bool(0);
  }
  return ok_bool(1);
}

/* epoll_wait：回 packed ByteArray，每事件 8 bytes：fd i32 LE + events u32 LE。
 * 逾時回空；錯誤亦空（last_error 可查）。 */
LEAN_EXPORT lean_obj_res leanux_net_epoll_wait(int32_t epfd, uint32_t max_events,
    int32_t timeout_ms, lean_obj_arg w) {
  (void)w;
  if (max_events == 0) max_events = 64;
  struct epoll_event* evs = (struct epoll_event*)calloc(max_events, sizeof(*evs));
  if (!evs) { set_errno_error("calloc"); return ok_bytes(NULL, 0); }
  int n;
  do { n = epoll_wait(epfd, evs, (int)max_events, timeout_ms); }
  while (n < 0 && errno == EINTR);
  if (n < 0) { set_errno_error("epoll_wait"); free(evs); return ok_bytes(NULL, 0); }
  lean_obj_res a = lean_alloc_sarray(1, (size_t)n * 8, (size_t)n * 8);
  uint8_t* p = lean_sarray_cptr(a);
  for (int i = 0; i < n; i++) {
    int32_t fd = evs[i].data.fd;
    uint32_t e = evs[i].events;
    memcpy(p + i * 8, &fd, 4);
    memcpy(p + i * 8 + 4, &e, 4);
  }
  free(evs);
  return lean_io_result_mk_ok(a);
}

/* ---- IPv6（v0.5）---- */
/* 解析 host（"" = ::）+ port 成 sockaddr_in6。成功回 0。 */
static int resolve_in6(const char* host, uint32_t port, struct sockaddr_in6* out) {
  memset(out, 0, sizeof(*out));
  out->sin6_family = AF_INET6;
  out->sin6_port = htons((uint16_t)port);
  if (!host || host[0] == '\0') { out->sin6_addr = in6addr_any; return 0; }
  if (inet_pton(AF_INET6, host, &out->sin6_addr) == 1) return 0;
  struct addrinfo hints, *res = NULL;
  memset(&hints, 0, sizeof(hints));
  hints.ai_family = AF_INET6; hints.ai_socktype = SOCK_STREAM;
  int gai = getaddrinfo(host, NULL, &hints, &res);
  if (gai != 0 || !res) {
    snprintf(last_error, sizeof(last_error), "getaddrinfo6(%s): %s", host, gai_strerror(gai));
    if (res) freeaddrinfo(res);
    return -1;
  }
  out->sin6_addr = ((struct sockaddr_in6*)res->ai_addr)->sin6_addr;
  freeaddrinfo(res);
  return 0;
}

LEAN_EXPORT lean_obj_res leanux_net_tcp_listen6(lean_obj_arg host, uint32_t port,
    int32_t backlog, uint8_t reuse_port, lean_obj_arg w) {
  (void)w; last_error[0] = '\0';
  struct sockaddr_in6 addr;
  if (resolve_in6(lean_string_cstr(host), port, &addr) != 0) return ok_i32(-1);
  int fd = socket(AF_INET6, SOCK_STREAM | SOCK_CLOEXEC, 0);
  if (fd < 0) { set_errno_error("socket6"); return ok_i32(-1); }
  set_opt_int(fd, SOL_SOCKET, SO_REUSEADDR, 1);
  if (reuse_port) set_opt_int(fd, SOL_SOCKET, SO_REUSEPORT, 1);
  if (bind(fd, (struct sockaddr*)&addr, sizeof(addr)) != 0) {
    set_errno_error("bind6"); close(fd); return ok_i32(-1);
  }
  if (listen(fd, backlog > 0 ? backlog : 128) != 0) {
    set_errno_error("listen6"); close(fd); return ok_i32(-1);
  }
  return ok_i32(fd);
}

LEAN_EXPORT lean_obj_res leanux_net_tcp_connect6(lean_obj_arg host, uint32_t port, lean_obj_arg w) {
  (void)w; last_error[0] = '\0';
  struct sockaddr_in6 addr;
  if (resolve_in6(lean_string_cstr(host), port, &addr) != 0) return ok_i32(-1);
  int fd = socket(AF_INET6, SOCK_STREAM | SOCK_CLOEXEC, 0);
  if (fd < 0) { set_errno_error("socket6"); return ok_i32(-1); }
  if (connect(fd, (struct sockaddr*)&addr, sizeof(addr)) != 0) {
    set_errno_error("connect6"); close(fd); return ok_i32(-1);
  }
  return ok_i32(fd);
}

LEAN_EXPORT lean_obj_res leanux_net_udp_bind6(lean_obj_arg host, uint32_t port, lean_obj_arg w) {
  (void)w; last_error[0] = '\0';
  struct sockaddr_in6 addr;
  if (resolve_in6(lean_string_cstr(host), port, &addr) != 0) return ok_i32(-1);
  int fd = socket(AF_INET6, SOCK_DGRAM | SOCK_CLOEXEC, 0);
  if (fd < 0) { set_errno_error("socket6"); return ok_i32(-1); }
  set_opt_int(fd, SOL_SOCKET, SO_REUSEADDR, 1);
  if (bind(fd, (struct sockaddr*)&addr, sizeof(addr)) != 0) {
    set_errno_error("bind6"); close(fd); return ok_i32(-1);
  }
  return ok_i32(fd);
}

LEAN_EXPORT lean_obj_res leanux_net_udp_connect6(lean_obj_arg host, uint32_t port, lean_obj_arg w) {
  (void)w; last_error[0] = '\0';
  struct sockaddr_in6 addr;
  if (resolve_in6(lean_string_cstr(host), port, &addr) != 0) return ok_i32(-1);
  int fd = socket(AF_INET6, SOCK_DGRAM | SOCK_CLOEXEC, 0);
  if (fd < 0) { set_errno_error("socket6"); return ok_i32(-1); }
  if (connect(fd, (struct sockaddr*)&addr, sizeof(addr)) != 0) {
    set_errno_error("connect6"); close(fd); return ok_i32(-1);
  }
  return ok_i32(fd);
}

LEAN_EXPORT lean_obj_res leanux_net_udp_connect_fd6(int32_t fd, lean_obj_arg host,
    uint32_t port, lean_obj_arg w) {
  (void)w;
  struct sockaddr_in6 addr;
  if (resolve_in6(lean_string_cstr(host), port, &addr) != 0) return ok_bool(0);
  if (connect(fd, (struct sockaddr*)&addr, sizeof(addr)) != 0) {
    set_errno_error("connect6"); return ok_bool(0);
  }
  return ok_bool(1);
}

/* 主機名 -> 第一個 IPv6 字串；失敗回空。 */
LEAN_EXPORT lean_obj_res leanux_net_resolve6(lean_obj_arg host, lean_obj_arg w) {
  (void)w; last_error[0] = '\0';
  struct sockaddr_in6 addr;
  if (resolve_in6(lean_string_cstr(host), 0, &addr) != 0) return ok_str("");
  char ip[INET6_ADDRSTRLEN];
  inet_ntop(AF_INET6, &addr.sin6_addr, ip, sizeof(ip));
  return ok_str(ip);
}

/* 主機名 -> 全部位址，每行 "4 <ip>" 或 "6 <ip>"（去重）；失敗回空。 */
LEAN_EXPORT lean_obj_res leanux_net_resolve_all(lean_obj_arg host, lean_obj_arg w) {
  (void)w; last_error[0] = '\0';
  struct addrinfo hints, *res = NULL;
  memset(&hints, 0, sizeof(hints));
  hints.ai_family = AF_UNSPEC; hints.ai_socktype = SOCK_STREAM;
  int gai = getaddrinfo(lean_string_cstr(host), NULL, &hints, &res);
  if (gai != 0 || !res) {
    snprintf(last_error, sizeof(last_error), "getaddrinfo(%s): %s",
             lean_string_cstr(host), gai_strerror(gai));
    if (res) freeaddrinfo(res);
    return ok_str("");
  }
  char out[4096]; size_t used = 0; out[0] = '\0';
  for (struct addrinfo* ai = res; ai; ai = ai->ai_next) {
    char line[96];
    if (ai->ai_family == AF_INET) {
      char ip[INET_ADDRSTRLEN];
      inet_ntop(AF_INET, &((struct sockaddr_in*)ai->ai_addr)->sin_addr, ip, sizeof(ip));
      snprintf(line, sizeof(line), "4 %s\n", ip);
    } else if (ai->ai_family == AF_INET6) {
      char ip[INET6_ADDRSTRLEN];
      inet_ntop(AF_INET6, &((struct sockaddr_in6*)ai->ai_addr)->sin6_addr, ip, sizeof(ip));
      snprintf(line, sizeof(line), "6 %s\n", ip);
    } else continue;
    if (strstr(out, line)) continue;
    size_t ll = strlen(line);
    if (used + ll + 1 > sizeof(out)) break;
    memcpy(out + used, line, ll + 1); used += ll;
  }
  freeaddrinfo(res);
  return ok_str(out);
}

/* ---- netlink（v0.5）：原始訊息傳輸，解析在 Lean ---- */
/* 送出 Lean 組裝的 rtnetlink 請求，收集回應 datagram 直到 NLMSG_DONE(3)
 * 或 NLMSG_ERROR(2) 或逾時；回串接的原始 bytes，錯誤回空。 */
LEAN_EXPORT lean_obj_res leanux_net_nl_request(lean_obj_arg req, int32_t timeout_ms,
    lean_obj_arg w) {
  (void)w; last_error[0] = '\0';
  int fd = socket(AF_NETLINK, SOCK_RAW | SOCK_CLOEXEC, NETLINK_ROUTE);
  if (fd < 0) { set_errno_error("socket(netlink)"); return ok_bytes(NULL, 0); }
  struct sockaddr_nl sa; memset(&sa, 0, sizeof(sa));
  sa.nl_family = AF_NETLINK;
  if (bind(fd, (struct sockaddr*)&sa, sizeof(sa)) != 0) {
    set_errno_error("bind(netlink)"); close(fd); return ok_bytes(NULL, 0);
  }
  struct sockaddr_nl dst; memset(&dst, 0, sizeof(dst));
  dst.nl_family = AF_NETLINK;
  ssize_t sent = sendto(fd, lean_sarray_cptr(req), lean_sarray_size(req), 0,
                        (struct sockaddr*)&dst, sizeof(dst));
  if (sent < 0) { set_errno_error("sendto(netlink)"); close(fd); return ok_bytes(NULL, 0); }
  size_t cap = 65536, used = 0;
  uint8_t* buf = (uint8_t*)malloc(cap);
  if (!buf) { set_errno_error("malloc"); close(fd); return ok_bytes(NULL, 0); }
  int done = 0;
  while (!done) {
    struct pollfd pfd = { .fd = fd, .events = POLLIN };
    int pr = poll(&pfd, 1, timeout_ms > 0 ? timeout_ms : 2000);
    if (pr == 0) { snprintf(last_error, sizeof(last_error), "netlink 逾時"); break; }
    if (pr < 0) { if (errno == EINTR) continue; set_errno_error("poll(netlink)"); break; }
    if (used + 32768 > cap) {
      cap *= 2;
      uint8_t* nb = (uint8_t*)realloc(buf, cap);
      if (!nb) { set_errno_error("realloc"); break; }
      buf = nb;
    }
    ssize_t r = recv(fd, buf + used, cap - used, 0);
    if (r < 0) { if (errno == EINTR) continue; set_errno_error("recv(netlink)"); break; }
    /* 掃描本批訊息找 DONE/ERROR（nlmsghdr: len u32, type u16, ...） */
    size_t off = used, end = used + (size_t)r;
    while (off + 16 <= end) {
      uint32_t mlen; uint16_t mtype;
      memcpy(&mlen, buf + off, 4); memcpy(&mtype, buf + off + 4, 2);
      if (mtype == NLMSG_DONE || mtype == NLMSG_ERROR) done = 1;
      if (mlen < 16) break;
      off += (mlen + 3) & ~3u;
    }
    used = end;
  }
  close(fd);
  lean_obj_res res = ok_bytes(buf, used);
  free(buf);
  return res;
}

/* 訂閱 rtnetlink multicast groups（RTMGRP_*），等 timeout_ms 內的第一批
 * 事件 datagram 並回原始 bytes；逾時回空且 last_error 清空（非錯誤）。 */
LEAN_EXPORT lean_obj_res leanux_net_nl_listen(uint32_t groups, int32_t timeout_ms,
    lean_obj_arg w) {
  (void)w; last_error[0] = '\0';
  int fd = socket(AF_NETLINK, SOCK_RAW | SOCK_CLOEXEC, NETLINK_ROUTE);
  if (fd < 0) { set_errno_error("socket(netlink)"); return ok_bytes(NULL, 0); }
  struct sockaddr_nl sa; memset(&sa, 0, sizeof(sa));
  sa.nl_family = AF_NETLINK; sa.nl_groups = groups;
  if (bind(fd, (struct sockaddr*)&sa, sizeof(sa)) != 0) {
    set_errno_error("bind(netlink groups)"); close(fd); return ok_bytes(NULL, 0);
  }
  struct pollfd pfd = { .fd = fd, .events = POLLIN };
  int pr;
  do { pr = poll(&pfd, 1, timeout_ms); } while (pr < 0 && errno == EINTR);
  if (pr == 0) { close(fd); return ok_bytes(NULL, 0); } /* 逾時：無事件 */
  if (pr < 0) { set_errno_error("poll(netlink)"); close(fd); return ok_bytes(NULL, 0); }
  uint8_t buf[32768];
  ssize_t r = recv(fd, buf, sizeof(buf), 0);
  close(fd);
  if (r < 0) { set_errno_error("recv(netlink)"); return ok_bytes(NULL, 0); }
  return ok_bytes(buf, (size_t)r);
}
