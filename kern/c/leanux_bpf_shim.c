/* leanux_bpf_shim.c — eBPF 載入薄層（leanux v1.7）
 *
 * 直接 bpf(2) syscall（不依賴 libbpf）：BPF_MAP_CREATE / MAP_LOOKUP_ELEM /
 * MAP_UPDATE_ELEM / MAP_DELETE_ELEM / MAP_GET_NEXT_KEY / PROG_LOAD /
 * PROG_TEST_RUN。bytecode 組裝在 Lean（Kern.BpfLoad），shim 不解讀指令。
 *
 * 權限現實：載入 eBPF 需 CAP_BPF+CAP_PERFMON（或 CAP_SYS_ADMIN），
 * 且 kernel.unprivileged_bpf_disabled=2 時非特權一律 EPERM；
 * sandbox seccomp 亦可能直接擋 bpf syscall。所有函數失敗回 -errno
 * 或 "ERR <errno> ..." 字串，Lean 端誠實回報，不假裝成功。
 */
#define _GNU_SOURCE
#include <errno.h>
#include <linux/bpf.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/syscall.h>
#include <unistd.h>
#include <lean/lean.h>

static char last_error[512];
static void set_err(const char *what) {
  snprintf(last_error, sizeof(last_error), "%s: %s (errno=%d)",
           what, strerror(errno), errno);
}
static lean_obj_res ok_i64(int64_t v) {
  return lean_io_result_mk_ok(lean_box_uint64((uint64_t)v));
}
static lean_obj_res ok_str(const char *s) {
  return lean_io_result_mk_ok(lean_mk_string(s));
}
static lean_obj_res ok_bytes(const uint8_t *p, size_t n) {
  lean_obj_res a = lean_alloc_sarray(1, n, n);
  if (n) memcpy(lean_sarray_cptr(a), p, n);
  return lean_io_result_mk_ok(a);
}

static int bpf_sys(enum bpf_cmd cmd, union bpf_attr *attr) {
  return (int)syscall(SYS_bpf, cmd, attr, sizeof(*attr));
}

LEAN_EXPORT lean_obj_res leanux_bpf_last_error(lean_obj_arg w) {
  (void)w; return ok_str(last_error);
}

/* BPF_MAP_CREATE：回 fd 或 -errno。name 可空字串。 */
LEAN_EXPORT lean_obj_res leanux_bpf_map_create(uint32_t map_type,
    uint32_t key_size, uint32_t value_size, uint32_t max_entries,
    b_lean_obj_arg name_s, lean_obj_arg w) {
  (void)w;
  union bpf_attr attr;
  memset(&attr, 0, sizeof(attr));
  attr.map_type = map_type;
  attr.key_size = key_size;
  attr.value_size = value_size;
  attr.max_entries = max_entries;
  const char *name = lean_string_cstr(name_s);
  if (name && name[0]) {
    strncpy(attr.map_name, name, sizeof(attr.map_name) - 1);
  }
  int fd = bpf_sys(BPF_MAP_CREATE, &attr);
  if (fd < 0) { set_err("BPF_MAP_CREATE"); return ok_i64(-(int64_t)errno); }
  return ok_i64(fd);
}

/* MAP_LOOKUP_ELEM：成功回 value bytes；失敗回空 ByteArray + last_error。 */
LEAN_EXPORT lean_obj_res leanux_bpf_map_lookup(int64_t fd,
    b_lean_obj_arg key, uint32_t value_size, lean_obj_arg w) {
  (void)w;
  uint8_t *val = malloc(value_size ? value_size : 1);
  if (!val) { errno = ENOMEM; set_err("malloc"); return ok_bytes(NULL, 0); }
  union bpf_attr attr;
  memset(&attr, 0, sizeof(attr));
  attr.map_fd = (uint32_t)fd;
  attr.key = (uint64_t)(uintptr_t)lean_sarray_cptr(key);
  attr.value = (uint64_t)(uintptr_t)val;
  if (bpf_sys(BPF_MAP_LOOKUP_ELEM, &attr) < 0) {
    set_err("BPF_MAP_LOOKUP_ELEM");
    free(val);
    return ok_bytes(NULL, 0);
  }
  lean_obj_res r = ok_bytes(val, value_size);
  free(val);
  return r;
}

/* MAP_UPDATE_ELEM：flags BPF_ANY=0 / NOEXIST=1 / EXIST=2。回 0 或 -errno。 */
LEAN_EXPORT lean_obj_res leanux_bpf_map_update(int64_t fd,
    b_lean_obj_arg key, b_lean_obj_arg value, uint64_t flags,
    lean_obj_arg w) {
  (void)w;
  union bpf_attr attr;
  memset(&attr, 0, sizeof(attr));
  attr.map_fd = (uint32_t)fd;
  attr.key = (uint64_t)(uintptr_t)lean_sarray_cptr(key);
  attr.value = (uint64_t)(uintptr_t)lean_sarray_cptr(value);
  attr.flags = flags;
  if (bpf_sys(BPF_MAP_UPDATE_ELEM, &attr) < 0) {
    set_err("BPF_MAP_UPDATE_ELEM");
    return ok_i64(-(int64_t)errno);
  }
  return ok_i64(0);
}

LEAN_EXPORT lean_obj_res leanux_bpf_map_delete(int64_t fd,
    b_lean_obj_arg key, lean_obj_arg w) {
  (void)w;
  union bpf_attr attr;
  memset(&attr, 0, sizeof(attr));
  attr.map_fd = (uint32_t)fd;
  attr.key = (uint64_t)(uintptr_t)lean_sarray_cptr(key);
  if (bpf_sys(BPF_MAP_DELETE_ELEM, &attr) < 0) {
    set_err("BPF_MAP_DELETE_ELEM");
    return ok_i64(-(int64_t)errno);
  }
  return ok_i64(0);
}

/* MAP_GET_NEXT_KEY：key 空 ByteArray = 從頭。回 next key 或空（結束/錯誤）。 */
LEAN_EXPORT lean_obj_res leanux_bpf_map_next_key(int64_t fd,
    b_lean_obj_arg key, uint32_t key_size, lean_obj_arg w) {
  (void)w;
  uint8_t *next = malloc(key_size ? key_size : 1);
  if (!next) { errno = ENOMEM; set_err("malloc"); return ok_bytes(NULL, 0); }
  union bpf_attr attr;
  memset(&attr, 0, sizeof(attr));
  attr.map_fd = (uint32_t)fd;
  attr.key = lean_sarray_size(key)
      ? (uint64_t)(uintptr_t)lean_sarray_cptr(key) : 0;
  attr.next_key = (uint64_t)(uintptr_t)next;
  if (bpf_sys(BPF_MAP_GET_NEXT_KEY, &attr) < 0) {
    set_err("BPF_MAP_GET_NEXT_KEY");
    free(next);
    return ok_bytes(NULL, 0);
  }
  lean_obj_res r = ok_bytes(next, key_size);
  free(next);
  return r;
}

/* BPF_PROG_LOAD：insns 為 Lean 組裝的 8-byte 指令串。
 * 回 "OK <fd>" 或 "ERR <errno> <strerror>\n<verifier log>"。 */
LEAN_EXPORT lean_obj_res leanux_bpf_prog_load(uint32_t prog_type,
    b_lean_obj_arg insns, b_lean_obj_arg license_s, b_lean_obj_arg name_s,
    lean_obj_arg w) {
  (void)w;
  size_t nbytes = lean_sarray_size(insns);
  static char log_buf[65536];
  log_buf[0] = '\0';
  union bpf_attr attr;
  memset(&attr, 0, sizeof(attr));
  attr.prog_type = prog_type;
  attr.insn_cnt = (uint32_t)(nbytes / 8);
  attr.insns = (uint64_t)(uintptr_t)lean_sarray_cptr(insns);
  attr.license = (uint64_t)(uintptr_t)lean_string_cstr(license_s);
  attr.log_level = 1;
  attr.log_size = sizeof(log_buf);
  attr.log_buf = (uint64_t)(uintptr_t)log_buf;
  const char *name = lean_string_cstr(name_s);
  if (name && name[0]) strncpy(attr.prog_name, name, sizeof(attr.prog_name) - 1);
  int fd = bpf_sys(BPF_PROG_LOAD, &attr);
  char out[70000];
  if (fd < 0) {
    set_err("BPF_PROG_LOAD");
    snprintf(out, sizeof(out), "ERR %d %s\n%s", errno, strerror(errno),
             log_buf);
    return ok_str(out);
  }
  snprintf(out, sizeof(out), "OK %d\n%s", fd, log_buf);
  return ok_str(out);
}

/* BPF_PROG_TEST_RUN：socket_filter/xdp 等可測型別。
 * 回 "OK retval=<n> duration_ns=<n>" 或 "ERR <errno> <strerror>"。 */
LEAN_EXPORT lean_obj_res leanux_bpf_prog_test_run(int64_t fd,
    b_lean_obj_arg data_in, uint32_t repeat, lean_obj_arg w) {
  (void)w;
  size_t in_sz = lean_sarray_size(data_in);
  uint8_t *data_out = malloc(in_sz ? in_sz : 1);
  if (!data_out) { errno = ENOMEM; set_err("malloc"); return ok_str("ERR 12 Out of memory"); }
  union bpf_attr attr;
  memset(&attr, 0, sizeof(attr));
  attr.test.prog_fd = (uint32_t)fd;
  attr.test.repeat = repeat ? repeat : 1;
  attr.test.data_size_in = (uint32_t)in_sz;
  attr.test.data_in = (uint64_t)(uintptr_t)lean_sarray_cptr(data_in);
  attr.test.data_size_out = (uint32_t)in_sz;
  attr.test.data_out = (uint64_t)(uintptr_t)data_out;
  char out[256];
  if (bpf_sys(BPF_PROG_TEST_RUN, &attr) < 0) {
    set_err("BPF_PROG_TEST_RUN");
    snprintf(out, sizeof(out), "ERR %d %s", errno, strerror(errno));
  } else {
    snprintf(out, sizeof(out), "OK retval=%u duration_ns=%u",
             attr.test.retval, attr.test.duration);
  }
  free(data_out);
  return ok_str(out);
}

LEAN_EXPORT lean_obj_res leanux_bpf_close(int64_t fd, lean_obj_arg w) {
  (void)w;
  if (close((int)fd) < 0) { set_err("close"); return ok_i64(-(int64_t)errno); }
  return ok_i64(0);
}

/* 探測：試建最小 array map 後關閉。回 "OK" 或 "ERR <errno> <strerror>"。 */
LEAN_EXPORT lean_obj_res leanux_bpf_probe(lean_obj_arg w) {
  (void)w;
  union bpf_attr attr;
  memset(&attr, 0, sizeof(attr));
  attr.map_type = BPF_MAP_TYPE_ARRAY;
  attr.key_size = 4;
  attr.value_size = 8;
  attr.max_entries = 1;
  int fd = bpf_sys(BPF_MAP_CREATE, &attr);
  char out[256];
  if (fd < 0) {
    snprintf(out, sizeof(out), "ERR %d %s", errno, strerror(errno));
    return ok_str(out);
  }
  close(fd);
  return ok_str("OK");
}
