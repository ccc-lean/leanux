/* leanux_perf_shim.c — perf_event / fanotify / audit / uevent / KVM 探測薄層
 *
 * 設計原則（比照其他層）：C 只做 syscall，解析與格式化在 Lean。
 * 所有函數回傳：成功 >= 0（fd 或值），失敗回 -errno，Lean 端據此誠實回報。
 * 字串回傳函數以 "ERR <errno> <strerror>" 表示失敗。
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <linux/audit.h>
#include <linux/fanotify.h>
#include <linux/kvm.h>
#include <linux/netlink.h>
#include <linux/perf_event.h>
#include <poll.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <sys/syscall.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <unistd.h>
#include <lean/lean.h>

/* ---------- perf_event ---------- */

/* type: PERF_TYPE_HARDWARE=0 / SOFTWARE=1；config: PERF_COUNT_*；
 * pid: 0=self, >0=指定行程, -1=所有行程（需 cpu>=0）；
 * inherit: 子行程繼承計數。回 fd 或 -errno。 */
LEAN_EXPORT int64_t leanux_perf_open(uint32_t type, uint64_t config,
                                     int64_t pid, uint8_t inherit) {
  struct perf_event_attr attr;
  memset(&attr, 0, sizeof(attr));
  attr.type = type;
  attr.size = sizeof(attr);
  attr.config = config;
  attr.disabled = 1;
  attr.inherit = inherit ? 1 : 0;
  attr.exclude_kernel = 0;
  attr.exclude_hv = 0;
  long fd = syscall(SYS_perf_event_open, &attr, (pid_t)pid, -1, -1, 0);
  if (fd < 0) return -(int64_t)errno;
  return fd;
}

LEAN_EXPORT int64_t leanux_perf_ctl(int64_t fd, uint32_t cmd) {
  /* cmd: 0=enable 1=disable 2=reset */
  unsigned long req = cmd == 0   ? PERF_EVENT_IOC_ENABLE
                      : cmd == 1 ? PERF_EVENT_IOC_DISABLE
                                 : PERF_EVENT_IOC_RESET;
  if (ioctl((int)fd, req, 0) < 0) return -(int64_t)errno;
  return 0;
}

/* 讀計數值；失敗回 -errno（計數本身恆 >=0，負值即錯誤）。 */
LEAN_EXPORT int64_t leanux_perf_read(int64_t fd) {
  uint64_t v = 0;
  ssize_t n = read((int)fd, &v, sizeof(v));
  if (n != (ssize_t)sizeof(v)) return n < 0 ? -(int64_t)errno : -EIO;
  return (int64_t)v;
}

LEAN_EXPORT int64_t leanux_perf_close(int64_t fd) {
  return close((int)fd) < 0 ? -(int64_t)errno : 0;
}

/* 量測外部命令：fork 子行程（先 SIGSTOP 自停），父行程在其 pid 上開
 * cycles/instructions/cache-misses（inherit），SIGCONT 後 wait，讀值。
 * argv 以 \x1f 分隔。回 "cycles instructions cacheMisses exitCode"
 * 或 "ERR <errno> <strerror>"（如 perf 被 paranoid/seccomp 擋）。 */
LEAN_EXPORT lean_obj_res leanux_perf_measure_cmd(b_lean_obj_arg argv_s) {
  const char *s = lean_string_cstr(argv_s);
  char *copy = strdup(s);
  char *argv[64];
  int argc = 0;
  char *save = NULL;
  for (char *tok = strtok_r(copy, "\x1f", &save); tok && argc < 63;
       tok = strtok_r(NULL, "\x1f", &save))
    argv[argc++] = tok;
  argv[argc] = NULL;
  char buf[256];
  if (argc == 0) {
    free(copy);
    return lean_mk_string("ERR 22 empty argv");
  }
  pid_t child = fork();
  if (child == 0) {
    raise(SIGSTOP);
    execvp(argv[0], argv);
    _exit(127);
  }
  if (child < 0) {
    snprintf(buf, sizeof(buf), "ERR %d %s", errno, strerror(errno));
    free(copy);
    return lean_mk_string(buf);
  }
  int status = 0;
  waitpid(child, &status, WUNTRACED); /* 等子行程停住 */
  static const uint64_t cfgs[3] = {PERF_COUNT_HW_CPU_CYCLES,
                                   PERF_COUNT_HW_INSTRUCTIONS,
                                   PERF_COUNT_HW_CACHE_MISSES};
  int64_t fds[3] = {-1, -1, -1};
  int err = 0;
  for (int i = 0; i < 3; i++) {
    fds[i] = leanux_perf_open(PERF_TYPE_HARDWARE, cfgs[i], child, 1);
    if (fds[i] < 0) { err = (int)-fds[i]; break; }
  }
  if (err) {
    kill(child, SIGKILL);
    waitpid(child, &status, 0);
    for (int i = 0; i < 3; i++) if (fds[i] >= 0) close((int)fds[i]);
    snprintf(buf, sizeof(buf), "ERR %d %s", err, strerror(err));
    free(copy);
    return lean_mk_string(buf);
  }
  for (int i = 0; i < 3; i++) leanux_perf_ctl(fds[i], 0);
  kill(child, SIGCONT);
  waitpid(child, &status, 0);
  int64_t vals[3];
  for (int i = 0; i < 3; i++) {
    leanux_perf_ctl(fds[i], 1);
    vals[i] = leanux_perf_read(fds[i]);
    close((int)fds[i]);
  }
  int code = WIFEXITED(status) ? WEXITSTATUS(status)
             : WIFSIGNALED(status) ? 128 + WTERMSIG(status) : -1;
  snprintf(buf, sizeof(buf), "%lld %lld %lld %d", (long long)vals[0],
           (long long)vals[1], (long long)vals[2], code);
  free(copy);
  return lean_mk_string(buf);
}

/* ---------- fanotify ---------- */

/* 回 fd 或 -errno（無 CAP_SYS_ADMIN 時 EPERM）。 */
LEAN_EXPORT int64_t leanux_perf_fanotify_init(void) {
  long fd = syscall(SYS_fanotify_init, FAN_CLASS_NOTIF | FAN_NONBLOCK,
                    O_RDONLY | O_CLOEXEC);
  if (fd < 0) return -(int64_t)errno;
  return fd;
}

/* 監看 path（檔案或目錄）；mask 用 FAN_ACCESS/FAN_MODIFY/FAN_OPEN 等。
 * 回 0 或 -errno。 */
LEAN_EXPORT int64_t leanux_perf_fanotify_mark(int64_t fd, b_lean_obj_arg path,
                                              uint64_t mask) {
  const char *p = lean_string_cstr(path);
  long r = syscall(SYS_fanotify_mark, (int)fd, FAN_MARK_ADD, mask,
                   AT_FDCWD, p);
  if (r < 0) return -(int64_t)errno;
  return 0;
}

/* 等 timeout_ms 讀事件，回每行 "mask pid"（fd 關閉不外露）；
 * 逾時回空字串；失敗回 "ERR <errno> <strerror>"。 */
LEAN_EXPORT lean_obj_res leanux_perf_fanotify_read(int64_t fd,
                                                   uint32_t timeout_ms) {
  struct pollfd pfd = {.fd = (int)fd, .events = POLLIN};
  int pr = poll(&pfd, 1, (int)timeout_ms);
  if (pr == 0) return lean_mk_string("");
  if (pr < 0) {
    char buf[128];
    snprintf(buf, sizeof(buf), "ERR %d %s", errno, strerror(errno));
    return lean_mk_string(buf);
  }
  char raw[8192];
  ssize_t n = read((int)fd, raw, sizeof(raw));
  if (n < 0) {
    char buf[128];
    snprintf(buf, sizeof(buf), "ERR %d %s", errno, strerror(errno));
    return lean_mk_string(buf);
  }
  char out[4096];
  size_t off = 0;
  out[0] = 0;
  for (char *p = raw; p + sizeof(struct fanotify_event_metadata) <= raw + n;) {
    struct fanotify_event_metadata *m = (void *)p;
    if (m->event_len < sizeof(*m)) break;
    int w = snprintf(out + off, sizeof(out) - off, "%llu %d\n",
                     (unsigned long long)m->mask, m->pid);
    if (w < 0 || (size_t)w >= sizeof(out) - off) break;
    off += (size_t)w;
    if (m->fd >= 0) close(m->fd);
    p += m->event_len;
  }
  return lean_mk_string(out);
}

/* ---------- audit netlink 探測 ---------- */

/* 綁 NETLINK_AUDIT 並送 AUDIT_GET 查詢，回
 * "OK enabled=<n> pid=<n>" 或 "ERR <errno> <strerror>"。
 * 只讀探測，不改 audit 設定。 */
LEAN_EXPORT lean_obj_res leanux_perf_audit_probe(void) {
  char buf[256];
  int fd = socket(AF_NETLINK, SOCK_RAW | SOCK_CLOEXEC, NETLINK_AUDIT);
  if (fd < 0) {
    snprintf(buf, sizeof(buf), "ERR %d %s", errno, strerror(errno));
    return lean_mk_string(buf);
  }
  struct sockaddr_nl addr;
  memset(&addr, 0, sizeof(addr));
  addr.nl_family = AF_NETLINK;
  if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
    snprintf(buf, sizeof(buf), "ERR %d %s", errno, strerror(errno));
    close(fd);
    return lean_mk_string(buf);
  }
  struct {
    struct nlmsghdr nlh;
  } req;
  memset(&req, 0, sizeof(req));
  req.nlh.nlmsg_len = sizeof(req);
  req.nlh.nlmsg_type = AUDIT_GET;
  req.nlh.nlmsg_flags = NLM_F_REQUEST | NLM_F_ACK;
  req.nlh.nlmsg_seq = 1;
  struct sockaddr_nl kernel;
  memset(&kernel, 0, sizeof(kernel));
  kernel.nl_family = AF_NETLINK;
  if (sendto(fd, &req, sizeof(req), 0, (struct sockaddr *)&kernel,
             sizeof(kernel)) < 0) {
    snprintf(buf, sizeof(buf), "ERR %d %s", errno, strerror(errno));
    close(fd);
    return lean_mk_string(buf);
  }
  struct pollfd pfd = {.fd = fd, .events = POLLIN};
  if (poll(&pfd, 1, 1000) <= 0) {
    close(fd);
    return lean_mk_string("ERR 110 audit reply timeout");
  }
  char raw[4096];
  ssize_t n = recv(fd, raw, sizeof(raw), 0);
  close(fd);
  if (n < (ssize_t)sizeof(struct nlmsghdr)) {
    snprintf(buf, sizeof(buf), "ERR %d %s", errno, strerror(errno));
    return lean_mk_string(buf);
  }
  struct nlmsghdr *nlh = (void *)raw;
  if (nlh->nlmsg_type == NLMSG_ERROR) {
    struct nlmsgerr *e = NLMSG_DATA(nlh);
    int err = e->error < 0 ? -e->error : e->error;
    if (err == 0) return lean_mk_string("OK ack");
    snprintf(buf, sizeof(buf), "ERR %d %s", err, strerror(err));
    return lean_mk_string(buf);
  }
  if (nlh->nlmsg_type == AUDIT_GET &&
      NLMSG_PAYLOAD(nlh, 0) >= sizeof(struct audit_status)) {
    struct audit_status *st = NLMSG_DATA(nlh);
    snprintf(buf, sizeof(buf), "OK enabled=%u pid=%u", st->enabled, st->pid);
    return lean_mk_string(buf);
  }
  snprintf(buf, sizeof(buf), "OK type=%u len=%u", nlh->nlmsg_type,
           nlh->nlmsg_len);
  return lean_mk_string(buf);
}

/* ---------- udev uevent 監聽 ---------- */

/* 綁 NETLINK_KOBJECT_UEVENT group 1，等 timeout_ms 收一則事件，
 * 原始內容的 \0 換成 \n 回傳；逾時回空字串；失敗回 "ERR ..."。
 * 注意：kernel uevent 需 root/CAP_NET_ADMIN 才收得到完整事件，
 * 綁定本身通常允許；無裝置事件時逾時屬正常。 */
LEAN_EXPORT lean_obj_res leanux_perf_uevent_listen(uint32_t timeout_ms) {
  char buf[256];
  int fd = socket(AF_NETLINK, SOCK_DGRAM | SOCK_CLOEXEC,
                  NETLINK_KOBJECT_UEVENT);
  if (fd < 0) {
    snprintf(buf, sizeof(buf), "ERR %d %s", errno, strerror(errno));
    return lean_mk_string(buf);
  }
  struct sockaddr_nl addr;
  memset(&addr, 0, sizeof(addr));
  addr.nl_family = AF_NETLINK;
  addr.nl_groups = 1;
  if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
    snprintf(buf, sizeof(buf), "ERR %d %s", errno, strerror(errno));
    close(fd);
    return lean_mk_string(buf);
  }
  struct pollfd pfd = {.fd = fd, .events = POLLIN};
  int pr = poll(&pfd, 1, (int)timeout_ms);
  if (pr == 0) {
    close(fd);
    return lean_mk_string("");
  }
  if (pr < 0) {
    snprintf(buf, sizeof(buf), "ERR %d %s", errno, strerror(errno));
    close(fd);
    return lean_mk_string(buf);
  }
  static char raw[65536];
  ssize_t n = recv(fd, raw, sizeof(raw) - 1, 0);
  close(fd);
  if (n < 0) {
    snprintf(buf, sizeof(buf), "ERR %d %s", errno, strerror(errno));
    return lean_mk_string(buf);
  }
  for (ssize_t i = 0; i < n; i++)
    if (raw[i] == 0) raw[i] = '\n';
  raw[n] = 0;
  return lean_mk_string(raw);
}

/* ---------- KVM 探測 ---------- */

/* 開 /dev/kvm 並查 API version 與 vcpu mmap size。
 * 回 "OK api=<n> vcpuMmap=<n>"；裝置不存在回 "ERR 2 ..."（ENOENT），
 * 權限不足回 "ERR 13 ..." 等。不建立 VM。 */
LEAN_EXPORT lean_obj_res leanux_perf_kvm_probe(void) {
  char buf[256];
  int fd = open("/dev/kvm", O_RDWR | O_CLOEXEC);
  if (fd < 0) {
    snprintf(buf, sizeof(buf), "ERR %d %s", errno, strerror(errno));
    return lean_mk_string(buf);
  }
  int api = ioctl(fd, KVM_GET_API_VERSION, 0);
  int mmap_sz = ioctl(fd, KVM_GET_VCPU_MMAP_SIZE, 0);
  close(fd);
  if (api < 0) {
    snprintf(buf, sizeof(buf), "ERR %d %s", errno, strerror(errno));
    return lean_mk_string(buf);
  }
  snprintf(buf, sizeof(buf), "OK api=%d vcpuMmap=%d", api, mmap_sz);
  return lean_mk_string(buf);
}
