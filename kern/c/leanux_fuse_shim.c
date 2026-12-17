/* leanux FUSE C shim：libfuse3 high-level API 薄層。
 * 每個 callback 轉呼叫 Kern/Fuse.lean 的 @[export] Lean 函數，
 * 回應協定："ok ..." / "err <errno>"，read/write 資料 hex 編碼。
 * 掛載單執行緒（-s），確保 Lean runtime 安全。
 */
#define FUSE_USE_VERSION 31
#define _GNU_SOURCE
#include <fuse3/fuse.h>
#include <lean/lean.h>
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>

/* Lean @[export] callbacks：(args..., world) -> IO String */
extern lean_object* leanux_fuse_cb_getattr(lean_object*, lean_object*);
extern lean_object* leanux_fuse_cb_readdir(lean_object*, lean_object*);
extern lean_object* leanux_fuse_cb_read(lean_object*, uint64_t, uint64_t, lean_object*);
extern lean_object* leanux_fuse_cb_write(lean_object*, uint64_t, lean_object*, lean_object*);
extern lean_object* leanux_fuse_cb_create(lean_object*, lean_object*);
extern lean_object* leanux_fuse_cb_unlink(lean_object*, lean_object*);
extern lean_object* leanux_fuse_cb_mkdir(lean_object*, lean_object*);
extern lean_object* leanux_fuse_cb_rmdir(lean_object*, lean_object*);
extern lean_object* leanux_fuse_cb_rename(lean_object*, lean_object*, lean_object*);
extern lean_object* leanux_fuse_cb_truncate(lean_object*, uint64_t, lean_object*);

/* 取出 IO String 結果並複製（呼叫端 free）。 */
static char* take_string(lean_object* res) {
  if (!lean_io_result_is_ok(res)) { lean_dec_ref(res); return strdup("err 5"); }
  const char* s = lean_string_cstr(lean_io_result_get_value(res));
  char* copy = strdup(s ? s : "err 5");
  lean_dec_ref(res);
  return copy;
}
static char* cb1(lean_object* (*fn)(lean_object*, lean_object*), const char* path) {
  return take_string(fn(lean_mk_string(path), lean_io_mk_world()));
}
/* 自行解析整數，避免 glibc __isoc23_strtol 重導向（leanc sysroot 較舊）。 */
static long parse_long(const char* s) {
  long v = 0; int neg = 0;
  while (*s == ' ') s++;
  if (*s == '-') { neg = 1; s++; }
  while (*s >= '0' && *s <= '9') v = v * 10 + (*s++ - '0');
  return neg ? -v : v;
}
/* 解析 "err N"；非 err 回 0。 */
static int parse_err(const char* r) {
  if (strncmp(r, "err ", 4) == 0) return -(int)parse_long(r + 4);
  return 0;
}

static int op_getattr(const char* path, struct stat* st, struct fuse_file_info* fi) {
  (void)fi;
  char* r = cb1(leanux_fuse_cb_getattr, path);
  int e = parse_err(r);
  if (e) { free(r); return e; }
  memset(st, 0, sizeof(*st));
  if (strncmp(r, "ok dir", 6) == 0) {
    st->st_mode = S_IFDIR | 0755; st->st_nlink = 2;
  } else {
    st->st_mode = S_IFREG | 0644; st->st_nlink = 1;
    st->st_size = parse_long(r + 8); /* "ok file N" */
  }
  free(r);
  return 0;
}

static int op_readdir(const char* path, void* buf, fuse_fill_dir_t filler,
                      off_t off, struct fuse_file_info* fi,
                      enum fuse_readdir_flags flags) {
  (void)off; (void)fi; (void)flags;
  char* r = cb1(leanux_fuse_cb_readdir, path);
  int e = parse_err(r);
  if (e) { free(r); return e; }
  filler(buf, ".", NULL, 0, 0);
  filler(buf, "..", NULL, 0, 0);
  char* save = NULL;
  char* line = strtok_r(r, "\n", &save); /* "ok" */
  while ((line = strtok_r(NULL, "\n", &save)) != NULL)
    if (*line) filler(buf, line, NULL, 0, 0);
  free(r);
  return 0;
}

static int op_open(const char* path, struct fuse_file_info* fi) {
  (void)fi;
  char* r = cb1(leanux_fuse_cb_getattr, path);
  int e = parse_err(r);
  free(r);
  return e;
}

static int hexval(char c) {
  if (c >= '0' && c <= '9') return c - '0';
  if (c >= 'a' && c <= 'f') return c - 'a' + 10;
  return 0;
}

static int op_read(const char* path, char* buf, size_t size, off_t off,
                   struct fuse_file_info* fi) {
  (void)fi;
  char* r = take_string(leanux_fuse_cb_read(
      lean_mk_string(path), (uint64_t)off, (uint64_t)size, lean_io_mk_world()));
  int e = parse_err(r);
  if (e) { free(r); return e; }
  const char* hex = r + 3; /* "ok:" */
  size_t n = strlen(hex) / 2;
  if (n > size) n = size;
  for (size_t i = 0; i < n; i++)
    buf[i] = (char)(hexval(hex[2*i]) * 16 + hexval(hex[2*i+1]));
  free(r);
  return (int)n;
}

static int op_write(const char* path, const char* buf, size_t size, off_t off,
                    struct fuse_file_info* fi) {
  (void)fi;
  static const char* digits = "0123456789abcdef";
  char* hex = malloc(size * 2 + 1);
  for (size_t i = 0; i < size; i++) {
    hex[2*i] = digits[((unsigned char)buf[i]) >> 4];
    hex[2*i+1] = digits[((unsigned char)buf[i]) & 15];
  }
  hex[size * 2] = 0;
  char* r = take_string(leanux_fuse_cb_write(
      lean_mk_string(path), (uint64_t)off, lean_mk_string(hex), lean_io_mk_world()));
  free(hex);
  int e = parse_err(r);
  int n = e ? e : (int)parse_long(r + 3); /* "ok N" */
  free(r);
  return n;
}

static int simple(lean_object* (*fn)(lean_object*, lean_object*), const char* path) {
  char* r = cb1(fn, path);
  int e = parse_err(r);
  free(r);
  return e;
}
static int op_create(const char* path, mode_t mode, struct fuse_file_info* fi) {
  (void)mode; (void)fi; return simple(leanux_fuse_cb_create, path);
}
static int op_unlink(const char* path) { return simple(leanux_fuse_cb_unlink, path); }
static int op_mkdir(const char* path, mode_t mode) {
  (void)mode; return simple(leanux_fuse_cb_mkdir, path);
}
static int op_rmdir(const char* path) { return simple(leanux_fuse_cb_rmdir, path); }
static int op_rename(const char* src, const char* dst, unsigned int flags) {
  (void)flags;
  char* r = take_string(leanux_fuse_cb_rename(
      lean_mk_string(src), lean_mk_string(dst), lean_io_mk_world()));
  int e = parse_err(r);
  free(r);
  return e;
}
static int op_truncate(const char* path, off_t size, struct fuse_file_info* fi) {
  (void)fi;
  char* r = take_string(leanux_fuse_cb_truncate(
      lean_mk_string(path), (uint64_t)size, lean_io_mk_world()));
  int e = parse_err(r);
  free(r);
  return e;
}

static const struct fuse_operations leanux_fuse_ops = {
  .getattr = op_getattr,
  .readdir = op_readdir,
  .open = op_open,
  .read = op_read,
  .write = op_write,
  .create = op_create,
  .unlink = op_unlink,
  .mkdir = op_mkdir,
  .rmdir = op_rmdir,
  .rename = op_rename,
  .truncate = op_truncate,
};

/* Lean @[extern]：掛載（阻塞至卸載），回 fuse_main 結果碼。 */
LEAN_EXPORT lean_obj_res leanux_fuse_mount(lean_obj_arg mp_obj, lean_obj_arg w) {
  (void)w;
  const char* mp = lean_string_cstr(mp_obj);
  char* argv[] = { (char*)"leanux-fuse", (char*)mp, (char*)"-f", (char*)"-s", NULL };
  int rc = fuse_main(4, argv, &leanux_fuse_ops, NULL);
  lean_dec_ref(mp_obj);
  return lean_io_result_mk_ok(lean_box_uint32((uint32_t)rc));
}
