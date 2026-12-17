# doc — leanux 文件

- `tutorial/`：教學章節 00–09（導覽、sys/proc、tools、net/fs、
  srv、網站框架 Web、TLS/HTTP2、svc/pkg/tty/dbus、ipc/容器、旗艦應用）
- `roadmap.md`：版本規劃與進度（v0.1–v1.6）
- `tools/DocSite.lean`：文件網站產生器（純 Lean，無外部依賴）

## 建置文件網站

在 repo 根目錄執行：

```sh
lake env lean --run doc/tools/DocSite.lean
# 或：lean --run doc/tools/DocSite.lean
```

產出 `doc/site/`（已 gitignore）：索引頁 + 教學 10 章 + roadmap +
各層 README，共 34 頁靜態 HTML，含導覽與程式碼樣式（支援深色模式）。
產生器同時做內部連結檢查：印出頁數、連結數與壞連結數，
有壞連結時 exit code 非零。

markdown 子集：標題、段落、清單、表格、程式碼區塊、引用、分隔線、
行內 code/bold/連結。指向已收錄 .md 的相對連結改寫為 .html；
指向未收錄檔案（如範例 .lean）的相對連結降為純文字，不產生壞連結。
新增頁面：在 `doc/tools/DocSite.lean` 的 `pages` 清單加一筆。
