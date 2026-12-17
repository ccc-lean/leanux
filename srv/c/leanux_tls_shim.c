/* leanux TLS C shim：OpenSSL server 薄層（v0.6）。
 * 符號前綴 leanux_tls_；Lean 端只看到 Int32(id/fd)/Int64/String/ByteArray，
 * SSL_CTX/SSL 物件留在 C 端 registry（單執行緒事件迴圈使用，不加鎖）。
 * 非阻塞狀態碼：
 *   handshake/shutdown：1=完成、2=WANT_READ、3=WANT_WRITE、-1=錯誤
 *   read 回 ByteArray 首 byte：0=資料、1=WANT_READ、2=WANT_WRITE、3=EOF、4=錯誤
 *   write 回 Int64：>0 寫入量、-1=WANT_WRITE、-4=WANT_READ、-2=錯誤
 * 錯誤訊息存 last_error，leanux_tls_last_error 取回。
 */
#define _GNU_SOURCE
#include <lean/lean.h>
#include <errno.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <openssl/err.h>
#include <openssl/ssl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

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
static lean_obj_res ok_i64(int64_t v) {
  return lean_io_result_mk_ok(lean_box_uint64((uint64_t)v));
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

LEAN_EXPORT lean_obj_res leanux_tls_last_error(lean_obj_arg w) {
  (void)w; return ok_str(last_error);
}

LEAN_EXPORT lean_obj_res leanux_tls_openssl_version(lean_obj_arg w) {
  (void)w; return ok_str(OpenSSL_version(OPENSSL_VERSION));
}

/* ---------- registry ---------- */

#define MAX_CTX 64
#define MAX_SSL 4096

typedef struct CtxEntry {
  SSL_CTX* ctx;
  unsigned char* alpn;      /* wire format: len-prefixed protocol names */
  unsigned int alpn_len;
  /* SNI 子集：hostname -> 專屬 SSL_CTX（各自 cert/key） */
  struct SniEntry { char* host; SSL_CTX* ctx; } sni[16];
  int sni_count;
} CtxEntry;

static CtxEntry* ctxs[MAX_CTX];
static SSL* ssls[MAX_SSL];

static CtxEntry* get_ctx(int32_t id) {
  if (id < 0 || id >= MAX_CTX) return NULL;
  return ctxs[id];
}
static SSL* get_ssl(int32_t id) {
  if (id < 0 || id >= MAX_SSL) return NULL;
  return ssls[id];
}

/* ALPN 選擇：依 server 偏好順序，挑 client 有提供的第一個。 */
static int alpn_cb(SSL* ssl, const unsigned char** out, unsigned char* outlen,
                   const unsigned char* in, unsigned int inlen, void* arg) {
  (void)ssl;
  CtxEntry* e = (CtxEntry*)arg;
  if (!e || !e->alpn) return SSL_TLSEXT_ERR_NOACK;
  unsigned int i = 0;
  while (i < e->alpn_len) {
    unsigned int plen = e->alpn[i];
    unsigned int j = 0;
    while (j < inlen) {
      unsigned int clen = in[j];
      if (clen == plen && memcmp(in + j + 1, e->alpn + i + 1, plen) == 0) {
        *out = e->alpn + i + 1;
        *outlen = (unsigned char)plen;
        return SSL_TLSEXT_ERR_OK;
      }
      j += clen + 1;
    }
    i += plen + 1;
  }
  return SSL_TLSEXT_ERR_NOACK;
}

/* SNI：client 送的 servername 命中登記表時切換 SSL_CTX（換憑證）。 */
static int sni_cb(SSL* ssl, int* ad, void* arg) {
  (void)ad;
  CtxEntry* e = (CtxEntry*)arg;
  const char* name = SSL_get_servername(ssl, TLSEXT_NAMETYPE_host_name);
  if (e && name) {
    for (int i = 0; i < e->sni_count; i++) {
      if (strcasecmp(name, e->sni[i].host) == 0) {
        SSL_set_SSL_CTX(ssl, e->sni[i].ctx);
        break;
      }
    }
  }
  return SSL_TLSEXT_ERR_OK;
}

static SSL_CTX* make_ctx(const char* cert, const char* key) {
  SSL_CTX* ctx = SSL_CTX_new(TLS_server_method());
  if (!ctx) { set_error("SSL_CTX_new"); return NULL; }
  SSL_CTX_set_min_proto_version(ctx, TLS1_2_VERSION);
  SSL_CTX_set_options(ctx, SSL_OP_NO_COMPRESSION | SSL_OP_CIPHER_SERVER_PREFERENCE);
  SSL_CTX_set_session_cache_mode(ctx, SSL_SESS_CACHE_SERVER);
  static const unsigned char sid_ctx[] = "leanux-srv";
  SSL_CTX_set_session_id_context(ctx, sid_ctx, sizeof(sid_ctx) - 1);
  if (SSL_CTX_use_certificate_chain_file(ctx, cert) != 1) {
    set_error("SSL_CTX_use_certificate_chain_file");
    SSL_CTX_free(ctx); return NULL;
  }
  if (SSL_CTX_use_PrivateKey_file(ctx, key, SSL_FILETYPE_PEM) != 1) {
    set_error("SSL_CTX_use_PrivateKey_file");
    SSL_CTX_free(ctx); return NULL;
  }
  if (SSL_CTX_check_private_key(ctx) != 1) {
    set_error("SSL_CTX_check_private_key");
    SSL_CTX_free(ctx); return NULL;
  }
  return ctx;
}

/* alpn_csv："http/1.1" 或 "h2,http/1.1"（server 偏好順序）；空字串=不協商。
 * 注意：只應廣告實際支援的協定；handler 是 HTTP/1.1 時不要廣告 h2。 */
LEAN_EXPORT lean_obj_res leanux_tls_ctx_new(lean_obj_arg cert, lean_obj_arg key,
                                            lean_obj_arg alpn_csv,
                                            lean_obj_arg w) {
  (void)w;
  int slot = -1;
  for (int i = 0; i < MAX_CTX; i++) if (!ctxs[i]) { slot = i; break; }
  if (slot < 0) {
    snprintf(last_error, sizeof(last_error), "ctx registry 已滿");
    return ok_i32(-1);
  }
  SSL_CTX* ctx = make_ctx(lean_string_cstr(cert), lean_string_cstr(key));
  if (!ctx) return ok_i32(-1);
  CtxEntry* e = (CtxEntry*)calloc(1, sizeof(CtxEntry));
  e->ctx = ctx;
  const char* csv = lean_string_cstr(alpn_csv);
  if (csv && csv[0]) {
    /* 轉 wire format */
    size_t cap = strlen(csv) + 16;
    e->alpn = (unsigned char*)malloc(cap);
    unsigned int n = 0;
    const char* p = csv;
    while (*p) {
      const char* comma = strchr(p, ',');
      size_t len = comma ? (size_t)(comma - p) : strlen(p);
      if (len > 0 && len < 256) {
        e->alpn[n++] = (unsigned char)len;
        memcpy(e->alpn + n, p, len);
        n += (unsigned int)len;
      }
      if (!comma) break;
      p = comma + 1;
    }
    e->alpn_len = n;
    SSL_CTX_set_alpn_select_cb(ctx, alpn_cb, e);
  }
  SSL_CTX_set_tlsext_servername_callback(ctx, sni_cb);
  SSL_CTX_set_tlsext_servername_arg(ctx, e);
  ctxs[slot] = e;
  return ok_i32(slot);
}

/* SNI 子集：為 hostname 登記專屬 cert/key。 */
LEAN_EXPORT lean_obj_res leanux_tls_ctx_add_sni(int32_t id, lean_obj_arg host,
                                                lean_obj_arg cert,
                                                lean_obj_arg key,
                                                lean_obj_arg w) {
  (void)w;
  CtxEntry* e = get_ctx(id);
  if (!e || e->sni_count >= 16) {
    snprintf(last_error, sizeof(last_error), "ctx 不存在或 SNI 表已滿");
    return ok_bool(0);
  }
  SSL_CTX* ctx = make_ctx(lean_string_cstr(cert), lean_string_cstr(key));
  if (!ctx) return ok_bool(0);
  if (e->alpn) SSL_CTX_set_alpn_select_cb(ctx, alpn_cb, e);
  e->sni[e->sni_count].host = strdup(lean_string_cstr(host));
  e->sni[e->sni_count].ctx = ctx;
  e->sni_count++;
  return ok_bool(1);
}

LEAN_EXPORT lean_obj_res leanux_tls_ctx_free(int32_t id, lean_obj_arg w) {
  (void)w;
  CtxEntry* e = get_ctx(id);
  if (!e) return ok_bool(0);
  for (int i = 0; i < e->sni_count; i++) {
    free(e->sni[i].host);
    SSL_CTX_free(e->sni[i].ctx);
  }
  SSL_CTX_free(e->ctx);
  free(e->alpn);
  free(e);
  ctxs[id] = NULL;
  return ok_bool(1);
}

/* accept4 非阻塞（比照 srv shim；自帶一份避免依賴其符號）。 */
LEAN_EXPORT lean_obj_res leanux_tls_accept4(int32_t fd, lean_obj_arg w) {
  (void)w;
  int c;
  do { c = accept4(fd, NULL, NULL, SOCK_NONBLOCK | SOCK_CLOEXEC); }
  while (c < 0 && errno == EINTR);
  if (c < 0) {
    if (errno == EAGAIN || errno == EWOULDBLOCK) return ok_i32(-1);
    snprintf(last_error, sizeof(last_error), "accept4: %s (errno=%d)",
             strerror(errno), errno);
    return ok_i32(-2);
  }
  return ok_i32(c);
}

/* 為已 accept 的 fd 建立 SSL 物件（尚未 handshake）。回 ssl id 或 -1。 */
LEAN_EXPORT lean_obj_res leanux_tls_new_conn(int32_t ctx_id, int32_t fd,
                                             lean_obj_arg w) {
  (void)w;
  CtxEntry* e = get_ctx(ctx_id);
  if (!e) {
    snprintf(last_error, sizeof(last_error), "ctx id 無效");
    return ok_i32(-1);
  }
  int slot = -1;
  for (int i = 0; i < MAX_SSL; i++) if (!ssls[i]) { slot = i; break; }
  if (slot < 0) {
    snprintf(last_error, sizeof(last_error), "ssl registry 已滿");
    return ok_i32(-1);
  }
  SSL* ssl = SSL_new(e->ctx);
  if (!ssl) { set_error("SSL_new"); return ok_i32(-1); }
  SSL_set_fd(ssl, fd);
  SSL_set_accept_state(ssl);
  ssls[slot] = ssl;
  return ok_i32(slot);
}

static int32_t ssl_status(SSL* ssl, int ret, const char* what) {
  int err = SSL_get_error(ssl, ret);
  switch (err) {
    case SSL_ERROR_WANT_READ: return 2;
    case SSL_ERROR_WANT_WRITE: return 3;
    case SSL_ERROR_ZERO_RETURN:
      snprintf(last_error, sizeof(last_error), "%s: peer 正常關閉", what);
      return -1;
    case SSL_ERROR_SYSCALL:
      if (ret == 0) {
        snprintf(last_error, sizeof(last_error), "%s: peer 直接斷線 (EOF)", what);
      } else {
        snprintf(last_error, sizeof(last_error), "%s: %s (errno=%d)",
                 what, strerror(errno), errno);
      }
      return -1;
    default:
      set_error(what);
      return -1;
  }
}

LEAN_EXPORT lean_obj_res leanux_tls_handshake(int32_t id, lean_obj_arg w) {
  (void)w;
  SSL* ssl = get_ssl(id);
  if (!ssl) return ok_i32(-1);
  ERR_clear_error();
  int ret = SSL_accept(ssl);
  if (ret == 1) return ok_i32(1);
  return ok_i32(ssl_status(ssl, ret, "SSL_accept"));
}

/* 讀解密資料：回 [狀態 byte] ++ 資料（狀態見檔頭）。 */
LEAN_EXPORT lean_obj_res leanux_tls_read(int32_t id, uint32_t n, lean_obj_arg w) {
  (void)w;
  SSL* ssl = get_ssl(id);
  uint8_t* buf = (uint8_t*)malloc((size_t)n + 1);
  if (!ssl || !buf) {
    uint8_t s = 4;
    free(buf);
    return ok_bytes(&s, 1);
  }
  ERR_clear_error();
  int ret = SSL_read(ssl, buf + 1, (int)n);
  if (ret > 0) {
    buf[0] = 0;
    lean_obj_res res = ok_bytes(buf, (size_t)ret + 1);
    free(buf);
    return res;
  }
  int err = SSL_get_error(ssl, ret);
  uint8_t s;
  switch (err) {
    case SSL_ERROR_WANT_READ: s = 1; break;
    case SSL_ERROR_WANT_WRITE: s = 2; break;
    case SSL_ERROR_ZERO_RETURN: s = 3; break;
    case SSL_ERROR_SYSCALL:
      if (ret == 0) { s = 3; break; }
      /* fallthrough */
    default:
      s = 4;
      set_error("SSL_read");
      break;
  }
  buf[0] = s;
  lean_obj_res res = ok_bytes(buf, 1);
  free(buf);
  return res;
}

LEAN_EXPORT lean_obj_res leanux_tls_write(int32_t id, lean_obj_arg data,
                                          uint64_t offset, lean_obj_arg w) {
  (void)w;
  SSL* ssl = get_ssl(id);
  if (!ssl) return ok_i64(-2);
  size_t size = lean_sarray_size(data);
  if (offset >= size) return ok_i64(0);
  size_t len = size - (size_t)offset;
  if (len > 16384) len = 16384;  /* 一個 TLS record 上限 */
  ERR_clear_error();
  int ret = SSL_write(ssl, lean_sarray_cptr(data) + offset, (int)len);
  if (ret > 0) return ok_i64(ret);
  int err = SSL_get_error(ssl, ret);
  switch (err) {
    case SSL_ERROR_WANT_WRITE: return ok_i64(-1);
    case SSL_ERROR_WANT_READ: return ok_i64(-4);
    default:
      set_error("SSL_write");
      return ok_i64(-2);
  }
}

/* 送 close_notify（非阻塞，best effort；不等 peer 回應也可直接 free+close）。 */
LEAN_EXPORT lean_obj_res leanux_tls_shutdown(int32_t id, lean_obj_arg w) {
  (void)w;
  SSL* ssl = get_ssl(id);
  if (!ssl) return ok_i32(-1);
  ERR_clear_error();
  int ret = SSL_shutdown(ssl);
  if (ret == 1) return ok_i32(1);
  if (ret == 0) return ok_i32(2);  /* 已送 close_notify，等 peer 回應 */
  return ok_i32(ssl_status(ssl, ret, "SSL_shutdown"));
}

/* 釋放 SSL 物件；fd 不在此關閉（BIO 設 NOCLOSE，Lean 端負責 close）。 */
LEAN_EXPORT lean_obj_res leanux_tls_free_conn(int32_t id, lean_obj_arg w) {
  (void)w;
  SSL* ssl = get_ssl(id);
  if (!ssl) return ok_bool(0);
  BIO* rbio = SSL_get_rbio(ssl);
  if (rbio) BIO_set_close(rbio, BIO_NOCLOSE);
  BIO* wbio = SSL_get_wbio(ssl);
  if (wbio && wbio != rbio) BIO_set_close(wbio, BIO_NOCLOSE);
  SSL_free(ssl);
  ssls[id] = NULL;
  return ok_bool(1);
}

LEAN_EXPORT lean_obj_res leanux_tls_version(int32_t id, lean_obj_arg w) {
  (void)w;
  SSL* ssl = get_ssl(id);
  return ok_str(ssl ? SSL_get_version(ssl) : "");
}

LEAN_EXPORT lean_obj_res leanux_tls_cipher(int32_t id, lean_obj_arg w) {
  (void)w;
  SSL* ssl = get_ssl(id);
  return ok_str(ssl ? SSL_get_cipher_name(ssl) : "");
}

LEAN_EXPORT lean_obj_res leanux_tls_alpn_selected(int32_t id, lean_obj_arg w) {
  (void)w;
  SSL* ssl = get_ssl(id);
  if (!ssl) return ok_str("");
  const unsigned char* proto = NULL;
  unsigned int len = 0;
  SSL_get0_alpn_selected(ssl, &proto, &len);
  if (!proto) return ok_str("");
  char buf[256];
  if (len >= sizeof(buf)) len = sizeof(buf) - 1;
  memcpy(buf, proto, len);
  buf[len] = '\0';
  return ok_str(buf);
}

LEAN_EXPORT lean_obj_res leanux_tls_sni_name(int32_t id, lean_obj_arg w) {
  (void)w;
  SSL* ssl = get_ssl(id);
  if (!ssl) return ok_str("");
  const char* name = SSL_get_servername(ssl, TLSEXT_NAMETYPE_host_name);
  return ok_str(name ? name : "");
}

/* kTLS 探測：socketpair 上 setsockopt(TCP_ULP, "tls")。
 * 只探測核心是否支援 ULP tls，不實作 kTLS 資料路徑
 * （還需 TLS_TX/TLS_RX 設定 cipher 參數，且 sendfile 需 MSG_SPLICE_PAGES 等配合）。
 * 回 "ok" 或錯誤描述。 */
LEAN_EXPORT lean_obj_res leanux_tls_ktls_probe(lean_obj_arg w) {
  (void)w;
  int fd = socket(AF_INET, SOCK_STREAM, 0);
  if (fd < 0) {
    char buf[256];
    snprintf(buf, sizeof(buf), "socket 失敗: %s (errno=%d)",
             strerror(errno), errno);
    return ok_str(buf);
  }
  int ret = setsockopt(fd, IPPROTO_TCP, TCP_ULP, "tls", sizeof("tls"));
  int e = errno;
  close(fd);
  if (ret == 0) return ok_str("ok");
  char buf[256];
  snprintf(buf, sizeof(buf), "TCP_ULP tls 不可用: %s (errno=%d)",
           strerror(e), e);
  return ok_str(buf);
}
