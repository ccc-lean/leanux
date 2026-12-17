# lean-top（app/App/Top.lean，v0.7 進階）

leanux v0.4 旗艦應用：TUI 系統監控，對照 top/htop 的最小可用版。
組合 `Proc`（/proc 解析）+ `Tty`（ANSI/widget/raw mode）。

## 用法

主線接線後（lakefile `lean_lib App where srcDir := "app"` +
tools/Main.lean `top` 子命令呼叫 `Top.runTopArgs`）：

```sh
leanux top                          # tty 互動模式，每秒刷新
leanux top --interval 500           # 刷新間隔 ms
leanux top -n 5                     # 跑 5 幀結束（tty）；非 tty 一律一幀
leanux top --sort mem --rows 20     # 依 %MEM 排序、顯示 20 列
leanux top --no-color               # 關閉顏色主題
leanux top --kill 1234              # 送 SIGTERM（--signal N 改訊號）
leanux top | head                   # 非 tty：印一幀就結束，方便管線/測試
```

tty 按鍵：`q` / Esc / Ctrl-C 離開，`c` 依 %CPU 排序，`m` 依 %MEM 排序，
`k` 輸入 pid 後 Enter 送 SIGTERM（Esc 取消）。

畫面：uptime/load/process 數、CPU 進度條 + sparkline 歷史（最近 40 幀）、
per-CPU 列（CPU0/CPU1/...）、Mem 進度條 + 已用/總量、
process 表格（PID/S/%CPU/%MEM/RSS/THR/COMMAND）。
顏色主題（使用率綠/黃/紅、標題粗體）tty 預設開啟，`--no-color` 關閉；
表格依終端寬/高自適應截斷（bar 寬、COMMAND 欄、列數）。

## 設計

- 純函數渲染：`renderFrame (f : Frame) (maxRows := 15) : String`，
  用 `Tty.Widget.table/progressBar/sparkline`，不含 ANSI 顏色，
  tty 與管線共用同一渲染；tty 模式由主迴圈加 alt screen/游標控制。
- `buildFrame` 由前後兩次取樣組幀；CPU% 由兩次 `Proc.Stat` 差值
  （`cpuPercent`），process %CPU 由 utime+stime 差值 / 全核 total tick
  差值——上限 100%（與 top 的 per-core 基準不同，多執行緒 process
  在 top 可 >100%，這裡不會）。
- `cpuPermille` 以 Nat 計算（千分比、夾 0–1000），附定理
  `cpuPermille_le`（≤1000）與 `cpuPermille_zero_total`。
- `runTop (intervalMs) (iterations : Option Nat) (sortBy) (maxRows)`：
  stdin/stdout 任一非 tty 時取樣兩次（間隔 250ms，使 %CPU 有差值基準）
  印一幀結束；tty 時 alt screen + raw mode 互動迴圈，
  以 `Tty.Term.readKey` 逾時等待兼讀鍵。
- `runTopArgs : List String → IO UInt32` 解析命令列參數供子命令使用。

## 測試

```sh
sh app/tests/run-top.sh
```

做兩件事：

1. `app/tests/TopCheck.lean`（34 項）：cpuPermille/cpuPercent、
   procCpuPercent、排序、格式化、合成資料 buildFrame/renderFrame，
   加真實 /proc 取樣渲染一幀冒煙。以 `lean --run` 直譯執行——
   本測試不呼叫 Tty.Term extern，故可跑。
2. 編譯連結 smoke exe 呼叫 `runTopArgs`：Tty.Term 的 extern
   （isatty/raw mode）在 `--run` 直譯下找不到 native 實作，
   必須編譯連結 tty/sys shim 才能驗 `runTop` 本身。
   腳本用 setup JSON 指定 package=leanux 使 C 符號前綴與
   lake 建的模組一致，並重用 `.lake/build/ir` 的模組 C 碼。

主線把 app 加進 lakefile 後，TopCheck 也可直接
`lake env lean --run app/tests/TopCheck.lean`。

## 限制

- tty 互動迴圈（alt screen/raw mode/讀鍵）已編譯連結驗證非 tty 路徑；
  真 tty 互動需在終端機手動驗（`leanux top` 按 q）。
- %CPU 為全核基準（上限 100%），非 top 的 per-core 基準。
- 無滑鼠、無 renice；kill 只送單一訊號（預設 SIGTERM）。
- 寬度截斷以字元數計（CJK 寬字元近似）；顏色模式不做寬度截斷
  （ANSI 碼干擾可見寬計算），靠 bar/COMMAND 欄自適應。

## Web dashboard（v1.9）

`leanux top --dashboard [PORT]` 印啟動指引；實際 dashboard 是獨立範例
`web/examples/Dashboard.lean`（server-rendered SVG sparkline + `/api/metrics`
JSON，資料直接讀 /proc，不依賴 mon/）。建置/冒煙：
`sh web/examples/run-dashboard.sh [port]`，瀏覽器開 `http://127.0.0.1:8080/`。
