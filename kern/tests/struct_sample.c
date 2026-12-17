#define _GNU_SOURCE
#include <arpa/inet.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <poll.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <sys/types.h>
#include <sys/uio.h>
#include <sys/un.h>
#include <sys/syscall.h>
#include <time.h>
#include <unistd.h>
int main(void) {
  struct stat st; stat("/etc/hostname", &st);
  struct statx stx; statx(AT_FDCWD, "/etc/hostname", 0, STATX_BASIC_STATS, &stx);
  /* clock_gettime/gettimeofday 走 vDSO 不進 syscall，改 raw syscall */
  struct timespec ts; syscall(SYS_clock_gettime, CLOCK_MONOTONIC, &ts);
  struct timespec req = {0, 1000000}, rem; syscall(SYS_nanosleep, &req, &rem);
  struct timeval tv; syscall(SYS_gettimeofday, &tv, NULL);
  int pfd[2]; pipe(pfd); write(pfd[1], "x", 1);
  struct pollfd pf[1] = {{pfd[0], POLLIN, 0}}; poll(pf, 1, 100);
  char buf[8]; read(pfd[0], buf, 1);
  struct iovec iov[2] = {{"hello ", 6}, {"iovec\n", 6}};
  writev(1, iov, 2);
  int s = socket(AF_INET, SOCK_STREAM, 0);
  int one = 1; setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
  struct sockaddr_in sin; memset(&sin, 0, sizeof sin);
  sin.sin_family = AF_INET; sin.sin_port = htons(18080);
  inet_pton(AF_INET, "127.0.0.1", &sin.sin_addr);
  bind(s, (struct sockaddr *)&sin, sizeof sin);
  struct sockaddr_in bound; socklen_t bl = sizeof bound;
  getsockname(s, (struct sockaddr *)&bound, &bl);
  int s6 = socket(AF_INET6, SOCK_STREAM, 0);
  setsockopt(s6, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
  struct sockaddr_in6 sin6; memset(&sin6, 0, sizeof sin6);
  sin6.sin6_family = AF_INET6; sin6.sin6_port = htons(18081);
  inet_pton(AF_INET6, "::1", &sin6.sin6_addr);
  bind(s6, (struct sockaddr *)&sin6, sizeof sin6);
  int su = socket(AF_UNIX, SOCK_STREAM, 0);
  struct sockaddr_un un; memset(&un, 0, sizeof un);
  un.sun_family = AF_UNIX; strcpy(un.sun_path, "/tmp/leanux-struct-test.sock");
  unlink(un.sun_path);
  bind(su, (struct sockaddr *)&un, sizeof un);
  unlink(un.sun_path);
  int sc = socket(AF_INET, SOCK_STREAM, 0);
  struct sockaddr_in dst; memset(&dst, 0, sizeof dst);
  dst.sin_family = AF_INET; dst.sin_port = htons(9);
  inet_pton(AF_INET, "127.0.0.1", &dst.sin_addr);
  connect(sc, (struct sockaddr *)&dst, sizeof dst); /* ECONNREFUSED 預期 */
  return 0;
}
