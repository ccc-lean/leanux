# Kern.Fuse — FUSE 檔案系統（v1.3）

用 Lean 邏輯實作檔案系統，FUSE（libfuse3 high-level API）只是傳輸。

## 架構

- **邏輯層** `kern/Kern/Fuse.lean`：`MemFS` 純函數檔案系統
  （目錄樹/檔案內容；create/mkdir/unlink/rmdir/rename/truncate/read/write/
  readdir/getattr，錯誤以 `FsError`→errno 表示），含定理
  （`lookupNode_nil`、`read_beyond`、樣本定理）。
- **傳輸層** `kern/c/leanux_fuse_shim.c`：fuse_operations 每個 callback
  轉呼叫 Lean `@[export]` 函數；回應協定 `"ok ..."`/`"err <errno>"`，
  read/write 資料 hex 編碼。掛載單執行緒（`-s`）確保 Lean runtime 安全。
- **proc 映射**：`mount fs mp procMap` 的 procMap（虛擬路徑→真實檔案）
  在 getattr/read 時即時重讀真實檔，做出 live procfs；寫入被拒（EPERM）。

## 範例

`kern/examples/FuseProc.lean`：掛載後有 uptime/meminfo/version/loadavg/
cpuinfo（live /proc）與可寫 hello.txt（記憶體 FS）。

```lean
import Kern.Fuse
open Kern.Fuse
def main : IO UInt32 := do
  let fs : MemFS := { root := .dir [("hello.txt", .file "hi\n".toUTF8)] }
  let rc ← mount fs "/mnt/myfs" [("/uptime", "/proc/uptime")]
  return rc.toUInt32
```

## 測試

`sh kern/tests/run-fuse.sh`：邏輯層 14 項 + callback 層 10 項 = 24/24。
連結需 libfuse3（`libfuse3-dev`）；leanc sysroot glibc 較舊，
run script 以完整路徑 + `--allow-shlib-undefined` 連結。

## 環境限制（誠實標示）

**VM 無 `/dev/fuse` 裝置，實際掛載未驗證。** 邏輯層與 callback 協定
已全測，shim 編譯連結成功，範例程式正確偵測裝置缺失並報錯退出。

實機驗證步驟（有 /dev/fuse 的 Linux）：
1. `sudo apt install libfuse3-dev fuse3`，確認 `ls /dev/fuse`
2. `sh kern/tests/run-fuse.sh`（建置 fuseproc）
3. `mkdir -p /tmp/mnt && ./kern/build/fuseproc /tmp/mnt &`
4. `ls /tmp/mnt; cat /tmp/mnt/uptime; echo test > /tmp/mnt/new.txt; cat /tmp/mnt/new.txt`
5. `fusermount3 -u /tmp/mnt`

## 限制

- 單執行緒掛載；無 symlink/hardlink/xattr/權限模型（固定 0644/0755）
- 檔案內容全在記憶體；proc 映射只讀
- hex 編碼傳輸（正確性優先，非效能路徑）

## 父層整合需求

- lakefile：`fuseShimO` target（跑 `sh kern/build-fuse.sh`，產物
  `kern/build/leanux_fuse_shim.o`）+ leanux exe moreLinkObjs 加入，
  連結參數需 libfuse3 完整路徑與 `-Wl,--allow-shlib-undefined`
  （或系統 cc 連結時 `-lfuse3`）
- `kern/Kern.lean` 加 `import Kern.Fuse`
- `.gitignore` 加 `kern/build/`
