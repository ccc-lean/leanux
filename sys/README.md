# Sys — Linux syscall 薄層（leanux v0.1）

薄 C shim（`c/leanux_sys_shim.c`，符號前綴 `leanux_sys_`）+ Lean FFI 包裝。
建置：`sh sys/build.sh`（產 `build/leanux_sys_shim.o`，由 lakefile 的
`sysShimO` target 連結進執行檔）。測試：`sh sys/tests/run.sh`
（編譯 SysCheck + Sys IR C 碼 + shim.o 連結成執行檔跑；
`lean --run` 直譯器找不到 @[extern] 原生實作，故不用 --run）。

## API

- `Sys.Process`：`spawn : Array String → IO UInt32`（fork+execvp+wait，
  argv[0] 以 PATH 搜尋；訊號結束回 128+sig，exec 失敗回 127）、
  `spawnCapture` / `spawnCaptureStr`（擷取 stdout，stderr 繼承）、
  `getpid` / `getppid`
- `Sys.Signal`：訊號常數表（SIGHUP…SIGTSTP）、`name`、`kill pid sig`
  （sig=0 只檢查存在；失敗擲 IO 例外含 errno 訊息）
- `Sys.Fd`：`pipe`、`openFd`（Linux O_* flags 常數）、`read`（EOF 回空）、
  `writeAll`（處理 partial write）、`close`、`dup2`、`poll`（單 fd）
- `Sys.Env`：`getuid` / `getgid`、`uname`、`sysconf`
  （CLK_TCK/PAGESIZE/NPROCESSORS_ONLN 等）、`statvfs`（df 底層）；
  環境變數用 Lean 內建 `IO.getEnv`

## 限制

- Linux-only（flags/訊號編號為 Linux 值；x86_64/aarch64 通用）。
- spawn 不支援 stdin 餵入、cwd/env 覆寫、逾時（v0.2 事件層再補）。
- poll 只支援單一 fd；多 fd 事件迴圈在 v0.2 epoll。
- 錯誤訊息經 static last_error 緩衝，非執行緒安全（單執行緒使用）。
- spawnCapture 全部 stdout 讀進記憶體，不適合無限輸出。
