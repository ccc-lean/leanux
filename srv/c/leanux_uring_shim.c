/* leanux Srv.Uring C shim：io_uring 直接 syscall（不依賴 liburing）。
 * 只用核心標頭 linux/io_uring.h 的結構定義，setup/enter/register 走 syscall(2)。
 * C 側封裝 ring 狀態與 pending buffer，Lean 只看 UInt64 handle。
 * 錯誤存 static last_error（leanux_uring_last_error 取回，含 errno）。
 *
 * Buffer 生命週期：submitRead 在 C 側 malloc 緩衝、submitWrite 複製資料，
 * 完成（waitCqe 收割）時釋放，read 資料隨 CQE 以 ByteArray 回 Lean。
 * CQE 打包格式：userData u64 LE | res i32 LE | flags u32 LE | data...
 * 空 ByteArray = timeout（無完成事件）。
 */
#define _GNU_SOURCE
#include <lean/lean.h>
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <linux/io_uring.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/syscall.h>
#include <sys/types.h>
#include <time.h>
#include <unistd.h>

#ifndef __NR_io_uring_setup
# define __NR_io_uring_setup 425
# define __NR_io_uring_enter 426
# define __NR_io_uring_register 427
#endif

static char last_error[512];
static void set_errno_error(const char* what) {
  snprintf(last_error, sizeof(last_error), "%s: %s (errno=%d)", what, strerror(errno), errno);
}
static lean_obj_res ok_i32(int32_t v) { return lean_io_result_mk_ok(lean_box_uint32((uint32_t)v)); }
static lean_obj_res ok_i64(int64_t v) { return lean_io_result_mk_ok(lean_box_uint64((uint64_t)v)); }
static lean_obj_res ok_u64(uint64_t v) { return lean_io_result_mk_ok(lean_box_uint64(v)); }
static lean_obj_res ok_bool(int v) { return lean_io_result_mk_ok(lean_box(v ? 1 : 0)); }
static lean_obj_res ok_str(const char* s) { return lean_io_result_mk_ok(lean_mk_string(s)); }
static lean_obj_res ok_bytes(const uint8_t* p, size_t n) {
  lean_obj_res a = lean_alloc_sarray(1, n, n);
  if (n) memcpy(lean_sarray_cptr(a), p, n);
  return lean_io_result_mk_ok(a);
}

LEAN_EXPORT lean_obj_res leanux_uring_last_error(lean_obj_arg w) {
  (void)w; return ok_str(last_error);
}

/* ---- ring 狀態 ---- */
typedef struct Pending {
  uint64_t user_data;
  uint8_t* buf;      /* read 緩衝 / write 複製資料；NULL = 無 */
  uint32_t buf_len;
  int is_read;       /* 完成時把 buf[0..res) 回給 Lean */
  struct Pending* next;
} Pending;

typedef struct {
  int fd;
  uint32_t sq_entries, cq_entries;
  /* SQ ring */
  uint32_t *sq_head, *sq_tail, *sq_mask, *sq_array;
  struct io_uring_sqe* sqes;
  void* sq_ring_ptr; size_t sq_ring_sz;
  void* sqes_ptr; size_t sqes_sz;
  uint32_t sq_tail_local;  /* 尚未 enter 的 tail */
  uint32_t to_submit;      /* 已填 SQE、尚未 enter 的數量 */
  /* CQ ring */
  uint32_t *cq_head, *cq_tail, *cq_mask;
  struct io_uring_cqe* cqes;
  void* cq_ring_ptr; size_t cq_ring_sz;
  int cq_mmap_separate;
  /* fixed buffers */
  uint8_t* fixed_buf;
  uint32_t fixed_count, fixed_size;
  Pending* pending;
  /* v1.2 擴充 */
  uint32_t features;               /* io_uring_params.features */
  struct io_uring_sqe* last_sqe;   /* 最近填的 SQE（linkLast 用） */
  struct PbufGroup* pbufs;         /* provided buffer rings */
} Ring;

/* provided buffer ring（IORING_REGISTER_PBUF_RING，kernel >= 5.19） */
typedef struct PbufGroup {
  uint16_t bgid;
  uint32_t count;                  /* 2 的冪 */
  uint32_t buf_size;
  uint8_t* bufs;                   /* count * buf_size */
  struct io_uring_buf_ring* ring;  /* mmap 區 */
  size_t ring_sz;
  struct PbufGroup* next;
} PbufGroup;

static int uring_setup(uint32_t entries, struct io_uring_params* p) {
  return (int)syscall(__NR_io_uring_setup, entries, p);
}
static int uring_enter(int fd, uint32_t to_submit, uint32_t min_complete,
                       uint32_t flags, void* arg, size_t argsz) {
  return (int)syscall(__NR_io_uring_enter, fd, to_submit, min_complete, flags, arg, argsz);
}
static int uring_register(int fd, uint32_t op, void* arg, uint32_t nr) {
  return (int)syscall(__NR_io_uring_register, fd, op, arg, nr);
}

/* create(entries, sqpoll) -> handle（0 = 失敗，last_error 有 errno） */
LEAN_EXPORT lean_obj_res leanux_uring_create(uint32_t entries, uint8_t sqpoll, lean_obj_arg w) {
  (void)w; last_error[0] = '\0';
  struct io_uring_params p;
  memset(&p, 0, sizeof(p));
  if (sqpoll) p.flags |= IORING_SETUP_SQPOLL;
  int fd = uring_setup(entries, &p);
  if (fd < 0) { set_errno_error("io_uring_setup"); return ok_u64(0); }

  Ring* r = (Ring*)calloc(1, sizeof(Ring));
  if (!r) { set_errno_error("calloc"); close(fd); return ok_u64(0); }
  r->fd = fd;
  r->features = p.features;
  r->sq_entries = p.sq_entries;
  r->cq_entries = p.cq_entries;

  r->sq_ring_sz = p.sq_off.array + p.sq_entries * sizeof(uint32_t);
  r->cq_ring_sz = p.cq_off.cqes + p.cq_entries * sizeof(struct io_uring_cqe);
  if (p.features & IORING_FEAT_SINGLE_MMAP) {
    if (r->cq_ring_sz > r->sq_ring_sz) r->sq_ring_sz = r->cq_ring_sz;
    r->cq_ring_sz = r->sq_ring_sz;
  }
  r->sq_ring_ptr = mmap(NULL, r->sq_ring_sz, PROT_READ | PROT_WRITE,
                        MAP_SHARED | MAP_POPULATE, fd, IORING_OFF_SQ_RING);
  if (r->sq_ring_ptr == MAP_FAILED) { set_errno_error("mmap SQ ring"); goto fail; }
  if (p.features & IORING_FEAT_SINGLE_MMAP) {
    r->cq_ring_ptr = r->sq_ring_ptr;
    r->cq_mmap_separate = 0;
  } else {
    r->cq_ring_ptr = mmap(NULL, r->cq_ring_sz, PROT_READ | PROT_WRITE,
                          MAP_SHARED | MAP_POPULATE, fd, IORING_OFF_CQ_RING);
    if (r->cq_ring_ptr == MAP_FAILED) { set_errno_error("mmap CQ ring"); goto fail; }
    r->cq_mmap_separate = 1;
  }
  r->sqes_sz = p.sq_entries * sizeof(struct io_uring_sqe);
  r->sqes_ptr = mmap(NULL, r->sqes_sz, PROT_READ | PROT_WRITE,
                     MAP_SHARED | MAP_POPULATE, fd, IORING_OFF_SQES);
  if (r->sqes_ptr == MAP_FAILED) { set_errno_error("mmap SQEs"); goto fail; }

  char* sq = (char*)r->sq_ring_ptr;
  r->sq_head = (uint32_t*)(sq + p.sq_off.head);
  r->sq_tail = (uint32_t*)(sq + p.sq_off.tail);
  r->sq_mask = (uint32_t*)(sq + p.sq_off.ring_mask);
  r->sq_array = (uint32_t*)(sq + p.sq_off.array);
  r->sqes = (struct io_uring_sqe*)r->sqes_ptr;
  char* cq = (char*)r->cq_ring_ptr;
  r->cq_head = (uint32_t*)(cq + p.cq_off.head);
  r->cq_tail = (uint32_t*)(cq + p.cq_off.tail);
  r->cq_mask = (uint32_t*)(cq + p.cq_off.ring_mask);
  r->cqes = (struct io_uring_cqe*)(cq + p.cq_off.cqes);
  r->sq_tail_local = __atomic_load_n(r->sq_tail, __ATOMIC_ACQUIRE);
  return ok_u64((uint64_t)(uintptr_t)r);
fail:
  if (r->sqes_ptr && r->sqes_ptr != MAP_FAILED) munmap(r->sqes_ptr, r->sqes_sz);
  if (r->cq_mmap_separate && r->cq_ring_ptr && r->cq_ring_ptr != MAP_FAILED)
    munmap(r->cq_ring_ptr, r->cq_ring_sz);
  if (r->sq_ring_ptr && r->sq_ring_ptr != MAP_FAILED) munmap(r->sq_ring_ptr, r->sq_ring_sz);
  close(fd); free(r);
  return ok_u64(0);
}

LEAN_EXPORT lean_obj_res leanux_uring_close(uint64_t handle, lean_obj_arg w) {
  (void)w;
  Ring* r = (Ring*)(uintptr_t)handle;
  if (!r) return ok_bool(0);
  Pending* pd = r->pending;
  while (pd) { Pending* nx = pd->next; free(pd->buf); free(pd); pd = nx; }
  PbufGroup* pg = r->pbufs;
  while (pg) {
    PbufGroup* nx = pg->next;
    struct io_uring_buf_reg reg; memset(&reg, 0, sizeof(reg));
    reg.bgid = pg->bgid;
    uring_register(r->fd, IORING_UNREGISTER_PBUF_RING, &reg, 1);
    munmap(pg->ring, pg->ring_sz);
    free(pg->bufs); free(pg); pg = nx;
  }
  if (r->fixed_buf) {
    uring_register(r->fd, IORING_UNREGISTER_BUFFERS, NULL, 0);
    free(r->fixed_buf);
  }
  munmap(r->sqes_ptr, r->sqes_sz);
  if (r->cq_mmap_separate) munmap(r->cq_ring_ptr, r->cq_ring_sz);
  munmap(r->sq_ring_ptr, r->sq_ring_sz);
  close(r->fd);
  free(r);
  return ok_bool(1);
}

/* 取一個 SQE 槽位；滿了回 NULL（需先 flush） */
static struct io_uring_sqe* get_sqe(Ring* r) {
  uint32_t head = __atomic_load_n(r->sq_head, __ATOMIC_ACQUIRE);
  if (r->sq_tail_local - head >= r->sq_entries) {
    snprintf(last_error, sizeof(last_error), "SQ full (%u entries), flush first", r->sq_entries);
    return NULL;
  }
  uint32_t idx = r->sq_tail_local & *r->sq_mask;
  struct io_uring_sqe* sqe = &r->sqes[idx];
  memset(sqe, 0, sizeof(*sqe));
  r->last_sqe = sqe;
  r->sq_array[idx] = idx;
  r->sq_tail_local++;
  r->to_submit++;
  return sqe;
}

static int add_pending(Ring* r, uint64_t user_data, uint8_t* buf, uint32_t len, int is_read) {
  Pending* pd = (Pending*)malloc(sizeof(Pending));
  if (!pd) return 0;
  pd->user_data = user_data; pd->buf = buf; pd->buf_len = len;
  pd->is_read = is_read; pd->next = r->pending; r->pending = pd;
  return 1;
}
static Pending* take_pending(Ring* r, uint64_t user_data) {
  Pending** pp = &r->pending;
  while (*pp) {
    if ((*pp)->user_data == user_data) {
      Pending* pd = *pp; *pp = pd->next; return pd;
    }
    pp = &(*pp)->next;
  }
  return NULL;
}

/* 以下 submit* 只填 SQE 不 enter；回 Bool。批次後呼叫 flush。 */
LEAN_EXPORT lean_obj_res leanux_uring_submit_nop(uint64_t handle, uint64_t user_data, lean_obj_arg w) {
  (void)w; Ring* r = (Ring*)(uintptr_t)handle;
  struct io_uring_sqe* sqe = get_sqe(r);
  if (!sqe) return ok_bool(0);
  sqe->opcode = IORING_OP_NOP;
  sqe->user_data = user_data;
  return ok_bool(1);
}

LEAN_EXPORT lean_obj_res leanux_uring_submit_accept(uint64_t handle, int32_t fd,
                                                    uint64_t user_data, lean_obj_arg w) {
  (void)w; Ring* r = (Ring*)(uintptr_t)handle;
  struct io_uring_sqe* sqe = get_sqe(r);
  if (!sqe) return ok_bool(0);
  sqe->opcode = IORING_OP_ACCEPT;
  sqe->fd = fd;
  sqe->user_data = user_data;
  /* addr/addrlen 留 0：不需要 peer 位址；flags 0（blocking fd 亦可，async 完成） */
  return ok_bool(1);
}

LEAN_EXPORT lean_obj_res leanux_uring_submit_read(uint64_t handle, int32_t fd, uint32_t len,
                                                  int64_t offset, uint64_t user_data, lean_obj_arg w) {
  (void)w; Ring* r = (Ring*)(uintptr_t)handle;
  uint8_t* buf = (uint8_t*)malloc(len ? len : 1);
  if (!buf) { set_errno_error("malloc read buf"); return ok_bool(0); }
  struct io_uring_sqe* sqe = get_sqe(r);
  if (!sqe) { free(buf); return ok_bool(0); }
  sqe->opcode = IORING_OP_READ;
  sqe->fd = fd;
  sqe->addr = (uint64_t)(uintptr_t)buf;
  sqe->len = len;
  sqe->off = (uint64_t)offset; /* -1 = 目前位置（socket 必須 -1） */
  sqe->user_data = user_data;
  if (!add_pending(r, user_data, buf, len, 1)) { free(buf); return ok_bool(0); }
  return ok_bool(1);
}

LEAN_EXPORT lean_obj_res leanux_uring_submit_write(uint64_t handle, int32_t fd,
                                                   lean_obj_arg data, int64_t offset,
                                                   uint64_t user_data, lean_obj_arg w) {
  (void)w; Ring* r = (Ring*)(uintptr_t)handle;
  size_t n = lean_sarray_size(data);
  uint8_t* buf = (uint8_t*)malloc(n ? n : 1);
  if (!buf) { set_errno_error("malloc write buf"); return ok_bool(0); }
  if (n) memcpy(buf, lean_sarray_cptr(data), n);
  struct io_uring_sqe* sqe = get_sqe(r);
  if (!sqe) { free(buf); return ok_bool(0); }
  sqe->opcode = IORING_OP_WRITE;
  sqe->fd = fd;
  sqe->addr = (uint64_t)(uintptr_t)buf;
  sqe->len = (uint32_t)n;
  sqe->off = (uint64_t)offset;
  sqe->user_data = user_data;
  if (!add_pending(r, user_data, buf, (uint32_t)n, 0)) { free(buf); return ok_bool(0); }
  return ok_bool(1);
}

/* fixed buffers：註冊 count 個 size bytes 緩衝（IORING_REGISTER_BUFFERS） */
LEAN_EXPORT lean_obj_res leanux_uring_register_buffers(uint64_t handle, uint32_t count,
                                                       uint32_t size, lean_obj_arg w) {
  (void)w; last_error[0] = '\0'; Ring* r = (Ring*)(uintptr_t)handle;
  if (r->fixed_buf) {
    snprintf(last_error, sizeof(last_error), "fixed buffers already registered");
    return ok_bool(0);
  }
  uint8_t* buf = (uint8_t*)calloc((size_t)count, size);
  if (!buf) { set_errno_error("calloc fixed buffers"); return ok_bool(0); }
  struct iovec* iovs = (struct iovec*)calloc(count, sizeof(struct iovec));
  for (uint32_t i = 0; i < count; i++) {
    iovs[i].iov_base = buf + (size_t)i * size;
    iovs[i].iov_len = size;
  }
  int rc = uring_register(r->fd, IORING_REGISTER_BUFFERS, iovs, count);
  free(iovs);
  if (rc < 0) { set_errno_error("io_uring_register BUFFERS"); free(buf); return ok_bool(0); }
  r->fixed_buf = buf; r->fixed_count = count; r->fixed_size = size;
  return ok_bool(1);
}

LEAN_EXPORT lean_obj_res leanux_uring_submit_read_fixed(uint64_t handle, int32_t fd,
                                                        uint32_t buf_idx, uint32_t len,
                                                        int64_t offset, uint64_t user_data,
                                                        lean_obj_arg w) {
  (void)w; Ring* r = (Ring*)(uintptr_t)handle;
  if (!r->fixed_buf || buf_idx >= r->fixed_count || len > r->fixed_size) {
    snprintf(last_error, sizeof(last_error), "read_fixed: bad buf_idx/len or not registered");
    return ok_bool(0);
  }
  struct io_uring_sqe* sqe = get_sqe(r);
  if (!sqe) return ok_bool(0);
  sqe->opcode = IORING_OP_READ_FIXED;
  sqe->fd = fd;
  sqe->addr = (uint64_t)(uintptr_t)(r->fixed_buf + (size_t)buf_idx * r->fixed_size);
  sqe->len = len;
  sqe->off = (uint64_t)offset;
  sqe->buf_index = (uint16_t)buf_idx;
  sqe->user_data = user_data;
  return ok_bool(1);
}

LEAN_EXPORT lean_obj_res leanux_uring_submit_write_fixed(uint64_t handle, int32_t fd,
                                                         uint32_t buf_idx, uint32_t len,
                                                         int64_t offset, uint64_t user_data,
                                                         lean_obj_arg w) {
  (void)w; Ring* r = (Ring*)(uintptr_t)handle;
  if (!r->fixed_buf || buf_idx >= r->fixed_count || len > r->fixed_size) {
    snprintf(last_error, sizeof(last_error), "write_fixed: bad buf_idx/len or not registered");
    return ok_bool(0);
  }
  struct io_uring_sqe* sqe = get_sqe(r);
  if (!sqe) return ok_bool(0);
  sqe->opcode = IORING_OP_WRITE_FIXED;
  sqe->fd = fd;
  sqe->addr = (uint64_t)(uintptr_t)(r->fixed_buf + (size_t)buf_idx * r->fixed_size);
  sqe->len = len;
  sqe->off = (uint64_t)offset;
  sqe->buf_index = (uint16_t)buf_idx;
  sqe->user_data = user_data;
  return ok_bool(1);
}

/* fixed buffer 內容存取（write 前填、read 後取） */
LEAN_EXPORT lean_obj_res leanux_uring_fixed_put(uint64_t handle, uint32_t buf_idx,
                                                lean_obj_arg data, lean_obj_arg w) {
  (void)w; Ring* r = (Ring*)(uintptr_t)handle;
  size_t n = lean_sarray_size(data);
  if (!r->fixed_buf || buf_idx >= r->fixed_count || n > r->fixed_size) return ok_bool(0);
  memcpy(r->fixed_buf + (size_t)buf_idx * r->fixed_size, lean_sarray_cptr(data), n);
  return ok_bool(1);
}
LEAN_EXPORT lean_obj_res leanux_uring_fixed_get(uint64_t handle, uint32_t buf_idx,
                                                uint32_t len, lean_obj_arg w) {
  (void)w; Ring* r = (Ring*)(uintptr_t)handle;
  if (!r->fixed_buf || buf_idx >= r->fixed_count || len > r->fixed_size)
    return ok_bytes(NULL, 0);
  return ok_bytes(r->fixed_buf + (size_t)buf_idx * r->fixed_size, len);
}

/* flush：把已填 SQE 一次 enter 提交；回提交數（-1 失敗） */
LEAN_EXPORT lean_obj_res leanux_uring_flush(uint64_t handle, lean_obj_arg w) {
  (void)w; last_error[0] = '\0'; Ring* r = (Ring*)(uintptr_t)handle;
  if (r->to_submit == 0) return ok_i32(0);
  __atomic_store_n(r->sq_tail, r->sq_tail_local, __ATOMIC_RELEASE);
  int rc;
  do { rc = uring_enter(r->fd, r->to_submit, 0, 0, NULL, 0); }
  while (rc < 0 && errno == EINTR);
  if (rc < 0) { set_errno_error("io_uring_enter submit"); return ok_i32(-1); }
  r->to_submit -= (uint32_t)rc;
  return ok_i32(rc);
}

/* wait_cqe(timeout_ms)：先 flush 待提交，再等一個 CQE。
 * timeout_ms < 0 無限等；=0 只收割現有；>0 用 EXT_ARG timespec。
 * 回打包 ByteArray（見檔頭）；空 = timeout；res<0 即 -errno。 */
LEAN_EXPORT lean_obj_res leanux_uring_wait_cqe(uint64_t handle, int32_t timeout_ms, lean_obj_arg w) {
  (void)w; last_error[0] = '\0'; Ring* r = (Ring*)(uintptr_t)handle;
  if (r->to_submit > 0) {
    __atomic_store_n(r->sq_tail, r->sq_tail_local, __ATOMIC_RELEASE);
  }
  for (;;) {
    uint32_t head = __atomic_load_n(r->cq_head, __ATOMIC_ACQUIRE);
    uint32_t tail = __atomic_load_n(r->cq_tail, __ATOMIC_ACQUIRE);
    if (head != tail) {
      struct io_uring_cqe* cqe = &r->cqes[head & *r->cq_mask];
      uint64_t user_data = cqe->user_data;
      int32_t res = cqe->res;
      uint32_t flags = cqe->flags;
      __atomic_store_n(r->cq_head, head + 1, __ATOMIC_RELEASE);
      Pending* pd = take_pending(r, user_data);
      size_t data_len = 0;
      if (pd && pd->is_read && res > 0)
        data_len = (size_t)res <= pd->buf_len ? (size_t)res : pd->buf_len;
      lean_obj_res a = lean_alloc_sarray(1, 16 + data_len, 16 + data_len);
      uint8_t* out = lean_sarray_cptr(a);
      memcpy(out, &user_data, 8);
      memcpy(out + 8, &res, 4);
      memcpy(out + 12, &flags, 4);
      if (data_len) memcpy(out + 16, pd->buf, data_len);
      if (pd) { free(pd->buf); free(pd); }
      return lean_io_result_mk_ok(a);
    }
    if (timeout_ms == 0) {
      if (r->to_submit > 0) { /* 仍要把 SQE 送進核心 */
        int rc = uring_enter(r->fd, r->to_submit, 0, 0, NULL, 0);
        if (rc > 0) r->to_submit -= (uint32_t)rc;
        continue;
      }
      return ok_bytes(NULL, 0);
    }
    int rc;
    if (timeout_ms < 0) {
      rc = uring_enter(r->fd, r->to_submit, 1, IORING_ENTER_GETEVENTS, NULL, 0);
    } else {
      struct __kernel_timespec ts;
      ts.tv_sec = timeout_ms / 1000;
      ts.tv_nsec = (long)(timeout_ms % 1000) * 1000000L;
      struct io_uring_getevents_arg arg;
      memset(&arg, 0, sizeof(arg));
      arg.ts = (uint64_t)(uintptr_t)&ts;
      rc = uring_enter(r->fd, r->to_submit, 1,
                       IORING_ENTER_GETEVENTS | IORING_ENTER_EXT_ARG,
                       &arg, sizeof(arg));
    }
    if (rc > 0) r->to_submit -= (uint32_t)rc;
    if (rc < 0) {
      if (errno == EINTR) continue;
      if (errno == ETIME) return ok_bytes(NULL, 0); /* EXT_ARG timeout */
      set_errno_error("io_uring_enter wait");
      return ok_bytes(NULL, 0);
    }
    /* rc>=0 但 CQ 仍空且有 timeout：視為 timeout 回空，避免忙等 */
    if (timeout_ms > 0) {
      uint32_t head2 = __atomic_load_n(r->cq_head, __ATOMIC_ACQUIRE);
      uint32_t tail2 = __atomic_load_n(r->cq_tail, __ATOMIC_ACQUIRE);
      if (head2 == tail2) return ok_bytes(NULL, 0);
    }
  }
}

/* ---- fd 輔助（server/test 用，避免依賴 Net/Sys 模組） ---- */
LEAN_EXPORT lean_obj_res leanux_uring_open_file(lean_obj_arg path, uint8_t write_mode, lean_obj_arg w) {
  (void)w; last_error[0] = '\0';
  const char* p = lean_string_cstr(path);
  int fd = write_mode ? open(p, O_WRONLY | O_CREAT | O_TRUNC, 0644)
                      : open(p, O_RDONLY);
  if (fd < 0) set_errno_error("open");
  return ok_i32(fd);
}

LEAN_EXPORT lean_obj_res leanux_uring_close_fd(int32_t fd, lean_obj_arg w) {
  (void)w; return ok_bool(close(fd) == 0);
}

/* tcp_listen(port)：綁 127.0.0.1，SO_REUSEADDR+TCP_NODELAY。
 * 回 packed Int64：fd<<32 | actual_port；-1 失敗。 */
LEAN_EXPORT lean_obj_res leanux_uring_tcp_listen(uint32_t port, lean_obj_arg w) {
  (void)w; last_error[0] = '\0';
  int fd = socket(AF_INET, SOCK_STREAM, 0);
  if (fd < 0) { set_errno_error("socket"); return ok_i64(-1); }
  int one = 1;
  setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
  struct sockaddr_in a; memset(&a, 0, sizeof(a));
  a.sin_family = AF_INET;
  a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
  a.sin_port = htons((uint16_t)port);
  if (bind(fd, (struct sockaddr*)&a, sizeof(a)) < 0 || listen(fd, 128) < 0) {
    set_errno_error("bind/listen"); close(fd); return ok_i64(-1);
  }
  socklen_t alen = sizeof(a);
  getsockname(fd, (struct sockaddr*)&a, &alen);
  return ok_i64(((int64_t)fd << 32) | ntohs(a.sin_port));
}

LEAN_EXPORT lean_obj_res leanux_uring_tcp_connect(uint32_t port, lean_obj_arg w) {
  (void)w; last_error[0] = '\0';
  int fd = socket(AF_INET, SOCK_STREAM, 0);
  if (fd < 0) { set_errno_error("socket"); return ok_i32(-1); }
  int one = 1;
  setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
  struct sockaddr_in a; memset(&a, 0, sizeof(a));
  a.sin_family = AF_INET;
  a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
  a.sin_port = htons((uint16_t)port);
  if (connect(fd, (struct sockaddr*)&a, sizeof(a)) < 0) {
    set_errno_error("connect"); close(fd); return ok_i32(-1);
  }
  return ok_i32(fd);
}

LEAN_EXPORT lean_obj_res leanux_uring_send_fd(int32_t fd, lean_obj_arg data, lean_obj_arg w) {
  (void)w; last_error[0] = '\0';
  ssize_t n = send(fd, lean_sarray_cptr(data), lean_sarray_size(data), MSG_NOSIGNAL);
  if (n < 0) set_errno_error("send");
  return ok_i64(n);
}

LEAN_EXPORT lean_obj_res leanux_uring_recv_fd(int32_t fd, uint32_t len, lean_obj_arg w) {
  (void)w; last_error[0] = '\0';
  uint8_t* buf = (uint8_t*)malloc(len ? len : 1);
  ssize_t n = recv(fd, buf, len, 0);
  if (n < 0) { set_errno_error("recv"); free(buf); return ok_bytes(NULL, 0); }
  lean_obj_res r = ok_bytes(buf, (size_t)n);
  free(buf);
  return r;
}

/* ================= v1.2 擴充 =================
 * multishot accept、provided buffer ring、linked SQE、cancel/close op。
 * 核心版本需求：multishot accept / pbuf ring >= 5.19；
 * multishot recv >= 6.0。舊核心 submit 會以 -EINVAL 完成，Lean 層 fallback。
 */

/* features：io_uring_params.features（IORING_FEAT_* 位元） */
LEAN_EXPORT lean_obj_res leanux_uring_features(uint64_t handle, lean_obj_arg w) {
  (void)w; Ring* r = (Ring*)(uintptr_t)handle;
  return lean_io_result_mk_ok(lean_box_uint32(r ? r->features : 0));
}

/* multishot accept：一個 SQE 產生多個 CQE（flags 含 IORING_CQE_F_MORE
 * 表示還活著；無 F_MORE = 已終止，需重新 submit）。res = 新 fd 或 -errno。
 * 注意：同 user_data 多 CQE，pending 表不參與（accept 無 buffer）。 */
LEAN_EXPORT lean_obj_res leanux_uring_submit_accept_multishot(
    uint64_t handle, int32_t fd, uint64_t user_data, lean_obj_arg w) {
  (void)w; Ring* r = (Ring*)(uintptr_t)handle;
  struct io_uring_sqe* sqe = get_sqe(r);
  if (!sqe) return ok_bool(0);
  sqe->opcode = IORING_OP_ACCEPT;
  sqe->fd = fd;
  sqe->ioprio |= IORING_ACCEPT_MULTISHOT;
  sqe->user_data = user_data;
  return ok_bool(1);
}

static PbufGroup* find_pbuf(Ring* r, uint16_t bgid) {
  for (PbufGroup* pg = r->pbufs; pg; pg = pg->next)
    if (pg->bgid == bgid) return pg;
  return NULL;
}

/* register_pbuf_ring(bgid, count, buf_size)：count 須為 2 的冪。
 * 配置 buffers + ring 記憶體，填滿 ring 後 IORING_REGISTER_PBUF_RING。 */
LEAN_EXPORT lean_obj_res leanux_uring_register_pbuf_ring(
    uint64_t handle, uint32_t bgid, uint32_t count, uint32_t buf_size,
    lean_obj_arg w) {
  (void)w; last_error[0] = '\0'; Ring* r = (Ring*)(uintptr_t)handle;
  if (count == 0 || (count & (count - 1)) != 0 || buf_size == 0) {
    snprintf(last_error, sizeof(last_error),
             "pbuf ring: count must be power of two, buf_size > 0");
    return ok_bool(0);
  }
  if (find_pbuf(r, (uint16_t)bgid)) {
    snprintf(last_error, sizeof(last_error), "pbuf ring bgid %u already registered", bgid);
    return ok_bool(0);
  }
  PbufGroup* pg = (PbufGroup*)calloc(1, sizeof(PbufGroup));
  if (!pg) { set_errno_error("calloc pbuf group"); return ok_bool(0); }
  pg->bgid = (uint16_t)bgid; pg->count = count; pg->buf_size = buf_size;
  pg->bufs = (uint8_t*)malloc((size_t)count * buf_size);
  pg->ring_sz = count * sizeof(struct io_uring_buf);
  pg->ring = (struct io_uring_buf_ring*)mmap(
      NULL, pg->ring_sz, PROT_READ | PROT_WRITE,
      MAP_SHARED | MAP_ANONYMOUS, -1, 0);
  if (!pg->bufs || pg->ring == MAP_FAILED) {
    set_errno_error("pbuf ring alloc");
    free(pg->bufs);
    if (pg->ring != MAP_FAILED) munmap(pg->ring, pg->ring_sz);
    free(pg); return ok_bool(0);
  }
  for (uint32_t i = 0; i < count; i++) {
    pg->ring->bufs[i].addr = (uint64_t)(uintptr_t)(pg->bufs + (size_t)i * buf_size);
    pg->ring->bufs[i].len = buf_size;
    pg->ring->bufs[i].bid = (uint16_t)i;
    pg->ring->bufs[i].resv = 0;
  }
  __atomic_store_n(&pg->ring->tail, (uint16_t)count, __ATOMIC_RELEASE);
  struct io_uring_buf_reg reg; memset(&reg, 0, sizeof(reg));
  reg.ring_addr = (uint64_t)(uintptr_t)pg->ring;
  reg.ring_entries = count;
  reg.bgid = (uint16_t)bgid;
  int rc = uring_register(r->fd, IORING_REGISTER_PBUF_RING, &reg, 1);
  if (rc < 0) {
    set_errno_error("io_uring_register PBUF_RING");
    munmap(pg->ring, pg->ring_sz); free(pg->bufs); free(pg);
    return ok_bool(0);
  }
  pg->next = r->pbufs; r->pbufs = pg;
  return ok_bool(1);
}

/* pbuf_get(bgid, bid, len)：複製 buffer 內容回 Lean（之後須 recycle）。 */
LEAN_EXPORT lean_obj_res leanux_uring_pbuf_get(
    uint64_t handle, uint32_t bgid, uint32_t bid, uint32_t len, lean_obj_arg w) {
  (void)w; Ring* r = (Ring*)(uintptr_t)handle;
  PbufGroup* pg = find_pbuf(r, (uint16_t)bgid);
  if (!pg || bid >= pg->count || len > pg->buf_size) return ok_bytes(NULL, 0);
  return ok_bytes(pg->bufs + (size_t)bid * pg->buf_size, len);
}

/* pbuf_recycle(bgid, bid)：把 buffer 放回 ring 尾端供核心再用。 */
LEAN_EXPORT lean_obj_res leanux_uring_pbuf_recycle(
    uint64_t handle, uint32_t bgid, uint32_t bid, lean_obj_arg w) {
  (void)w; Ring* r = (Ring*)(uintptr_t)handle;
  PbufGroup* pg = find_pbuf(r, (uint16_t)bgid);
  if (!pg || bid >= pg->count) return ok_bool(0);
  uint16_t tail = __atomic_load_n(&pg->ring->tail, __ATOMIC_ACQUIRE);
  struct io_uring_buf* b = &pg->ring->bufs[tail & (pg->count - 1)];
  b->addr = (uint64_t)(uintptr_t)(pg->bufs + (size_t)bid * pg->buf_size);
  b->len = pg->buf_size;
  b->bid = (uint16_t)bid;
  b->resv = 0;
  __atomic_store_n(&pg->ring->tail, (uint16_t)(tail + 1), __ATOMIC_RELEASE);
  return ok_bool(1);
}

/* submit_recv_provided(fd, bgid, multishot, user_data)：
 * IOSQE_BUFFER_SELECT 從 pbuf ring 取 buffer；CQE flags 含
 * IORING_CQE_F_BUFFER，bid = flags >> 16，res = bytes（0=EOF，
 * -ENOBUFS = ring 空，recycle 後重送）。multishot 需 kernel >= 6.0，
 * CQE 含 F_MORE 表示還活著。data 不經 pending，Lean 以 pbuf_get 取。 */
LEAN_EXPORT lean_obj_res leanux_uring_submit_recv_provided(
    uint64_t handle, int32_t fd, uint32_t bgid, uint8_t multishot,
    uint64_t user_data, lean_obj_arg w) {
  (void)w; Ring* r = (Ring*)(uintptr_t)handle;
  if (!find_pbuf(r, (uint16_t)bgid)) {
    snprintf(last_error, sizeof(last_error), "recv_provided: bgid %u not registered", bgid);
    return ok_bool(0);
  }
  struct io_uring_sqe* sqe = get_sqe(r);
  if (!sqe) return ok_bool(0);
  sqe->opcode = IORING_OP_RECV;
  sqe->fd = fd;
  sqe->flags |= IOSQE_BUFFER_SELECT;
  sqe->buf_group = (uint16_t)bgid;
  if (multishot) sqe->ioprio |= IORING_RECV_MULTISHOT;
  sqe->user_data = user_data;
  return ok_bool(1);
}

/* link_last(hard)：把最近填的 SQE 與下一個 submit 的 SQE 連結。
 * IO_LINK：前者失敗（res<0）後者以 -ECANCELED 完成；
 * IO_HARDLINK：不論成敗都執行後者。須在 flush 前、緊接下一個 submit 前呼叫。 */
LEAN_EXPORT lean_obj_res leanux_uring_link_last(uint64_t handle, uint8_t hard,
                                                lean_obj_arg w) {
  (void)w; Ring* r = (Ring*)(uintptr_t)handle;
  if (!r->last_sqe) {
    snprintf(last_error, sizeof(last_error), "link_last: no SQE submitted yet");
    return ok_bool(0);
  }
  r->last_sqe->flags |= hard ? IOSQE_IO_HARDLINK : IOSQE_IO_LINK;
  return ok_bool(1);
}

/* submit_cancel(target_user_data, user_data)：取消指定 user_data 的 op。
 * cancel 本身的 CQE res = 0（已取消）或 -ENOENT（找不到/已完成）。 */
LEAN_EXPORT lean_obj_res leanux_uring_submit_cancel(
    uint64_t handle, uint64_t target_user_data, uint64_t user_data,
    lean_obj_arg w) {
  (void)w; Ring* r = (Ring*)(uintptr_t)handle;
  struct io_uring_sqe* sqe = get_sqe(r);
  if (!sqe) return ok_bool(0);
  sqe->opcode = IORING_OP_ASYNC_CANCEL;
  sqe->addr = target_user_data;
  sqe->user_data = user_data;
  return ok_bool(1);
}

/* submit_close(fd, user_data)：非同步 close（linked chain 收尾常用）。 */
LEAN_EXPORT lean_obj_res leanux_uring_submit_close(
    uint64_t handle, int32_t fd, uint64_t user_data, lean_obj_arg w) {
  (void)w; Ring* r = (Ring*)(uintptr_t)handle;
  struct io_uring_sqe* sqe = get_sqe(r);
  if (!sqe) return ok_bool(0);
  sqe->opcode = IORING_OP_CLOSE;
  sqe->fd = fd;
  sqe->user_data = user_data;
  return ok_bool(1);
}

/* tcp_listen2(port, backlog, reuse_port)：127.0.0.1 listen 進階版
 * （SO_REUSEPORT 多 worker、backlog 可調）。回 packed fd<<32|port。 */
LEAN_EXPORT lean_obj_res leanux_uring_tcp_listen2(
    uint32_t port, uint32_t backlog, uint8_t reuse_port, lean_obj_arg w) {
  (void)w; last_error[0] = '\0';
  int fd = socket(AF_INET, SOCK_STREAM, 0);
  if (fd < 0) { set_errno_error("socket"); return ok_i64(-1); }
  int one = 1;
  setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
  if (reuse_port) setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &one, sizeof(one));
  struct sockaddr_in a; memset(&a, 0, sizeof(a));
  a.sin_family = AF_INET;
  a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
  a.sin_port = htons((uint16_t)port);
  if (bind(fd, (struct sockaddr*)&a, sizeof(a)) < 0 ||
      listen(fd, backlog ? (int)backlog : 128) < 0) {
    set_errno_error("bind/listen"); close(fd); return ok_i64(-1);
  }
  socklen_t alen = sizeof(a);
  getsockname(fd, (struct sockaddr*)&a, &alen);
  return ok_i64(((int64_t)fd << 32) | ntohs(a.sin_port));
}
