# 02 tools：coreutils 風格工具箱

`tools/` 是 busybox 風格 multi-call CLI：一個執行檔、子命令分派。

```sh
lake build leanux
.lake/build/bin/leanux --help
.lake/build/bin/leanux wc -l doc/roadmap.md
.lake/build/bin/leanux grep -n leanux README.md
.lake/build/bin/leanux find . -name '*.lean' -maxdepth 2
.lake/build/bin/leanux sha256sum README.md
```

## 三批工具

- **第一批（v0.1）**：cat、wc、head、tail、ls、ps、free、df
- **第二批（v0.2）**：grep（子字串）、sort、uniq、du
- **第三批（v0.7）**：find、xargs、tee、cut、tr、paste、seq、yes、
  env/printenv、date、stat、file（magic 判定）、md5sum/sha256sum
  （純 Lean 雜湊）、base64、hexdump、diff（LCS unified）、patch

外加應用子命令 `top`（第 09 章）與 `log`。

## 實作方式

純函數核心與 CLI 分離：`Tools/Wc.lean`（計數+定理）、
`Tools/Sort.lean`（sort/uniq/grep+長度定理）、`Tools/Hash.lean`
（SHA-256/MD5+已知向量定理）、`Tools/Encode.lean`（base64/hexdump/
file magic）、`Tools/Extra.lean`（cut/tr/paste/seq/date/diff/patch）。
ps/free 接 Proc 層、df 接 Sys.statvfs、find/stat 接 Fs 層。

## 與 GNU 對照

測試分兩層：純函數固定樣本 57 項 + GNU 對照 44 項。

```sh
lake env lean --run tools/tests/ToolsCheck.lean
sh tools/tests/run.sh        # 需先 lake build leanux
```

誠實差異（完整清單見 tools/README）：

- `wc -w` 以 Unicode 空白切詞（同 Python）；GNU C locale 不計
  純 CJK token，中文文件字數會不同，行數/byte 數一致
- `grep` 是子字串比對、非 regex；exit code 0/1/2 同 GNU
- `ls -l` 只印類型+大小+名；`df` 欄位未對齊、Filesystem 固定印 leanux
- `date` 以 UTC 計算不讀 TZ；`yes` 有安全上限（預設 100 萬行）
- `diff` 為 LCS 演算法，複雜案例 hunk 切分可能與 GNU Myers 不同；
  `patch` 只支援 unified、context 須完全吻合

未知子命令 exit 2，檔案錯誤 exit 1 並印 stderr——與 GNU 慣例一致，
所以 lean-sh（第 09 章）裡可以直接混用這些工具。
