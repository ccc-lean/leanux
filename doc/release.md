# leanux 發布流程

## GitHub repo 建立（需使用者帳號操作）

以下步驟需要 repo 擁有者（ccc-lean）本人帳號，Muse 無法代行：

1. 在 GitHub 建立 repository：`ccc-lean/leanux`（建議 public、不要勾選
   產生 README/LICENSE，避免與現有檔案衝突）。
2. 本機（Mac 或 VM）設定 remote 並推送：

   ```sh
   cd leanux
   git remote add origin git@github.com:ccc-lean/leanux.git
   git push -u origin main
   ```

3. 推送後 `.github/workflows/ci.yml` 會自動在 Ubuntu runner 上
   安裝 Lean 4.36.0、libssl-dev，跑 `lake build` 與各層 check，
   並上傳 `leanux`/`lean-sh` artifact。
4. （可選）在 repo Settings → Pages 啟用文件網站（文件產生器完成後）。

## CI

- 觸發：push 到 `main`、pull request、手動 workflow_dispatch。
- 必過：`lake build`、執行檔建置、15 個層 check script
  （sys/fs/net/tools/tty/web/ipc/app/srv/svc）。
- best-effort（`continue-on-error`）：
  - `srv/tests/run-uring.sh`：io_uring 需無 seccomp 限制的環境。
  - `srv/tests/run-perf.sh`：多 worker/splice + benchmark，受 runner 負載影響。
- artifact：`leanux-linux-x86_64`（leanux + lean-sh 執行檔）。

## Release 流程

1. 更新 `lakefile.lean` 的 package version，commit。
2. 打 tag 並推送：

   ```sh
   git tag v0.8.0
   git push origin v0.8.0
   ```

3. 產生發行產物：

   ```sh
   sh packaging/build-deb.sh   # packaging/dist/leanux_<version>_<arch>.deb
   sh packaging/release.sh     # packaging/dist/leanux-<version>-src.tar.gz + .sha256
   ```

4. 在 GitHub 建立 Release（需使用者帳號操作），上傳 .deb、tarball 與
   .sha256 校驗檔，附上該版重點與已知限制。

## .deb 安裝（使用者端）

```sh
sudo dpkg -i leanux_0.8.0_amd64.deb   # 依賴 libssl3、libc6
leanux --help
lean-sh -c 'echo hello | tr a-z A-Z'
```

安裝位置：`/usr/local/bin/leanux`、`/usr/local/bin/lean-sh`，
文件在 `/usr/share/doc/leanux/`。

## io_uring 實機驗證

io_uring shim 已編譯連結，但開發 VM 的 seccomp 擋 `io_uring_setup`
（EPERM），尚未 runtime 驗證。請在一般 Linux 機器（無 seccomp 限制、
kernel ≥ 5.6）上執行：

```sh
cd leanux
sh srv/tests/run-uring.sh
```

全部 check 通過後，才能在 README/roadmap 宣稱 io_uring 支援；
若失敗，請附上 kernel 版本與 `cat /proc/sys/kernel/io_uring_disabled`
的輸出回報。
