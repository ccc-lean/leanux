/* leanux lean-sh C shim：pipeline 執行（fork/exec + pipe + redirect dup2）。
 * 編碼（Lean 端 Sh.encodePipeline 產生，控制字元不可出現在參數中）：
 *   payload  = stage (\x02 stage)*
 *   stage    = arg (\x1f arg)* [\x03 redirect (\x1e redirect)*]
 *   redirect = kind \x1f file，kind ∈ out|append|in|err|errappend|dup21|dup12|outerr|appenderr
 * 回傳 ByteArray：前 4 bytes LE = exit code（背景時為最後一段 pid，
 * 訊號結束 128+sig，exec 失敗 127）；capture 時其後為最後一段 stdout。
 */
#define _GNU_SOURCE
#include <lean/lean.h>
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <unistd.h>

static lean_obj_res ok_i32(int32_t v) { return lean_io_result_mk_ok(lean_box_uint32((uint32_t)v)); }
static lean_obj_res ok_bool(int v) { return lean_io_result_mk_ok(lean_box(v ? 1 : 0)); }
static lean_obj_res ok_str(const char* s) { return lean_io_result_mk_ok(lean_mk_string(s)); }
static lean_obj_res ok_code(int code, const uint8_t* extra, size_t n) {
  lean_obj_res a = lean_alloc_sarray(1, 4 + n, 4 + n);
  uint8_t* p = lean_sarray_cptr(a);
  p[0] = code & 0xff; p[1] = (code >> 8) & 0xff;
  p[2] = (code >> 16) & 0xff; p[3] = (code >> 24) & 0xff;
  if (n) memcpy(p + 4, extra, n);
  return lean_io_result_mk_ok(a);
}

#define MAX_STAGES 64
#define MAX_ARGS 256
#define MAX_REDIRS 16

typedef struct { char* kind; char* file; } Redir;
typedef struct { char* argv[MAX_ARGS + 1]; int argc; Redir redirs[MAX_REDIRS]; int nredir; } Stage;

/* 就地切分 buf（會改寫分隔字元為 '\0'），回 stage 數，失敗 -1。 */
static int parse_payload(char* buf, Stage* stages) {
  int ns = 0;
  char* stageStart = buf;
  for (char* p = buf;; p++) {
    if (*p == '\x02' || *p == '\0') {
      int last = (*p == '\0');
      *p = '\0';
      if (ns >= MAX_STAGES) return -1;
      Stage* st = &stages[ns];
      st->argc = 0; st->nredir = 0;
      /* 切 redirect 區 */
      char* redirPart = strchr(stageStart, '\x03');
      if (redirPart) *redirPart++ = '\0';
      /* argv 以 \x1f 切 */
      if (*stageStart) {
        char* a = stageStart;
        for (char* q = stageStart;; q++) {
          if (*q == '\x1f' || *q == '\0') {
            int end = (*q == '\0');
            *q = '\0';
            if (st->argc >= MAX_ARGS) return -1;
            st->argv[st->argc++] = a;
            if (end) break;
            a = q + 1;
          }
        }
      }
      st->argv[st->argc] = NULL;
      if (redirPart && *redirPart) {
        char* r = redirPart;
        for (char* q = redirPart;; q++) {
          if (*q == '\x1e' || *q == '\0') {
            int end = (*q == '\0');
            *q = '\0';
            char* sep = strchr(r, '\x1f');
            if (!sep || st->nredir >= MAX_REDIRS) return -1;
            *sep = '\0';
            st->redirs[st->nredir].kind = r;
            st->redirs[st->nredir].file = sep + 1;
            st->nredir++;
            if (end) break;
            r = q + 1;
          }
        }
      }
      ns++;
      if (last) break;
      stageStart = p + 1;
    }
  }
  return ns;
}

static int apply_redirs(Stage* st) {
  for (int i = 0; i < st->nredir; i++) {
    const char* k = st->redirs[i].kind;
    const char* f = st->redirs[i].file;
    int fd, target;
    if (!strcmp(k, "out")) { fd = open(f, O_WRONLY | O_CREAT | O_TRUNC, 0644); target = 1; }
    else if (!strcmp(k, "append")) { fd = open(f, O_WRONLY | O_CREAT | O_APPEND, 0644); target = 1; }
    else if (!strcmp(k, "in")) { fd = open(f, O_RDONLY); target = 0; }
    else if (!strcmp(k, "err")) { fd = open(f, O_WRONLY | O_CREAT | O_TRUNC, 0644); target = 2; }
    else if (!strcmp(k, "errappend")) { fd = open(f, O_WRONLY | O_CREAT | O_APPEND, 0644); target = 2; }
    else if (!strcmp(k, "dup21")) { dup2(1, 2); continue; }
    else if (!strcmp(k, "dup12")) { dup2(2, 1); continue; }
    else if (!strcmp(k, "dup11") || !strcmp(k, "dup22")) { continue; }
    else if (!strcmp(k, "outerr") || !strcmp(k, "appenderr")) {
      fd = open(f, O_WRONLY | O_CREAT | (!strcmp(k, "outerr") ? O_TRUNC : O_APPEND), 0644);
      if (fd < 0) { fprintf(stderr, "lean-sh: %s: %s\n", f, strerror(errno)); return -1; }
      dup2(fd, 1); dup2(fd, 2); close(fd); continue;
    }
    else return -1;
    if (fd < 0) {
      fprintf(stderr, "lean-sh: %s: %s\n", f, strerror(errno));
      return -1;
    }
    dup2(fd, target);
    close(fd);
  }
  return 0;
}

LEAN_EXPORT lean_obj_res leanux_sh_run_pipeline(lean_obj_arg payload, uint8_t background,
                                                uint8_t capture, lean_obj_arg w) {
  (void)w;
  size_t n = lean_sarray_size(payload);
  char* buf = (char*)malloc(n + 1);
  if (!buf) return ok_code(127, NULL, 0);
  memcpy(buf, lean_sarray_cptr(payload), n);
  buf[n] = '\0';
  Stage* stages = (Stage*)calloc(MAX_STAGES, sizeof(Stage));
  int ns = parse_payload(buf, stages);
  if (ns <= 0) { free(stages); free(buf); return ok_code(127, NULL, 0); }

  int capfd[2] = {-1, -1};
  if (capture && pipe(capfd) != 0) { capfd[0] = capfd[1] = -1; }

  pid_t pids[MAX_STAGES];
  int prevRead = -1;
  for (int i = 0; i < ns; i++) {
    int pipefd[2] = {-1, -1};
    if (i + 1 < ns && pipe(pipefd) != 0) { pipefd[0] = pipefd[1] = -1; }
    pid_t pid = fork();
    if (pid == 0) {
      signal(SIGINT, SIG_DFL);
      signal(SIGPIPE, SIG_DFL);
      if (prevRead >= 0) { dup2(prevRead, 0); close(prevRead); }
      if (pipefd[1] >= 0) { dup2(pipefd[1], 1); close(pipefd[0]); close(pipefd[1]); }
      else if (capture && capfd[1] >= 0) { dup2(capfd[1], 1); }
      if (capfd[0] >= 0) close(capfd[0]);
      if (capfd[1] >= 0) close(capfd[1]);
      if (apply_redirs(&stages[i]) != 0) _exit(1);
      if (stages[i].argc == 0) _exit(0);
      execvp(stages[i].argv[0], stages[i].argv);
      fprintf(stderr, "lean-sh: %s: command not found\n", stages[i].argv[0]);
      _exit(127);
    }
    pids[i] = pid;
    if (prevRead >= 0) close(prevRead);
    if (pipefd[1] >= 0) close(pipefd[1]);
    prevRead = pipefd[0];
  }
  if (prevRead >= 0) close(prevRead);
  free(stages);

  if (background) {
    if (capfd[0] >= 0) close(capfd[0]);
    if (capfd[1] >= 0) close(capfd[1]);
    int lastPid = (int)pids[ns - 1];
    free(buf);
    return ok_code(lastPid, NULL, 0);
  }

  uint8_t* out = NULL; size_t outLen = 0, outCap = 0;
  if (capture && capfd[0] >= 0) {
    close(capfd[1]);
    uint8_t chunk[8192]; ssize_t r;
    while ((r = read(capfd[0], chunk, sizeof(chunk))) > 0) {
      if (outLen + (size_t)r > outCap) {
        outCap = (outLen + (size_t)r) * 2 + 8192;
        out = (uint8_t*)realloc(out, outCap);
      }
      memcpy(out + outLen, chunk, (size_t)r); outLen += (size_t)r;
    }
    close(capfd[0]);
  } else if (capfd[0] >= 0) { close(capfd[0]); close(capfd[1]); }

  int lastCode = 127;
  for (int i = 0; i < ns; i++) {
    int status = 0;
    while (waitpid(pids[i], &status, 0) < 0 && errno == EINTR) {}
    if (i == ns - 1) {
      if (WIFEXITED(status)) lastCode = WEXITSTATUS(status);
      else if (WIFSIGNALED(status)) lastCode = 128 + WTERMSIG(status);
    }
  }
  free(buf);
  lean_obj_res res = ok_code(lastCode, out, outLen);
  free(out);
  return res;
}

LEAN_EXPORT lean_obj_res leanux_sh_waitpid(int32_t pid, lean_obj_arg w) {
  (void)w;
  int status = 0;
  while (waitpid((pid_t)pid, &status, 0) < 0) {
    if (errno == EINTR) continue;
    return ok_i32(127);
  }
  if (WIFEXITED(status)) return ok_i32(WEXITSTATUS(status));
  if (WIFSIGNALED(status)) return ok_i32(128 + WTERMSIG(status));
  return ok_i32(127);
}

LEAN_EXPORT lean_obj_res leanux_sh_chdir(lean_obj_arg path, lean_obj_arg w) {
  (void)w;
  return ok_bool(chdir(lean_string_cstr(path)) == 0);
}
LEAN_EXPORT lean_obj_res leanux_sh_setenv(lean_obj_arg name, lean_obj_arg val, lean_obj_arg w) {
  (void)w;
  return ok_bool(setenv(lean_string_cstr(name), lean_string_cstr(val), 1) == 0);
}
LEAN_EXPORT lean_obj_res leanux_sh_getcwd(lean_obj_arg w) {
  (void)w;
  char buf[4096];
  if (!getcwd(buf, sizeof(buf))) return ok_str("");
  return ok_str(buf);
}
LEAN_EXPORT lean_obj_res leanux_sh_isatty_stdin(lean_obj_arg w) {
  (void)w;
  return ok_bool(isatty(0));
}
LEAN_EXPORT lean_obj_res leanux_sh_getpid(lean_obj_arg w) {
  (void)w;
  return ok_i32((int32_t)getpid());
}

/* v0.7 job control：非阻塞回收（-1=仍在跑，否則 exit code）、送訊號、unsetenv */
LEAN_EXPORT lean_obj_res leanux_sh_waitpid_nohang(int32_t pid, lean_obj_arg w) {
  (void)w;
  int status = 0;
  pid_t r;
  do { r = waitpid((pid_t)pid, &status, WNOHANG); } while (r < 0 && errno == EINTR);
  if (r == 0) return ok_i32(-1);
  if (r < 0) return ok_i32(127);
  if (WIFEXITED(status)) return ok_i32(WEXITSTATUS(status));
  if (WIFSIGNALED(status)) return ok_i32(128 + WTERMSIG(status));
  return ok_i32(127);
}
LEAN_EXPORT lean_obj_res leanux_sh_kill(int32_t pid, int32_t sig, lean_obj_arg w) {
  (void)w;
  return ok_bool(kill((pid_t)pid, (int)sig) == 0);
}
LEAN_EXPORT lean_obj_res leanux_sh_unsetenv(lean_obj_arg name, lean_obj_arg w) {
  (void)w;
  return ok_bool(unsetenv(lean_string_cstr(name)) == 0);
}
