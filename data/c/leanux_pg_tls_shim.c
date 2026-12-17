/* leanux Pg client TLS shim（v1.8）：OpenSSL client 薄層，給 Data.Pg 的
 * sslmode prefer/require/verify-ca/verify-full 用。
 * 為何不複用 srv/c/leanux_tls_shim.c：那支是 server-only（SSL_accept、
 * 非阻塞 epoll 狀態機、registry 無鎖），client 需 SSL_connect + SNI +
 * 憑證驗證，且 Pg 連線池會多 task 並發使用，故 data 層自帶最小 client shim，
 * 符號前綴 leanux_pgtls_ 與 srv 的 leanux_tls_ 不衝突，可同 binary 連結。
 * socket 為 blocking（Pg 既有模型），SSL_read/write 直接阻塞。
 * Lean 端只看到 Int32(id)/Bool/String/ByteArray；SSL 物件留 C 端 registry。
 * read 回空 ByteArray = EOF/錯誤（錯誤訊息 leanux_pgtls_last_error）。
 * write 回 Bool（全量寫完才 true）。close 送 close_notify 後釋放，不關 fd。
 */
#define _GNU_SOURCE
#include <lean/lean.h>
#include <errno.h>
#include <openssl/err.h>
#include <openssl/ssl.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define MAX_CONNS 256
static SSL* conns[MAX_CONNS];
static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static char last_error[512];

static void set_error(const char* what) {
  unsigned long e = ERR_get_error();
  if (e) {
    char buf[256];
    ERR_error_string_n(e, buf, sizeof(buf));
    snprintf(last_error, sizeof(last_error), "%s: %s", what, buf);
  } else {
    snprintf(last_error, sizeof(last_error), "%s: %s (errno=%d)",
             what, strerror(errno), errno);
  }
}

static lean_obj_res ok_i32(int32_t v) {
  return lean_io_result_mk_ok(lean_box_uint32((uint32_t)v));
}
static lean_obj_res ok_bool(int v) {
  return lean_io_result_mk_ok(lean_box(v ? 1 : 0));
}
static lean_obj_res ok_str(const char* s) {
  return lean_io_result_mk_ok(lean_mk_string(s ? s : ""));
}
static lean_obj_res ok_bytes(const uint8_t* p, size_t n) {
  lean_obj_res a = lean_alloc_sarray(1, n, n);
  if (n) memcpy(lean_sarray_cptr(a), p, n);
  return lean_io_result_mk_ok(a);
}

static SSL* get_ssl(int32_t id) {
  if (id < 0 || id >= MAX_CONNS) return NULL;
  return conns[id];
}

LEAN_EXPORT lean_obj_res leanux_pgtls_last_error(lean_obj_arg w) {
  (void)w; return ok_str(last_error);
}

/* 建立 client TLS 連線並完成 handshake（blocking）。
 * verify: 0=不驗證（require/prefer）、1=驗 CA 鏈（verify-ca）、
 *         2=驗 CA 鏈 + hostname（verify-full）。
 * ca_file 空字串 = 系統預設 CA 路徑（verify>0 時）。
 * server_name 空字串 = 不送 SNI。回 id >= 0，失敗 -1。 */
LEAN_EXPORT lean_obj_res leanux_pgtls_connect(
    int32_t fd, lean_obj_arg server_name, lean_obj_arg ca_file,
    int32_t verify, lean_obj_arg w) {
  (void)w;
  const char* sni = lean_string_cstr(server_name);
  const char* ca = lean_string_cstr(ca_file);
  SSL_CTX* ctx = SSL_CTX_new(TLS_client_method());
  if (!ctx) { set_error("SSL_CTX_new"); return ok_i32(-1); }
  SSL_CTX_set_min_proto_version(ctx, TLS1_2_VERSION);
  if (verify > 0) {
    SSL_CTX_set_verify(ctx, SSL_VERIFY_PEER, NULL);
    int ok = (ca && ca[0])
        ? SSL_CTX_load_verify_locations(ctx, ca, NULL)
        : SSL_CTX_set_default_verify_paths(ctx);
    if (!ok) {
      set_error("load CA");
      SSL_CTX_free(ctx);
      return ok_i32(-1);
    }
  } else {
    SSL_CTX_set_verify(ctx, SSL_VERIFY_NONE, NULL);
  }
  SSL* ssl = SSL_new(ctx);
  SSL_CTX_free(ctx);  /* SSL 持有參照 */
  if (!ssl) { set_error("SSL_new"); return ok_i32(-1); }
  if (sni && sni[0]) SSL_set_tlsext_host_name(ssl, sni);
  if (verify >= 2 && sni && sni[0]) {
    SSL_set1_host(ssl, sni);
    SSL_set_hostflags(ssl, 0);
  }
  SSL_set_fd(ssl, fd);  /* BIO_NOCLOSE 預設：SSL_free 不關 fd */
  ERR_clear_error();
  if (SSL_connect(ssl) != 1) {
    long vr = SSL_get_verify_result(ssl);
    if (verify > 0 && vr != X509_V_OK)
      snprintf(last_error, sizeof(last_error),
               "SSL_connect: cert verify failed: %s",
               X509_verify_cert_error_string(vr));
    else
      set_error("SSL_connect");
    SSL_free(ssl);
    return ok_i32(-1);
  }
  pthread_mutex_lock(&lock);
  int32_t id = -1;
  for (int i = 0; i < MAX_CONNS; i++)
    if (!conns[i]) { conns[i] = ssl; id = i; break; }
  pthread_mutex_unlock(&lock);
  if (id < 0) {
    snprintf(last_error, sizeof(last_error), "pgtls registry full");
    SSL_free(ssl);
  }
  return ok_i32(id);
}

LEAN_EXPORT lean_obj_res leanux_pgtls_read(int32_t id, uint32_t n,
                                           lean_obj_arg w) {
  (void)w;
  SSL* ssl = get_ssl(id);
  if (!ssl) return ok_bytes(NULL, 0);
  uint8_t* buf = (uint8_t*)malloc(n ? n : 1);
  if (!buf) return ok_bytes(NULL, 0);
  ERR_clear_error();
  int ret = SSL_read(ssl, buf, (int)n);
  if (ret > 0) {
    lean_obj_res res = ok_bytes(buf, (size_t)ret);
    free(buf);
    return res;
  }
  int err = SSL_get_error(ssl, ret);
  if (err != SSL_ERROR_ZERO_RETURN) set_error("SSL_read");
  free(buf);
  return ok_bytes(NULL, 0);
}

/* 全量寫完回 true（blocking socket，SSL_write 迴圈）。 */
LEAN_EXPORT lean_obj_res leanux_pgtls_write(int32_t id, lean_obj_arg data,
                                            lean_obj_arg w) {
  (void)w;
  SSL* ssl = get_ssl(id);
  if (!ssl) return ok_bool(0);
  const uint8_t* p = lean_sarray_cptr(data);
  size_t size = lean_sarray_size(data), off = 0;
  while (off < size) {
    size_t len = size - off;
    if (len > 16384) len = 16384;
    ERR_clear_error();
    int ret = SSL_write(ssl, p + off, (int)len);
    if (ret <= 0) { set_error("SSL_write"); return ok_bool(0); }
    off += (size_t)ret;
  }
  return ok_bool(1);
}

LEAN_EXPORT lean_obj_res leanux_pgtls_version(int32_t id, lean_obj_arg w) {
  (void)w;
  SSL* ssl = get_ssl(id);
  return ok_str(ssl ? SSL_get_version(ssl) : "");
}

LEAN_EXPORT lean_obj_res leanux_pgtls_cipher(int32_t id, lean_obj_arg w) {
  (void)w;
  SSL* ssl = get_ssl(id);
  return ok_str(ssl ? SSL_get_cipher_name(ssl) : "");
}

/* 送 close_notify（best effort）並釋放；fd 由 Lean 端關閉。 */
LEAN_EXPORT lean_obj_res leanux_pgtls_close(int32_t id, lean_obj_arg w) {
  (void)w;
  pthread_mutex_lock(&lock);
  SSL* ssl = get_ssl(id);
  if (ssl) conns[id] = NULL;
  pthread_mutex_unlock(&lock);
  if (!ssl) return ok_bool(0);
  SSL_shutdown(ssl);
  SSL_free(ssl);
  return ok_bool(1);
}
