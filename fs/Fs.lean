import Fs.Stat
import Fs.Watch
import Fs.Walk
import Fs.Xattr

/-! # Fs：Linux 檔案系統層（leanux v0.2）

- `Fs.Stat`：stat/lstat（FileInfo、權限位元解碼 rwxrwxrwx）、chmod、
  readlink/symlink、mkdir/rmdir/unlink/rename。
- `Fs.Watch`：inotify 事件監看（watch/readEvents，事件解析為純函數）。
- `Fs.Walk`：遞迴遍歷（不跟隨 symlink 目錄）、簡化 glob（`*`/`?`）。
- `Fs.Xattr`：extended attributes get/set/list/remove。

底層 C shim：fs/c/leanux_fs_shim.c，建置 `sh fs/build.sh`。
-/
