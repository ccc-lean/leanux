# leanux tools — coreutils 風格工具（v0.1 + v0.2 第二批 + v0.7 第三批）

multi-call 入口（busybox 風格）：

```sh
lake build leanux
.lake/build/bin/leanux <子命令> [args]   # 完整清單見 --help
.lake/build/bin/leanux --help
```

| 子命令 | 行為 | 對照 |
|---|---|---|
| `cat [檔案...]` | 印檔案，無檔案/`-` 讀 stdin | GNU cat 基本 |
| `wc [-l\|-w\|-c] [檔案...]` | 行/字/byte 計數，多檔附 total | GNU wc |
| `head [-n N\|-N] [檔案]` | 前 N 行（預設 10） | GNU head |
| `tail [-n N\|-N] [檔案]` | 後 N 行（預設 10） | GNU tail |
| `ls [-la] [目錄]` | 一行一名、排序；`-l` 印類型+大小+名 | GNU ls 子集 |
| `ps` | pid + comm（直接讀 /proc） | procps ps 子集 |
| `free` | total/used/free/buff-cache/available，KiB（讀 /proc/meminfo） | procps free |
| `df [-h] [路徑...]` | 磁碟用量（Sys.Env.statvfs） | GNU df 子集 |
| `grep [-ni] PATTERN [檔案...]` | 子字串搜尋（非 regex）；多檔加檔名前綴；有匹配 exit 0、無 exit 1、錯誤 exit 2 | GNU grep 子集 |
| `sort [-rn] [檔案]` | 字典序/數值序排序，可反轉 | GNU sort 子集 |
| `uniq [-c] [檔案]` | 相鄰去重，`-c` 附計數 | GNU uniq |
| `du [-h] [路徑...]` | 遞迴加總 apparent size（目錄本身不計、不跟隨 symlink） | GNU du -sb / -sh |
| `find [路徑] [-name GLOB] [-type f\|d\|l] [-size SPEC] [-mtime SPEC] [-maxdepth N]` | 遞迴搜尋（不跟隨 symlink 目錄） | GNU find 子集 |
| `xargs [-n N] [-I REPL] [命令...]` | stdin 切詞（引號子集）組 argv 執行，預設 echo | GNU xargs 子集 |
| `tee [-a] [檔案...]` | stdin 同時寫 stdout 與檔案 | GNU tee |
| `cut (-d D -f LIST \| -c LIST) [-s] [檔案...]` | 欄位/字元擷取，LIST 如 `1,3-5` | GNU cut |
| `tr [-ds] SET1 [SET2]` | 字元轉換/刪除/壓縮，支援 `a-z`、`[:upper:]`、`\n` 等 | GNU tr 子集 |
| `paste [-d D] [-s] [檔案...]` | 逐行併排 / 串列併行 | GNU paste |
| `seq [-s SEP] [-w] [FIRST [STEP]] LAST` | 整數序列 | GNU seq 子集 |
| `yes [字串] [--count N]` | 重複印行，預設上限 1000000 行 | GNU yes（加安全上限） |
| `env [VAR=VAL...] [命令...]` / `printenv [VAR]` | 環境變數列印/帶變數執行 | GNU env/printenv 子集 |
| `date [-u] [-d @EPOCH] [+FORMAT]` | UTC 時間格式化（%Y %m %d %H %M %S %a %A %b %B %j %p %F %T %s 等） | GNU date 子集 |
| `stat [-c FORMAT] 檔案...` | 大小/權限/mtime（%n %s %a %A %F %Y %u %g） | GNU stat 子集 |
| `file 檔案...` | magic 判定：ELF/PNG/JPEG/PDF/zip/gzip/bzip2/xz/GIF/script/文字 | file(1) 子集 |
| `md5sum` / `sha256sum [檔案...]` | 純 Lean MD5/SHA-256 | coreutils |
| `base64 [-d] [-w N] [檔案]` | base64 編解碼（預設 76 欄包裝） | GNU base64 |
| `hexdump [-C] [檔案]` | canonical hex+ASCII | hexdump -C |
| `diff [-u] [--label A] [--label B] 檔1 檔2` | LCS unified diff，exit 0/1/2 | GNU diff -u 子集 |
| `patch 原檔 [patch檔]` | 套用 unified diff 寫回原檔（預設 patch 讀 stdin） | GNU patch 子集 |

未知子命令 exit 2；檔案錯誤 exit 1 並印 stderr。

## 實作說明

- 純函數核心在 `Tools/Wc.lean`（countLines/countWords/countBytes + 定理）、
  `Tools/Text.lean`（takeLines/dropLines）、
  `Tools/Sort.lean`（sortLines/uniqCounts/grepLines + 定理：
  sortLines_length、uniqCounts_length_le、uniqLines_length_le）、
  `Tools/Hash.lean`（純 Lean SHA-256/MD5 + 已知向量定理）、
  `Tools/Encode.lean`（base64/hexdump -C/file magic + 定理）、
  `Tools/Extra.lean`（cut/tr/paste/seq/date 格式化/LCS diff/patch/xargs 切詞/
  find 條件解析 + 定理）；CLI 在 `Main.lean`，find/stat 接 Fs 層。
- ps/free 接 Proc 層解析 /proc，df 接 Sys.Env.statvfs；grep/sort/uniq/du
  為純 Lean + 標準 IO（du 用 FilePath symlinkMetadata 遞迴）。

## 與 GNU 的差異（誠實註明）

- `wc` 輸出不做欄寬 padding（GNU 會對齊），數字本身一致。
- `head`/`tail` 只支援一個檔案（GNU 多檔印 `==> 檔名 <==` 標頭）；
  最後一行無換行時輸出會補換行。
- `ls -l` 只印類型字元（d/l/-）、byte 大小、名稱；
  無權限字串、owner、時間欄位。排序為 byte 序（GNU 依 locale）。
- `ps` 只印 PID COMM 兩欄（comm 為 /proc/<pid>/comm，截斷 15 字元，
  與 procps 預設欄位不同）。
- `free` used = total - available、buff/cache = buffers + cached + SReclaimable、shared = Shmem（procps 公式，實測對齊），
  欄寬未對齊；單位 KiB（procps 預設亦 KiB）。
- `df` 欄位為 statvfs 計算，Filesystem 欄固定印 `leanux`（非裝置名），欄寬未對齊。
- `grep` 是**子字串**比對，不是 regex（GNU 預設 BRE，`.`/`*` 等不具特殊意義）；
  `-i` 只折 ASCII 大小寫。無 `-r/-v/-c/-E` 等選項。
- `sort -n` 只取行首整數（GNU 含小數與千分位）；排序為 byte 序（GNU 依 locale，
  對照時需 `LC_ALL=C`）。只支援一個檔案。
- `uniq -c` 計數不做欄寬 padding（GNU 右對齊 7 欄），數字一致。
- `du` 預設印 byte 總數（對照 `du -sb`，非 GNU 預設 KiB 區塊數）；
  `-h` 為 1024 進位整數單位（無小數，GNU 有一位小數）。
  硬連結重複計數（GNU du 預設去重）；無權限目錄會直接錯誤 exit 1。

- `find` 只支援 -name/-type/-size/-mtime/-maxdepth/-print（無 -exec/-delete/
  -path/-regex/邏輯運算）；輸出順序為遍歷序（GNU 依目錄項序，皆未排序）。
  -size 預設單位 512 byte 區塊（同 GNU）；-mtime 以 24h 截斷（同 GNU）。
- `xargs` 無 -0/-P/-t；切詞支援單/雙引號與反斜線子集；-I 以整行代入。
- `seq` 只支援整數（GNU 支援浮點與 -f 格式）。
- `yes` 預設上限 1000000 行後結束（GNU 無限）；--count 調整。
- `date` 以 UTC 計算（不讀 TZ/localtime；-u 為 no-op）；-d 只支援 @EPOCH。
- `stat -c` 只支援 %n %s %a %A %F %Y %u %g（%a 八進位，同 GNU）。
- `file` 只判 magic 子集，描述文字為簡化版（非 file(1) 完整輸出）。
- `diff` 標頭無時間戳（GNU 無 --label 時附 mtime）；LCS 演算法，
  hunk 切分可能與 GNU Myers 在複雜案例不同；無二進位檔偵測。
- `patch` 只支援 unified 格式、單檔、無 -p 路徑剝除/模糊比對（fuzz）；
  context 必須完全吻合，結尾自動補換行。
- `tr` 集合不支援 [=c=] 等價類與八進位跳脫；以字元（非 byte）處理。
- `cut -c` 以字元計（GNU 在多 byte locale 下亦以字元計，C locale 以 byte 計）。

## 測試

```sh
lake env lean --run tools/tests/ToolsCheck.lean   # 純函數固定樣本（57 項）
sh tools/tests/run.sh                             # GNU 對照（44 項，需先 lake build leanux）
```

## 第四批（v0.9）

| 子命令 | 行為 | 對照 |
|---|---|---|
| `grep -E` / `egrep [-ni] PATTERN [檔案...]` | 純 Lean regex（ERE 子集：`. * + ? {m,n} \| () [] ^ $`、POSIX 類、`\d\w\s`；位置集合匹配無指數回溯） | GNU grep -E |
| `sed [-n] [-e SCRIPT] SCRIPT [檔案...]` | `s///[g]`（& 展開）、`p`、`d`、行址 N/N,M/$/`/regex/`/!、`；` 多命令 | GNU sed 子集 |
| `awk [-F SEP] PROG [檔案...]` | pattern：`/re/`、`$N == "s"`、`$N ~ /re/`、`NR == n`；action：`print [$N,$NF,NR,"字面",...]` | GNU awk 子集 |
| `tar -c\|-t\|-x [-z] -f ARCHIVE [路徑...]` | ustar 純 Lean 建立/列出/解開（路徑穿越防護）；`-C DIR` 解開目錄 | GNU tar 互通 |
| `gzip [-c] [檔案]` / `gunzip [-c] [檔案]` | 純 Lean：壓縮為 DEFLATE stored（合法但不縮小）、解壓完整 inflate（fixed/dynamic Huffman） | GNU gzip 互通 |
| `curl [-X M] [-H H] [-d D] [-o F] [-i] URL` | HTTP/1.1 client（chunked 解碼子集）；https 未支援 | curl 子集 |
| `nc [-l -p PORT] [host port]` | TCP client/server（stdin 送出後讀回應至 EOF） | nc 子集 |
| `ss [-l]` | TCP 連線表（/proc/net/tcp{,6}） | iproute2 ss 子集 |
| `ip addr\|route\|link` | Net.Netlink 介面/位址/路由（route 為 IPv4 main table） | iproute2 ip 子集 |
| `systemctl ARGS...` | 轉呼叫系統 systemctl（--no-pager --no-legend） | systemd |
| `journalctl [-n N] [-u UNIT]` | Svc.queryJournal 格式化輸出 | systemd-journal |
| `watch [--timeout MS] [-e CMD...] PATH...` | inotify 監看印事件或執行命令 | inotifywait 向 |
| `crontab --check "EXPR" [--next EPOCH]` / `crontab FILE` | 5 欄位驗證 + 下次執行（UTC，dom/dow OR） | cron 語意 |

限制：regex 無反向參照/lookahead/`\b`；sed 無 hold space/分支；awk 無變數/函數/BEGIN-END；
gzip 壓縮不縮小（stored）；curl 無 https/redirect 追隨；nc 無 UDP/雙向即時 relay；
ss 無 process 欄位；systemctl 為轉呼叫非 dbus 實作。
