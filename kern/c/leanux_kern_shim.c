/* leanux_kern_shim.c — ptrace 薄層（leanux v1.3 kern/）
 * 符號前綴 leanux_kern_。x86_64 Linux。
 * 字串參數以 \x1f 分隔 argv（比照 app/Sh.lean 模式）。
 */
#define _GNU_SOURCE
#include <errno.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ptrace.h>
#include <sys/types.h>
#include <sys/user.h>
#include <sys/wait.h>
#include <unistd.h>
#include <lean/lean.h>

static char last_error[256];
static lean_obj_res ok_i32(int32_t v) { return lean_io_result_mk_ok(lean_box_uint32((uint32_t)v)); }
static lean_obj_res ok_i64(int64_t v) { return lean_io_result_mk_ok(lean_box_uint64((uint64_t)v)); }
static lean_obj_res ok_bool(int v) { return lean_io_result_mk_ok(lean_box(v ? 1 : 0)); }
static lean_obj_res ok_str(const char *s) { return lean_io_result_mk_ok(lean_mk_string(s)); }
static void set_error(const char *what) {
    snprintf(last_error, sizeof(last_error), "%s: %s", what, strerror(errno));
}

LEAN_EXPORT lean_obj_res leanux_kern_last_error(lean_obj_arg w) {
    (void)w;
    return ok_str(last_error);
}

/* fork + PTRACE_TRACEME + execvp。argv 以 \x1f 分隔。
 * 回子行程 pid，失敗 -1。子行程 exec 前先 raise(SIGSTOP)
 * 讓父行程有機會 PTRACE_SETOPTIONS。 */
LEAN_EXPORT lean_obj_res leanux_kern_spawn_traced(b_lean_obj_arg argv_joined, lean_obj_arg w) {
    (void)w;
    const char *joined = lean_string_cstr(argv_joined);
    char *buf = strdup(joined);
    if (!buf) return ok_i32(-1);
    char *argv[256];
    int argc = 0;
    char *save = NULL;
    for (char *tok = strtok_r(buf, "\x1f", &save); tok && argc < 255;
         tok = strtok_r(NULL, "\x1f", &save))
        argv[argc++] = tok;
    argv[argc] = NULL;
    if (argc == 0) { free(buf); return ok_i32(-1); }
    pid_t pid = fork();
    if (pid < 0) { set_error("fork"); free(buf); return ok_i32(-1); }
    if (pid == 0) {
        if (ptrace(PTRACE_TRACEME, 0, NULL, NULL) < 0) _exit(127);
        raise(SIGSTOP);
        execvp(argv[0], argv);
        _exit(127);
    }
    free(buf);
    return ok_i32((int32_t)pid);
}

/* fork + execvp（不追蹤，attach 測試用）。回 pid 或 -1。 */
LEAN_EXPORT lean_obj_res leanux_kern_spawn(b_lean_obj_arg argv_joined, lean_obj_arg w) {
    (void)w;
    const char *joined = lean_string_cstr(argv_joined);
    char *buf = strdup(joined);
    if (!buf) return ok_i32(-1);
    char *argv[256];
    int argc = 0;
    char *save = NULL;
    for (char *tok = strtok_r(buf, "\x1f", &save); tok && argc < 255;
         tok = strtok_r(NULL, "\x1f", &save))
        argv[argc++] = tok;
    argv[argc] = NULL;
    if (argc == 0) { free(buf); return ok_i32(-1); }
    pid_t pid = fork();
    if (pid < 0) { set_error("fork"); free(buf); return ok_i32(-1); }
    if (pid == 0) {
        execvp(argv[0], argv);
        _exit(127);
    }
    free(buf);
    return ok_i32((int32_t)pid);
}

/* waitpid(-1, __WALL) 等任一被追蹤行程。
 * 回字串 "pid status"，無子行程回 ""（ECHILD）。 */
LEAN_EXPORT lean_obj_res leanux_kern_wait_any(lean_obj_arg w) {
    (void)w;
    int status = 0;
    pid_t pid;
    do {
        pid = waitpid(-1, &status, __WALL);
    } while (pid < 0 && errno == EINTR);
    if (pid < 0) {
        if (errno != ECHILD) set_error("waitpid");
        return ok_str("");
    }
    char out[64];
    snprintf(out, sizeof(out), "%d %d", (int)pid, status);
    return ok_str(out);
}

/* waitpid(pid) 專等一個（attach 初始 stop 用）。回 status，失敗 -1。 */
LEAN_EXPORT lean_obj_res leanux_kern_wait_pid(int32_t pid, lean_obj_arg w) {
    (void)w;
    int status = 0;
    pid_t r;
    do {
        r = waitpid((pid_t)pid, &status, __WALL);
    } while (r < 0 && errno == EINTR);
    if (r < 0) { set_error("waitpid"); return ok_i32(-1); }
    return ok_i32(status);
}

LEAN_EXPORT lean_obj_res leanux_kern_attach(int32_t pid, lean_obj_arg w) {
    (void)w;
    if (ptrace(PTRACE_ATTACH, (pid_t)pid, NULL, NULL) < 0) {
        set_error("PTRACE_ATTACH");
        return ok_bool(0);
    }
    return ok_bool(1);
}

LEAN_EXPORT lean_obj_res leanux_kern_detach(int32_t pid, int32_t signo, lean_obj_arg w) {
    (void)w;
    if (ptrace(PTRACE_DETACH, (pid_t)pid, NULL, (void *)(long)signo) < 0) {
        set_error("PTRACE_DETACH");
        return ok_bool(0);
    }
    return ok_bool(1);
}

/* 設定追蹤選項：TRACESYSGOOD 必開；follow 時加 TRACEFORK/VFORK/CLONE/EXEC。 */
LEAN_EXPORT lean_obj_res leanux_kern_setoptions(int32_t pid, uint8_t follow, lean_obj_arg w) {
    (void)w;
    long opts = PTRACE_O_TRACESYSGOOD;
    if (follow)
        opts |= PTRACE_O_TRACEFORK | PTRACE_O_TRACEVFORK |
                PTRACE_O_TRACECLONE | PTRACE_O_TRACEEXEC;
    if (ptrace(PTRACE_SETOPTIONS, (pid_t)pid, NULL, (void *)opts) < 0) {
        set_error("PTRACE_SETOPTIONS");
        return ok_bool(0);
    }
    return ok_bool(1);
}

/* PTRACE_SYSCALL：跑到下一個 syscall 進/出停點，signo 為要注入的訊號。 */
LEAN_EXPORT lean_obj_res leanux_kern_syscall_cont(int32_t pid, int32_t signo, lean_obj_arg w) {
    (void)w;
    if (ptrace(PTRACE_SYSCALL, (pid_t)pid, NULL, (void *)(long)signo) < 0) {
        set_error("PTRACE_SYSCALL");
        return ok_bool(0);
    }
    return ok_bool(1);
}

/* PTRACE_CONT：自由執行（注入 signo）。 */
LEAN_EXPORT lean_obj_res leanux_kern_cont(int32_t pid, int32_t signo, lean_obj_arg w) {
    (void)w;
    if (ptrace(PTRACE_CONT, (pid_t)pid, NULL, (void *)(long)signo) < 0) {
        set_error("PTRACE_CONT");
        return ok_bool(0);
    }
    return ok_bool(1);
}

/* PTRACE_GETEVENTMSG：fork/clone 事件的新 pid。回 -1 失敗。 */
LEAN_EXPORT lean_obj_res leanux_kern_event_msg(int32_t pid, lean_obj_arg w) {
    (void)w;
    unsigned long msg = 0;
    if (ptrace(PTRACE_GETEVENTMSG, (pid_t)pid, NULL, &msg) < 0) {
        set_error("PTRACE_GETEVENTMSG");
        return ok_i64(-1);
    }
    return ok_i64((int64_t)msg);
}

/* GETREGS：回 "orig_rax rdi rsi rdx r10 r8 r9 rax rip"（十進位有號），
 * 失敗回 ""。 */
LEAN_EXPORT lean_obj_res leanux_kern_getregs(int32_t pid, lean_obj_arg w) {
    (void)w;
    struct user_regs_struct regs;
    if (ptrace(PTRACE_GETREGS, (pid_t)pid, NULL, &regs) < 0) {
        set_error("PTRACE_GETREGS");
        return ok_str("");
    }
    char out[256];
    snprintf(out, sizeof(out), "%lld %lld %lld %lld %lld %lld %lld %lld %lld",
             (long long)regs.orig_rax, (long long)regs.rdi,
             (long long)regs.rsi, (long long)regs.rdx,
             (long long)regs.r10, (long long)regs.r8,
             (long long)regs.r9, (long long)regs.rax,
             (long long)regs.rip);
    return ok_str(out);
}

/* 從 tracee 位址讀 null 結尾字串（上限 maxlen），不可讀回 ""。
 * 非 UTF-8 位元組以 \xNN 跳脫呈現（僅保留可印 ASCII 與常見跳脫）。 */
LEAN_EXPORT lean_obj_res leanux_kern_peek_string(int32_t pid, uint64_t addr, uint32_t maxlen, lean_obj_arg w) {
    (void)w;
    if (addr == 0) return ok_str("");
    char *out = malloc((size_t)maxlen * 4 + 1);
    if (!out) return ok_str("");
    size_t olen = 0;
    uint32_t done = 0;
    int stop = 0;
    while (done < maxlen && !stop) {
        errno = 0;
        long word = ptrace(PTRACE_PEEKDATA, (pid_t)pid,
                           (void *)(uintptr_t)(addr + done), NULL);
        if (word == -1 && errno != 0) break;
        for (int i = 0; i < 8 && done < maxlen; i++, done++) {
            unsigned char c = (unsigned char)(word >> (i * 8));
            if (c == 0) { stop = 1; break; }
            if (c == '\n') { memcpy(out + olen, "\\n", 2); olen += 2; }
            else if (c == '\t') { memcpy(out + olen, "\\t", 2); olen += 2; }
            else if (c == '"') { memcpy(out + olen, "\\\"", 2); olen += 2; }
            else if (c == '\\') { memcpy(out + olen, "\\\\", 2); olen += 2; }
            else if (c >= 0x20 && c < 0x7f) out[olen++] = (char)c;
            else olen += (size_t)snprintf(out + olen, 5, "\\x%02x", c);
        }
    }
    out[olen] = '\0';
    lean_obj_res r = ok_str(out);
    free(out);
    return r;
}

/* 從 tracee 位址讀固定長度緩衝（write/read 的 buf 預覽），跳脫同上。 */
LEAN_EXPORT lean_obj_res leanux_kern_peek_bytes(int32_t pid, uint64_t addr, uint32_t len, lean_obj_arg w) {
    (void)w;
    if (addr == 0 || len == 0) return ok_str("");
    if (len > 256) len = 256;
    char *out = malloc((size_t)len * 4 + 1);
    if (!out) return ok_str("");
    size_t olen = 0;
    uint32_t done = 0;
    while (done < len) {
        errno = 0;
        long word = ptrace(PTRACE_PEEKDATA, (pid_t)pid,
                           (void *)(uintptr_t)(addr + done), NULL);
        if (word == -1 && errno != 0) break;
        for (int i = 0; i < 8 && done < len; i++, done++) {
            unsigned char c = (unsigned char)(word >> (i * 8));
            if (c == '\n') { memcpy(out + olen, "\\n", 2); olen += 2; }
            else if (c == '\t') { memcpy(out + olen, "\\t", 2); olen += 2; }
            else if (c == '"') { memcpy(out + olen, "\\\"", 2); olen += 2; }
            else if (c == '\\') { memcpy(out + olen, "\\\\", 2); olen += 2; }
            else if (c >= 0x20 && c < 0x7f) out[olen++] = (char)c;
            else olen += (size_t)snprintf(out + olen, 5, "\\x%02x", c);
        }
    }
    out[olen] = '\0';
    lean_obj_res r = ok_str(out);
    free(out);
    return r;
}

/* 從 tracee 位址讀原始 bytes（struct 解碼用，上限 4096）。
 * PEEKDATA 失敗處截斷，回實際讀到的前綴（可能為空）。 */
LEAN_EXPORT lean_obj_res leanux_kern_peek_raw(int32_t pid, uint64_t addr,
                                              uint32_t len, lean_obj_arg w) {
    (void)w;
    if (addr == 0 || len == 0) {
        lean_obj_res a = lean_alloc_sarray(1, 0, 0);
        return lean_io_result_mk_ok(a);
    }
    if (len > 4096) len = 4096;
    uint8_t *buf = malloc(len);
    if (!buf) {
        lean_obj_res a = lean_alloc_sarray(1, 0, 0);
        return lean_io_result_mk_ok(a);
    }
    uint32_t done = 0;
    while (done < len) {
        errno = 0;
        long word = ptrace(PTRACE_PEEKDATA, (pid_t)pid,
                           (void *)(uintptr_t)(addr + done), NULL);
        if (word == -1 && errno != 0) break;
        uint32_t chunk = len - done < 8 ? len - done : 8;
        memcpy(buf + done, &word, chunk);
        done += chunk;
    }
    lean_obj_res a = lean_alloc_sarray(1, done, done);
    if (done) memcpy(lean_sarray_cptr(a), buf, done);
    free(buf);
    return lean_io_result_mk_ok(a);
}

LEAN_EXPORT lean_obj_res leanux_kern_getpid(lean_obj_arg w) {
    (void)w; return ok_i32((int32_t)getpid()); }

LEAN_EXPORT lean_obj_res leanux_kern_kill(int32_t pid, int32_t signo, lean_obj_arg w) {
    (void)w;
    return ok_bool(kill((pid_t)pid, signo) == 0);
}
