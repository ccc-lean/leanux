# 09 旗艦應用：lean-top / lean-sh / log / eBPF

## lean-top：TUI 系統監控

```sh
leanux top                          # tty 互動，每秒刷新
leanux top --interval 500 --sort mem --rows 20
leanux top --no-color
leanux top --kill 1234              # 送 SIGTERM（--signal N 改訊號）
leanux top | head                   # 非 tty 印一幀（管線/測試）
```

tty 按鍵：q/Esc/Ctrl-C 離開、c/m 切換排序、k 輸入 pid 送 SIGTERM。
畫面：uptime/load、CPU 進度條 + sparkline 歷史、per-CPU 列、
Mem 進度條、process 表格（PID/S/%CPU/%MEM/RSS/THR/COMMAND），
顏色主題與終端寬自適應。渲染是純函數 `Top.renderFrame`，
CPU% 由兩次 Proc.Stat 差值（全核基準、上限 100%，與 top 的
per-core 基準不同），附千分比定理。測試 `sh app/tests/run-top.sh`
（34 項 + smoke exe）。

## lean-sh：小型 shell

```sh
lake build lean-sh
.lake/build/bin/lean-sh                          # 互動 / stdin 腳本
.lake/build/bin/lean-sh -c 'echo hi | wc -c'     # 單行
.lake/build/bin/lean-sh script.sh                # 腳本檔
```

支援：pipeline、redirect（`>` `>>` `<` `2>` `2>>`）、背景 `&` +
jobs/fg/bg、`;` 順序、`&&`/`||` 短路、glob 展開（`*`/`?`）、
引號與跳脫、變數展開（`$VAR`/`${VAR}`/`$?`/`$$`/`~`）、
`VAR=val cmd` 前綴賦值、命令歷史（`~/.lean-sh_history`、`!!`/`!n`）、
builtin（cd/pwd/exit/export/echo/env/wait/jobs/fg/bg/history）。
命令找不到 127、訊號 128+sig、語法錯誤 2，同 bash 慣例；
配合 `leanux` 工具子命令就是一套 Lean 版使用者環境。

與 bash 差異：無 Ctrl-Z 停止 job、無 readline/補全、無 `$(...)`/
算術/函數/控制結構、展開不做 word splitting、不支援 `2>&1`/here-doc。
測試 `sh app/tests/run-sh.sh`。

## log 分析器

```sh
leanux log          # journal 最近 500 筆報告
leanux log 200      # 指定筆數
leanux log /var/log/syslog   # 檔案（journal JSON 或 syslog 文字）
```

純函數統計：依 unit/priority 分佈、關鍵字搜尋（大小寫不敏感）、
時間範圍過濾、top 訊息樣板（數字正規化：`from 10.0.0.1 port 51234`
→ `from # port #`）；定理 `countBy_sum`（各類筆數總和 = 總筆數）。
syslog 經典/ISO 格式解析，壞行跳過。限制：syslog 無年份/priority，
時間過濾不適用；樣板只正規化數字。

## eBPF 唯讀列舉

```lean
import App.Bpf
#eval Bpf.collect >>= fun r => IO.println (Bpf.renderReport r)
```

解析 `bpftool prog/map/link list` 輸出（純函數）+ 列舉
/sys/fs/bpf pinned 物件；唯讀不載入。VM 無 bpftool 且 bpffs
未掛載，實機只驗證探測說明路徑（合成樣本 9 項），有 bpftool
的機器直接列真實物件。測試 `sh app/tests/run-bpf.sh`。

---

回到 [00 導覽](00-overview.md)；各層細節見對應 README，
後續規劃見 [roadmap](../roadmap.md)。
