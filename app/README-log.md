# Log 分析器（leanux v0.4 旗艦應用）

`app/Log.lean`（module `Log`）：輸入 `Svc.JournalEntry` 列表做純函數統計，
報告表格用 `Tty.Widget.table` 渲染。

## 功能

純函數（輸入 `List Svc.JournalEntry`）：

- `byUnit` / `byPriority`：依 unit / priority 分佈（次數降冪、同次數名稱升冪；
  priority 顯示 `0 emerg` … `7 debug`，無值歸 `(none)`/`(unknown)`）
- `search kw`：關鍵字搜尋（大小寫不敏感，比對 message 與 unit）
- `filterTimeRange lo hi`：realtimeUsec 範圍過濾（含界；有界時無時間戳者排除）
- `topTemplates n`：top N 訊息樣板，數字正規化後計數
  （`normalizeTemplate`：連續數字含小數 → `#`，如 `from 10.0.0.1 port 51234`
  → `from # port #`）
- `parseSyslogLine` / `parseSyslog`：syslog 文字解析，支援經典格式
  `Dec 17 11:48:42 host sshd[1234]: message` 與 ISO 格式
  `2026-12-17T11:48:42+00:00 host app.service[99]: message`
  （無法解析的行跳過）
- `report entries`：報告文字（總筆數、unit/priority 分佈、top 10 樣板）

IO：

- `analyzeJournal (n := 500)`：讀 journalctl 最近 n 筆印報告
- `analyzeFile path`：讀檔案印報告（首行 `{` 開頭視為 journal JSON 行，
  否則 syslog 文字）

定理：`countBy_sum`——依任意 key 計數，各類筆數總和等於輸入總筆數。

## 使用

```lean
import Log
#eval Log.analyzeJournal 500
#eval Log.analyzeFile "/var/log/syslog"
```

## 測試

```sh
lake env lean --run app/tests/LogCheck.lean
```

17 項固定樣本測試 + 真實 journal 冒煙（讀最近 200 筆，驗證統計總和，
並印完整報告）。2026-12-17 VM 實測：全 PASS，真實 journal 78 筆
（init.scope 55、hatch-ca-trust.service 9；priority 以 6 info 為主）。

## 限制

- syslog 經典格式無年份、無 priority，`realtimeUsec`/`priority` 為 `none`
  （ISO 格式亦未換算 epoch）；時間過濾對 syslog 來源不適用。
- 樣板正規化只處理數字，不處理 UUID/路徑/使用者名等變異部分。
- 報告佔比為整數百分比（無條件捨去），小佔比顯示 0%。
- 需 lakefile 有 `lean_lib App where srcDir := "app"` 才能 `import Log`
  （整合步驟）；整合前測試可用
  `lake env lean -o app/Log.olean app/Log.lean` 後
  `LEAN_PATH=app:$LEAN_PATH lake env lean --run app/tests/LogCheck.lean`。
