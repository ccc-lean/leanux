/* leanux_sqlite_shim.c — SQLite 薄層（leanux v1.1）。
   符號前綴 leanux_sqlite_，連結需 -lsqlite3。
   Db/Stmt 以 registry handle（Int32）表示，物件留在 C 端；
   所有 SQL 值一律經 bind 參數傳入，不做字串拼接。 */
#include <lean/lean.h>
#include <sqlite3.h>
#include <pthread.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#define MAX_DBS 256
#define MAX_STMTS 1024

static sqlite3 *g_dbs[MAX_DBS];
static sqlite3_stmt *g_stmts[MAX_STMTS];
static pthread_mutex_t g_mu = PTHREAD_MUTEX_INITIALIZER;
static char g_last_error[512];

static void set_error(const char *msg) {
    if (!msg) msg = "unknown sqlite error";
    strncpy(g_last_error, msg, sizeof(g_last_error) - 1);
    g_last_error[sizeof(g_last_error) - 1] = '\0';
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
static lean_obj_res ok_str(const char *s) {
    if (!s) s = "";
    return lean_io_result_mk_ok(lean_mk_string(s));
}
static lean_obj_res ok_bytes(const void *p, size_t n) {
    lean_obj_res r = lean_alloc_sarray(1, n, n);
    if (n && p) memcpy(lean_sarray_cptr(r), p, n);
    return lean_io_result_mk_ok(r);
}

static sqlite3 *get_db(int32_t h) {
    if (h < 0 || h >= MAX_DBS) return NULL;
    return g_dbs[h];
}
static sqlite3_stmt *get_stmt(int32_t h) {
    if (h < 0 || h >= MAX_STMTS) return NULL;
    return g_stmts[h];
}

/* ---------- 連線 ---------- */

LEAN_EXPORT lean_obj_res leanux_sqlite_last_error(lean_obj_arg w) {
    (void)w;
    return ok_str(g_last_error);
}

LEAN_EXPORT lean_obj_res leanux_sqlite_libversion(lean_obj_arg w) {
    (void)w;
    return ok_str(sqlite3_libversion());
}

/* open：成功回 handle >= 0，失敗回 -1（last_error 有訊息）。
   ":memory:" 為記憶體資料庫。 */
LEAN_EXPORT lean_obj_res leanux_sqlite_open(lean_obj_arg path, lean_obj_arg w) {
    (void)w;
    const char *p = lean_string_cstr(path);
    sqlite3 *db = NULL;
    int rc = sqlite3_open_v2(p, &db,
        SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX,
        NULL);
    if (rc != SQLITE_OK) {
        set_error(db ? sqlite3_errmsg(db) : "sqlite3_open failed");
        if (db) sqlite3_close(db);
        return ok_i32(-1);
    }
    sqlite3_extended_result_codes(db, 1);
    sqlite3_busy_timeout(db, 5000);
    int32_t h = -1;
    pthread_mutex_lock(&g_mu);
    for (int i = 0; i < MAX_DBS; i++) {
        if (!g_dbs[i]) { g_dbs[i] = db; h = i; break; }
    }
    pthread_mutex_unlock(&g_mu);
    if (h < 0) {
        set_error("too many open databases");
        sqlite3_close(db);
    }
    return ok_i32(h);
}

LEAN_EXPORT lean_obj_res leanux_sqlite_close(int32_t h, lean_obj_arg w) {
    (void)w;
    pthread_mutex_lock(&g_mu);
    sqlite3 *db = get_db(h);
    if (db) g_dbs[h] = NULL;
    pthread_mutex_unlock(&g_mu);
    if (!db) return ok_bool(0);
    /* close_v2：尚有未 finalize 的 stmt 時延遲釋放，不回 BUSY */
    int rc = sqlite3_close_v2(db);
    if (rc != SQLITE_OK) set_error("sqlite3_close failed");
    return ok_bool(rc == SQLITE_OK);
}

LEAN_EXPORT lean_obj_res leanux_sqlite_errmsg(int32_t h, lean_obj_arg w) {
    (void)w;
    sqlite3 *db = get_db(h);
    if (!db) return ok_str(g_last_error);
    return ok_str(sqlite3_errmsg(db));
}

/* exec：多語句、無參數（DDL / 交易控制用；值請走 prepare+bind）。 */
LEAN_EXPORT lean_obj_res leanux_sqlite_exec(int32_t h, lean_obj_arg sql,
                                           lean_obj_arg w) {
    (void)w;
    sqlite3 *db = get_db(h);
    char *err = NULL;
    int rc = sqlite3_exec(db, lean_string_cstr(sql), NULL, NULL, &err);
    if (rc != SQLITE_OK) {
        set_error(err ? err : sqlite3_errmsg(db));
        if (err) sqlite3_free(err);
    }
    return ok_bool(rc == SQLITE_OK);
}

LEAN_EXPORT lean_obj_res leanux_sqlite_last_insert_rowid(int32_t h,
                                                         lean_obj_arg w) {
    (void)w;
    sqlite3 *db = get_db(h);
    return ok_i64(db ? sqlite3_last_insert_rowid(db) : 0);
}

LEAN_EXPORT lean_obj_res leanux_sqlite_changes(int32_t h, lean_obj_arg w) {
    (void)w;
    sqlite3 *db = get_db(h);
    return ok_i32(db ? sqlite3_changes(db) : 0);
}

LEAN_EXPORT lean_obj_res leanux_sqlite_total_changes(int32_t h,
                                                     lean_obj_arg w) {
    (void)w;
    sqlite3 *db = get_db(h);
    return ok_i32(db ? sqlite3_total_changes(db) : 0);
}

/* ---------- prepared statement ---------- */

/* prepare：成功回 handle >= 0，失敗回 -1。只取第一條語句。 */
LEAN_EXPORT lean_obj_res leanux_sqlite_prepare(int32_t h, lean_obj_arg sql,
                                              lean_obj_arg w) {
    (void)w;
    sqlite3 *db = get_db(h);
    sqlite3_stmt *stmt = NULL;
    int rc = sqlite3_prepare_v2(db, lean_string_cstr(sql), -1, &stmt, NULL);
    if (rc != SQLITE_OK || !stmt) {
        set_error(sqlite3_errmsg(db));
        if (stmt) sqlite3_finalize(stmt);
        return ok_i32(-1);
    }
    int32_t sh = -1;
    pthread_mutex_lock(&g_mu);
    for (int i = 0; i < MAX_STMTS; i++) {
        if (!g_stmts[i]) { g_stmts[i] = stmt; sh = i; break; }
    }
    pthread_mutex_unlock(&g_mu);
    if (sh < 0) {
        set_error("too many prepared statements");
        sqlite3_finalize(stmt);
    }
    return ok_i32(sh);
}

/* bind 系列回 sqlite rc（0 = SQLITE_OK）。idx 為 1-based。 */
LEAN_EXPORT lean_obj_res leanux_sqlite_bind_int(int32_t sh, int32_t idx,
                                                int64_t v, lean_obj_arg w) {
    (void)w;
    sqlite3_stmt *s = get_stmt(sh);
    if (!s) return ok_i32(-1);
    return ok_i32(sqlite3_bind_int64(s, idx, v));
}

LEAN_EXPORT lean_obj_res leanux_sqlite_bind_real(int32_t sh, int32_t idx,
                                                 double v, lean_obj_arg w) {
    (void)w;
    sqlite3_stmt *s = get_stmt(sh);
    if (!s) return ok_i32(-1);
    return ok_i32(sqlite3_bind_double(s, idx, v));
}

LEAN_EXPORT lean_obj_res leanux_sqlite_bind_text(int32_t sh, int32_t idx,
                                                 lean_obj_arg v,
                                                 lean_obj_arg w) {
    (void)w;
    sqlite3_stmt *s = get_stmt(sh);
    /* SQLITE_TRANSIENT：sqlite 自行複製，Lean 字串可立即釋放 */
    int rc = sqlite3_bind_text(s, idx, lean_string_cstr(v), -1,
                               SQLITE_TRANSIENT);
    return ok_i32(rc);
}

LEAN_EXPORT lean_obj_res leanux_sqlite_bind_blob(int32_t sh, int32_t idx,
                                                 lean_obj_arg v,
                                                 lean_obj_arg w) {
    (void)w;
    sqlite3_stmt *s = get_stmt(sh);
    size_t n = lean_sarray_size(v);
    const void *p = lean_sarray_cptr(v);
    /* 空 blob 傳非 NULL 指標，避免被當成 NULL */
    int rc = sqlite3_bind_blob(s, idx, n ? p : "", (int)n, SQLITE_TRANSIENT);
    return ok_i32(rc);
}

LEAN_EXPORT lean_obj_res leanux_sqlite_bind_null(int32_t sh, int32_t idx,
                                                 lean_obj_arg w) {
    (void)w;
    sqlite3_stmt *s = get_stmt(sh);
    if (!s) return ok_i32(-1);
    return ok_i32(sqlite3_bind_null(s, idx));
}

LEAN_EXPORT lean_obj_res leanux_sqlite_bind_param_count(int32_t sh,
                                                        lean_obj_arg w) {
    (void)w;
    sqlite3_stmt *s = get_stmt(sh);
    return ok_i32(s ? sqlite3_bind_parameter_count(s) : -1);
}

/* step：1 = 有一列（SQLITE_ROW），0 = 結束（SQLITE_DONE），-1 = 錯誤。 */
LEAN_EXPORT lean_obj_res leanux_sqlite_step(int32_t sh, lean_obj_arg w) {
    (void)w;
    sqlite3_stmt *s = get_stmt(sh);
    if (!s) { set_error("invalid stmt handle"); return ok_i32(-1); }
    int rc = sqlite3_step(s);
    if (rc == SQLITE_ROW) return ok_i32(1);
    if (rc == SQLITE_DONE) return ok_i32(0);
    sqlite3 *db = sqlite3_db_handle(s);
    set_error(db ? sqlite3_errmsg(db) : "sqlite3_step failed");
    return ok_i32(-1);
}

LEAN_EXPORT lean_obj_res leanux_sqlite_reset(int32_t sh, lean_obj_arg w) {
    (void)w;
    sqlite3_stmt *s = get_stmt(sh);
    if (!s) return ok_bool(0);
    return ok_bool(sqlite3_reset(s) == SQLITE_OK);
}

LEAN_EXPORT lean_obj_res leanux_sqlite_clear_bindings(int32_t sh,
                                                      lean_obj_arg w) {
    (void)w;
    sqlite3_stmt *s = get_stmt(sh);
    if (!s) return ok_bool(0);
    return ok_bool(sqlite3_clear_bindings(s) == SQLITE_OK);
}

LEAN_EXPORT lean_obj_res leanux_sqlite_finalize(int32_t sh, lean_obj_arg w) {
    (void)w;
    pthread_mutex_lock(&g_mu);
    sqlite3_stmt *s = get_stmt(sh);
    if (s) g_stmts[sh] = NULL;
    pthread_mutex_unlock(&g_mu);
    if (!s) return ok_bool(0);
    return ok_bool(sqlite3_finalize(s) == SQLITE_OK);
}

/* ---------- column（0-based） ---------- */

LEAN_EXPORT lean_obj_res leanux_sqlite_column_count(int32_t sh,
                                                    lean_obj_arg w) {
    (void)w;
    sqlite3_stmt *s = get_stmt(sh);
    return ok_i32(s ? sqlite3_column_count(s) : -1);
}

/* 型別碼同 sqlite3_column_type：1 int、2 float、3 text、4 blob、5 null */
LEAN_EXPORT lean_obj_res leanux_sqlite_column_type(int32_t sh, int32_t i,
                                                   lean_obj_arg w) {
    (void)w;
    sqlite3_stmt *s = get_stmt(sh);
    if (!s) return ok_i32(5);
    return ok_i32(sqlite3_column_type(s, i));
}

LEAN_EXPORT lean_obj_res leanux_sqlite_column_name(int32_t sh, int32_t i,
                                                   lean_obj_arg w) {
    (void)w;
    sqlite3_stmt *s = get_stmt(sh);
    if (!s) return ok_str("");
    return ok_str(sqlite3_column_name(s, i));
}

LEAN_EXPORT lean_obj_res leanux_sqlite_column_int(int32_t sh, int32_t i,
                                                  lean_obj_arg w) {
    (void)w;
    sqlite3_stmt *s = get_stmt(sh);
    return ok_i64(s ? sqlite3_column_int64(s, i) : 0);
}

LEAN_EXPORT lean_obj_res leanux_sqlite_column_real(int32_t sh, int32_t i,
                                                   lean_obj_arg w) {
    (void)w;
    sqlite3_stmt *s = get_stmt(sh);
    double v = s ? sqlite3_column_double(s, i) : 0.0;
    return lean_io_result_mk_ok(lean_box_float(v));
}

LEAN_EXPORT lean_obj_res leanux_sqlite_column_text(int32_t sh, int32_t i,
                                                   lean_obj_arg w) {
    (void)w;
    sqlite3_stmt *s = get_stmt(sh);
    if (!s) return ok_str("");
    const unsigned char *t = sqlite3_column_text(s, i);
    return ok_str(t ? (const char *)t : "");
}

LEAN_EXPORT lean_obj_res leanux_sqlite_column_blob(int32_t sh, int32_t i,
                                                   lean_obj_arg w) {
    (void)w;
    sqlite3_stmt *s = get_stmt(sh);
    if (!s) return ok_bytes(NULL, 0);
    const void *p = sqlite3_column_blob(s, i);
    int n = sqlite3_column_bytes(s, i);
    return ok_bytes(p, n > 0 ? (size_t)n : 0);
}
