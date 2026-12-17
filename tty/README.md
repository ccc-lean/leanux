# Tty — Linux 終端層

leanux v0.3 的 tty/ 層：ANSI 逸出序列、TUI 元件、raw mode 與讀鍵。
Linux-only（termios/TIOCGWINSZ），純函數部分（Ansi/Widget/鍵解析）可測可證，
IO 部分走薄 C shim（`c/leanux_tty_shim.c`，符號 `leanux_tty_*`）。

## 模組

- `Tty.Ansi`：顏色（8 色/亮色/256 色/TrueColor）、樣式、游標移動、
  清除、alt screen、標題；附定理（reset/moveTo/fg 等）。
- `Tty.Widget`：table（欄寬自動對齊、CJK 寬度 2）、progress bar、
  sparkline（▁▂▃▄▅▆▇█）、box 邊框；純函數渲染回傳 String。
- `Tty.Term`：`withRawMode`（try/finally 還原 termios，非 tty 直接執行）、
  `terminalSize`、`isTTY`、`readKey`/`readKeys`；
  鍵解析純函數 `parseKey`/`parseKeys`（方向/Home/End/PgUp/PgDn/Delete/
  F1–F12/Enter/Tab/Backspace/Esc/Alt/Ctrl/UTF-8 字元）。

## 建置與測試

```sh
sh tty/build.sh        # 建 C shim -> tty/build/leanux_tty_shim.o
sh tty/tests/run.sh    # 編譯並跑 TtyCheck（n/n passed）
```

主線整合：`lean_lib Tty where srcDir := "tty"` + ttyShimO target
（比照 fs/net/srv shim 模式）。

## 限制

- raw mode 保存單一份原 termios（單一 fd）；巢狀 withRawMode 同 fd 不支援。
- `readKey` 一次 read 的多餘 bytes 丟棄，串流請用 `readKeys`。
- displayWidth 為簡化 wcwidth（常見 CJK 寬區間計 2，emoji/組合字元未處理）；
  含 ANSI 序列的字串寬度需先去除序列。
- 非 tty 環境（pipe/CI）：isTTY=false、terminalSize=none、withRawMode 直接執行。
