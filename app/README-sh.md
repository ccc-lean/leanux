# lean-sh — 小型 shell（leanux v0.4，v0.7 進階，v1.2 完整化）

純 Lean 語法解析 + C shim pipeline 執行（fork/exec/pipe/dup2）的 Linux shell。

## 使用

```sh
# lakefile 整合後（lean_exe lean-sh，root Sh，srcDir app，連結 shShimO）：
lake build lean-sh && .lake/build/bin/lean-sh          # 互動（tty）/ stdin 腳本
.lake/build/bin/lean-sh -c 'echo hi | wc -c'           # 單行
.lake/build/bin/lean-sh script.sh                      # 腳本檔
sh app/tests/run-sh.sh                                 # 測試（ShCheck + 冒煙）
```

## 支援

- pipeline `cmd1 | cmd2 | cmd3`（最後一段 exit code 為整體結果）
- redirect `>` `>>` `<` `2>` `2>>`
- 背景 `cmd &`（印 `[n] pid`）、`wait` builtin 回收
- 順序執行 `cmd1; cmd2`、`#` 註解
- 引號：單引號（字面）、雙引號（可展開）、`\` 跳脫、空引號
- 變數展開：`$VAR`、`${VAR}`、`$?`（上一 exit code）、`$$`（pid）、開頭 `~`
- builtin：`cd`、`pwd`、`exit [n]`、`export K=V`、`echo [-n]`、`env`、`wait`、
  `jobs`、`fg [%n]`、`bg [%n]`、`history`
- `&&` / `||` 短路（`false && echo a || echo b` 印 b）
- glob 展開：未加引號的 `*`/`?`（含 `dir/*.txt`，排序、隱藏檔規則同 bash，
  無匹配保留字面）
- job control 子集：背景 job 編號、`jobs` 列表、`fg` 等待並回 exit code、
  `bg` 送 SIGCONT、完成通知 `[n]+ Done(code) cmd`（下一行開頭印）
- 命令歷史：`~/.lean-sh_history` 讀寫（互動模式 append）、`!!`、`!n`、`history`
- `VAR=val cmd` 前綴賦值（僅該命令可見，含 pipeline 第一段）；
  單獨 `VAR=val` 持久設定
- 互動模式 prompt `lean-sh$ `（compound 未完成自動續行 `> `），EOF 結束；
  非 tty 把 stdin 全部讀入當腳本（支援多行控制結構）
- 命令找不到回 127，訊號結束回 128+sig，語法錯誤回 2

## v1.2 完整化

- 控制結構：`if/then/elif/else/fi`、`for/in/do/done`（含無 `in` 迭代位置參數）、
  C 式 `for ((init; cond; step))`、`while/until`、`case/esac`（glob pattern、`a|b`）、
  `break/continue [n]`、`{ ...; }` group、`( ... )` subshell（狀態隔離）、`! cmd` 否定
- 函數：`name() { ...; }` / `function name { ...; }`、位置參數 `$1..$@/$#/$0`、
  `local`（作用域還原）、`return [n]`、遞迴（深度上限 500）、函數可接 pipeline/redirect
- 算術：`$(( ))`（`+ - * / % **`、比較、邏輯、位元、三元、賦值/`+=`、`++`/`--`、
  hex、截斷除法同 bash）、`(( ))` 算術命令、`let`
- 命令替換：`$(...)`（可多行/巢狀）、反引號；賦值命令 exit code 傳播（`x=$(false)` 回 1）
- 參數展開：`${var:-def}`/`${var:=def}`/`${var:+alt}`/`${var:?msg}`、`${#var}`/`${#@}`、
  `${var#pat}`/`${var##pat}`/`${var%pat}`/`${var%%pat}`、`${var/pat/repl}`/`${var//pat/repl}`、
  `${var:off:len}`、`${var^^}`/`${var,,}`、`$@`/`$*`/`$#`/`$-`/`$!`、`$'...'` ANSI-C 引號
- word splitting：未加引號展開依空白切分（`"$@"` 每參數一欄位、空展開移除欄位）
- builtin 新增：`test`/`[ ]`（`-f/-d/-e/-s/-z/-n`、`=`/`!=`、數值比較、`!`/`-a`/`-o`）、
  `[[ ]]`（右側 glob pattern、`&&`/`||`）、`printf`（`%s %d %x %f %c`、寬度/精度、格式重複）、
  `read [-p prompt] var...`（含 `< file` 與 `<<<` here-string）、`shift`、
  `set -e/+e`（含 `&&`/`||`/`!` 豁免）、`set -x`、`set -- args`、`unset`、`eval`、
  `source`/`.`、`command -v`、`type`、`kill`、`true/false/:`、`exec`（執行後結束）
- redirect 新增：`2>&1`、`>&2`、`&> file`、`&>> file`、`<<< word`；
  compound redirect（`for ...; done > file`、`if ...; fi > file`）
- 腳本模式：shebang 忽略、`$0`=腳本路徑、`$1..`=腳本參數、exit code 傳播；
  `-c cmd name args...` 設 `$0`/`$1..`；`-e`/`-x` 旗標
- 驗證：ShCheck 112 項 + `app/tests/compare-bash.sh` 33 案例與 bash
  同腳本 stdout/exit code 全一致

## 與 bash 的差異（誠實標示）

- 無 Ctrl-Z 停止 job（fg/bg 只處理背景 job，無 stopped 狀態）、
  無行編輯（readline）/tab 補全；歷史只做 !!/!n（互動模式）。
- 無陣列（`a=(1 2)`、`${a[0]}`）、alias、trap、getopts、select、
  here-doc `<<EOF`、process substitution `<(...)`、brace 展開 `{a,b}`、
  glob 無 `[...]`/`**`（case/`[[ ]]` pattern 同樣只支援 `*`/`?`）。
- `[[ =~ ]]` 正規表示式未支援；`test -r/-w/-x` 只查存在（不查權限位元）。
- pipeline 中的函數/builtin：擷取輸出經暫存檔接入（狀態變更不回傳，
  符合 subshell 語意）；但輸入端不接前一段輸出（`echo x | read v` 不生效），
  `echo` 改用外部 `/bin/echo`。compound 背景 `for ...; done &` 同步執行。
- shell 變數與環境變數不分（local 變數子行程亦可見）；`export VAR` 未設定時設空字串。
- 迴圈迭代上限 1,000,000、函數遞迴上限 500（防無限迴圈）。
- 參數不可含控制字元（`\x1f` 等，pipeline 編碼分隔字元）。
- 無啟動檔（.bashrc 對應物）、無 PS1 自訂。

## 檔案

- `app/App/Sh.lean` — 腳本 lexer/parser（Stmt AST）、展開引擎、builtin、REPL、`main`
- `app/c/leanux_sh_shim.c` — pipeline 執行 shim（符號 `leanux_sh_`）
- `app/build-sh.sh` — 建 shim -> `app/build/leanux_sh_shim.o`
- `app/tests/ShCheck.lean` + `run-sh.sh` — 解析單元 + 實際執行測試（112 項）
- `app/tests/compare-bash.sh` — 與 bash 同腳本對照（33 案例）
