# Fs — Linux 檔案系統層（leanux v0.2）

薄 C shim（`c/leanux_fs_shim.c`，符號前綴 `leanux_fs_`）+ Lean FFI 包裝。
建置：`sh fs/build.sh`（產 `build/leanux_fs_shim.o`）。
測試：`sh fs/tests/run.sh`（獨立編譯 Fs 模組 + FsCheck + shim.o 連結成
執行檔跑，23 項檢查；`lean --run` 直譯器找不到 @[extern] 原生實作，
故不用 --run。lakefile 整合 Fs lib 後 run.sh 可改走 lake build）。

## API

- `Fs.Stat`：`stat` / `lstat` → `FileInfo`（mode/size/mtime 秒+奈秒/
  uid/gid/nlink/ino/dev；`fileType`/`isDir`/`isFile`/`isSymlink`）、
  `permString : UInt32 → String`（"rwxrwxrwx"，附長度與實例定理）、
  `FileInfo.modeString`（ls -l 風格十字元）、`chmod`、`existsPath`、
  `readlink` / `symlink`、`mkdir` / `rmdir` / `unlink` / `rename`。
  失敗擲 IO 例外，訊息含 errno（`Fs.lastError`）。
- `Fs.Watch`：inotify。`Watch.init` → `Watcher`，
  `addWatch path (mask := IN_ALL_EVENTS)` 回 wd，
  `readEvents timeoutMs` 回 `List Event`（wd/mask/cookie/name；
  `Event.has IN_CREATE` 等、`maskNames` 顯示用）、`rmWatch`、`close`。
  原始事件位元組由 shim 回傳，`parseEvents` 純函數解析
  struct inotify_event（可單元測試）。
- `Fs.Walk`：`walk root maxDepth` 遞迴遍歷（不跟隨 symlink 目錄，
  讀不到的目錄跳過）、`globMatch pat s` 簡化 glob（`*` 任意長、
  `?` 單字元，純函數附定理）、`globWalk dir pat`。
- `Fs.Xattr`：`get` / `set` / `list` / `remove`（ByteArray）與
  `getString` / `setString`；`XATTR_CREATE` / `XATTR_REPLACE` flags。

## 限制

- Linux-only（inotify、xattr、mode 位元皆 Linux 語意）。
- glob 簡化版：`*` 跨越 `/`，無 `[...]` 字元類別、無 `**` 路徑語意。
- xattr 支援度依檔案系統而異（tmpfs 支援 user.*；不支援時擲
  ENOTSUP 例外，呼叫端優雅跳過，FsCheck 即如此處理）。
- inotify 一次 read 最多 64KB 事件；佇列溢出以 IN_Q_OVERFLOW 事件通知，
  不自動重建 watch。遞迴監看需自行對每個子目錄 addWatch。
- 錯誤訊息經 static last_error 緩衝，非執行緒安全（單執行緒使用）。
- walk 為 partial def（目錄深度靠 maxDepth 與不跟隨 symlink 防迴圈）。
