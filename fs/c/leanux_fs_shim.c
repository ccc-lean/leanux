/* leanux Fs C shim：Linux 檔案系統薄層（inotify/stat/xattr/連結/目錄操作）。
 * Lean 端只看到 Int32/UInt32/String/ByteArray/Bool，不曝露 C 指標。
 * 所有函數對應 Lean IO α，回傳 lean_io_result_mk_ok 包裝。
 * 錯誤訊息存 static last_error，Lean 端 leanux_fs_last_error 取回。
 * inotify 事件以原始 struct inotify_event 位元組回傳，解析在 Lean 端（純函數可測）。
 */
#define _GNU_SOURCE
#include <lean/lean.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/inotify.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/xattr.h>
#include <unistd.h>

static char last_error[512];
static void set_errno_error(const char* what) {
  snprintf(last_error, sizeof(last_error), "%s: %s (errno=%d)", what, strerror(errno), errno);
}
static lean_obj_res ok_i32(int32_t v) { return lean_io_result_mk_ok(lean_box_uint32((uint32_t)v)); }
static lean_obj_res ok_bool(int v) { return lean_io_result_mk_ok(lean_box(v ? 1 : 0)); }
static lean_obj_res ok_str(const char* s) { return lean_io_result_mk_ok(lean_mk_string(s)); }
static lean_obj_res ok_bytes(const uint8_t* p, size_t n) {
  lean_obj_res a = lean_alloc_sarray(1, n, n);
  if (n) memcpy(lean_sarray_cptr(a), p, n);
  return lean_io_result_mk_ok(a);
}

LEAN_EXPORT lean_obj_res leanux_fs_last_error(lean_obj_arg w) {
  (void)w; return ok_str(last_error);
}
LEAN_EXPORT lean_obj_res leanux_fs_close(int32_t fd, lean_obj_arg w) {
  (void)w;
  if (close(fd) != 0) { set_errno_error("close"); return ok_bool(0); }
  return ok_bool(1);
}

/* ---- inotify ---- */
LEAN_EXPORT lean_obj_res leanux_fs_inotify_init(lean_obj_arg w) {
  (void)w;
  int fd = inotify_init1(IN_NONBLOCK | IN_CLOEXEC);
  if (fd < 0) set_errno_error("inotify_init1");
  return ok_i32(fd);
}
LEAN_EXPORT lean_obj_res leanux_fs_inotify_add_watch(int32_t fd, lean_obj_arg path,
                                                     uint32_t mask, lean_obj_arg w) {
  (void)w;
  int wd = inotify_add_watch(fd, lean_string_cstr(path), mask);
  if (wd < 0) set_errno_error("inotify_add_watch");
  return ok_i32(wd);
}
LEAN_EXPORT lean_obj_res leanux_fs_inotify_rm_watch(int32_t fd, int32_t wd, lean_obj_arg w) {
  (void)w;
  if (inotify_rm_watch(fd, wd) != 0) { set_errno_error("inotify_rm_watch"); return ok_bool(0); }
  return ok_bool(1);
}
/* 等事件至多 timeoutMs（-1 無限），回傳原始事件位元組；逾時回空。 */
LEAN_EXPORT lean_obj_res leanux_fs_inotify_read(int32_t fd, int32_t timeoutMs, lean_obj_arg w) {
  (void)w;
  struct pollfd pfd = { .fd = fd, .events = POLLIN, .revents = 0 };
  int r;
  do { r = poll(&pfd, 1, (int)timeoutMs); } while (r < 0 && errno == EINTR);
  if (r < 0) { set_errno_error("poll(inotify)"); return ok_bytes(NULL, 0); }
  if (r == 0) return ok_bytes(NULL, 0);
  uint8_t buf[64 * 1024];
  ssize_t n;
  do { n = read(fd, buf, sizeof(buf)); } while (n < 0 && errno == EINTR);
  if (n < 0) {
    if (errno != EAGAIN) set_errno_error("read(inotify)");
    return ok_bytes(NULL, 0);
  }
  return ok_bytes(buf, (size_t)n);
}

/* ---- stat / chmod ---- */
/* 回傳 "mode size mtimeSec mtimeNsec uid gid nlink ino dev"，失敗空字串。
 * follow=1 用 stat（跟隨 symlink），0 用 lstat。 */
LEAN_EXPORT lean_obj_res leanux_fs_stat(lean_obj_arg path, uint8_t follow, lean_obj_arg w) {
  (void)w;
  struct stat st;
  int r = follow ? stat(lean_string_cstr(path), &st) : lstat(lean_string_cstr(path), &st);
  if (r != 0) { set_errno_error(follow ? "stat" : "lstat"); return ok_str(""); }
  char buf[512];
  snprintf(buf, sizeof(buf), "%u %lld %lld %lld %u %u %llu %llu %llu",
    (unsigned)st.st_mode, (long long)st.st_size,
    (long long)st.st_mtim.tv_sec, (long long)st.st_mtim.tv_nsec,
    (unsigned)st.st_uid, (unsigned)st.st_gid,
    (unsigned long long)st.st_nlink, (unsigned long long)st.st_ino,
    (unsigned long long)st.st_dev);
  return ok_str(buf);
}
LEAN_EXPORT lean_obj_res leanux_fs_chmod(lean_obj_arg path, uint32_t mode, lean_obj_arg w) {
  (void)w;
  if (chmod(lean_string_cstr(path), (mode_t)mode) != 0) { set_errno_error("chmod"); return ok_bool(0); }
  return ok_bool(1);
}

/* ---- xattr（user.* 等）---- */
/* 回傳首 byte 狀態（1=成功）+ 值；失敗只回 [0]，訊息見 last_error。
 * 如此空值與不存在可區分。 */
LEAN_EXPORT lean_obj_res leanux_fs_xattr_get(lean_obj_arg path, lean_obj_arg name, lean_obj_arg w) {
  (void)w;
  const char* p = lean_string_cstr(path);
  const char* n = lean_string_cstr(name);
  ssize_t sz = getxattr(p, n, NULL, 0);
  if (sz < 0) { set_errno_error("getxattr"); uint8_t z = 0; return ok_bytes(&z, 1); }
  uint8_t* buf = (uint8_t*)malloc((size_t)sz + 1);
  buf[0] = 1;
  ssize_t r = getxattr(p, n, buf + 1, (size_t)sz);
  if (r < 0) { set_errno_error("getxattr"); free(buf); uint8_t z = 0; return ok_bytes(&z, 1); }
  lean_obj_res res = ok_bytes(buf, (size_t)r + 1);
  free(buf);
  return res;
}
LEAN_EXPORT lean_obj_res leanux_fs_xattr_set(lean_obj_arg path, lean_obj_arg name,
                                             lean_obj_arg value, int32_t flags, lean_obj_arg w) {
  (void)w;
  if (setxattr(lean_string_cstr(path), lean_string_cstr(name),
               lean_sarray_cptr(value), lean_sarray_size(value), (int)flags) != 0) {
    set_errno_error("setxattr"); return ok_bool(0);
  }
  return ok_bool(1);
}
/* 回傳以 '\n' 分隔的名稱清單；失敗回空字串（無 xattr 亦空，以 last_error 區分：
 * 成功時先清空 last_error）。 */
LEAN_EXPORT lean_obj_res leanux_fs_xattr_list(lean_obj_arg path, lean_obj_arg w) {
  (void)w; last_error[0] = '\0';
  const char* p = lean_string_cstr(path);
  ssize_t sz = listxattr(p, NULL, 0);
  if (sz < 0) { set_errno_error("listxattr"); return ok_str(""); }
  if (sz == 0) return ok_str("");
  char* buf = (char*)malloc((size_t)sz + 1);
  ssize_t r = listxattr(p, buf, (size_t)sz);
  if (r < 0) { set_errno_error("listxattr"); free(buf); return ok_str(""); }
  for (ssize_t i = 0; i < r; i++) if (buf[i] == '\0') buf[i] = '\n';
  buf[r] = '\0';
  lean_obj_res res = ok_str(buf);
  free(buf);
  return res;
}
LEAN_EXPORT lean_obj_res leanux_fs_xattr_remove(lean_obj_arg path, lean_obj_arg name, lean_obj_arg w) {
  (void)w;
  if (removexattr(lean_string_cstr(path), lean_string_cstr(name)) != 0) {
    set_errno_error("removexattr"); return ok_bool(0);
  }
  return ok_bool(1);
}

/* ---- 連結與目錄操作 ---- */
LEAN_EXPORT lean_obj_res leanux_fs_readlink(lean_obj_arg path, lean_obj_arg w) {
  (void)w;
  char buf[4096];
  ssize_t r = readlink(lean_string_cstr(path), buf, sizeof(buf) - 1);
  if (r < 0) { set_errno_error("readlink"); return ok_str(""); }
  buf[r] = '\0';
  return ok_str(buf);
}
LEAN_EXPORT lean_obj_res leanux_fs_symlink(lean_obj_arg target, lean_obj_arg linkpath, lean_obj_arg w) {
  (void)w;
  if (symlink(lean_string_cstr(target), lean_string_cstr(linkpath)) != 0) {
    set_errno_error("symlink"); return ok_bool(0);
  }
  return ok_bool(1);
}
LEAN_EXPORT lean_obj_res leanux_fs_mkdir(lean_obj_arg path, uint32_t mode, lean_obj_arg w) {
  (void)w;
  if (mkdir(lean_string_cstr(path), (mode_t)mode) != 0) { set_errno_error("mkdir"); return ok_bool(0); }
  return ok_bool(1);
}
LEAN_EXPORT lean_obj_res leanux_fs_rmdir(lean_obj_arg path, lean_obj_arg w) {
  (void)w;
  if (rmdir(lean_string_cstr(path)) != 0) { set_errno_error("rmdir"); return ok_bool(0); }
  return ok_bool(1);
}
LEAN_EXPORT lean_obj_res leanux_fs_unlink(lean_obj_arg path, lean_obj_arg w) {
  (void)w;
  if (unlink(lean_string_cstr(path)) != 0) { set_errno_error("unlink"); return ok_bool(0); }
  return ok_bool(1);
}
LEAN_EXPORT lean_obj_res leanux_fs_rename(lean_obj_arg oldpath, lean_obj_arg newpath, lean_obj_arg w) {
  (void)w;
  if (rename(lean_string_cstr(oldpath), lean_string_cstr(newpath)) != 0) {
    set_errno_error("rename"); return ok_bool(0);
  }
  return ok_bool(1);
}
