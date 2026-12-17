# leanux × leanai 互通範例設計（v1.1，設計文件）

> **狀態：設計草案，未實作、未驗證。** leanai 位於使用者 Mac
> （`/Users/Shared/ccc/project/muse/lean/leanai`），撰寫時 Mac 休眠
> 不可存取；本文只寫介面草案與部署圖，不宣稱任何已跑通的整合。
> 兩專案維持不互相依賴（leanux D2）：以 HTTP 介接，各自獨立建置。

## 動機

- **leanai**：跨平台 AI/通用函式庫（DataFrame、LLM 推論、Web 框架門面）。
- **leanux**：Linux 系統層 + 高效能傳輸（epoll/TLS/HTTP2）+ Web 框架。
- 互通方式：leanai 能力以 HTTP 服務暴露，leanux Web 框架做前端/API
  閘道；或反過來 leanux 工具（log 分析、排程）呼叫 leanai 服務。
  任一邊掛掉不拖垮另一邊，也避開兩邊工具鏈/連結差異。

## 部署圖（草案）

```
瀏覽器 / curl
      │ HTTPS (TLS, HTTP/2)
      ▼
┌─────────────────────────────┐      HTTP/JSON (loopback 或 unix socket)
│ leanux Web 閘道             │ ───────────────────────────────────┐
│ - 路由/模板/session/CORS    │                                    ▼
│ - Srv.Cache 快取            │                    ┌─────────────────────────────┐
│ - Svc.Sched 排程/佇列       │                    │ leanai 服務                  │
│ - seccomp/landlock 沙箱     │                    │ - DataFrame 查詢/聚合        │
└─────────────────────────────┘                    │ - LLM 推論 (SmolLM2)         │
      │                                            │ - BPE / embedding            │
      ▼                                            └─────────────────────────────┘
 systemd unit（svc 產生）+ journal 記錄
```

同機部署優先走 unix socket 或 127.0.0.1；跨機走 TLS + 共享密鑰 header。

## 介面草案

### 1. DataFrame 查詢服務（leanai 端暴露）

```
POST /df/query
Content-Type: application/json
{ "dataset": "iris", "op": "groupBy",
  "keys": ["species"], "agg": {"sepal_length": "mean"} }

200 OK
{ "columns": ["species", "sepal_length_mean"],
  "rows": [["setosa", 5.006], ["versicolor", 5.936], ["virginica", 6.588]] }
```

- op 子集：`head` / `filter`（欄位+運算子+值）/ `groupBy` / `describe`。
- 錯誤：422 欄位不存在、400 op 不支援，body 為 `{"error": "..."}`。
- leanux 端：Web 路由收表單 → 轉 JSON 呼叫 → 模板渲染表格；
  結果以 Srv.Cache 快取（key = 請求 JSON 的 sha256，TTL 60s）。

### 2. LLM 推論服務（leanai 端暴露）

```
POST /llm/generate
{ "prompt": "Lean is", "maxTokens": 64, "temperature": 0.0 }

200 OK
{ "text": "...", "tokens": 64, "tokPerSec": 0.6 }
```

- 串流版（草案）：`Accept: text/event-stream`，逐 token SSE；
  leanux 端需 WebSocket/SSE 支援（v0.9 規劃，尚未實作）。
- 長任務走 leanux 佇列：`POST /jobs` 入列（Svc.Sched.Queue，
  持久化 append log）→ worker 呼叫 leanai → 結果寫 Cache →
  `GET /jobs/:id` 輪詢。避免 HTTP 連線長時間佔住事件迴圈。

### 3. leanux → leanai 反向呼叫

- log 分析（`leanux log`）異常摘要送 leanai LLM 產生自然語言報告。
- Svc.Sched cron job 定時觸發 leanai 批次任務（如每日 DataFrame 報表），
  執行記錄寫 journal + log 檔。

## 安全與營運（草案）

- leanai 服務只綁 loopback/unix socket，不直接對外；對外一律經
  leanux 閘道（TLS、session、rate limit 子集）。
- 兩邊各跑在 systemd unit 下，leanux 閘道套 seccomp/landlock profile
  （v0.6 已實測）；leanai 服務資源上限用 cgroup v2（svc 讀取已支援，
  寫入限制待容器子集驗證）。
- 健康檢查：閘道以 Srv.Proxy 健康探測模式定期打 leanai `/healthz`，
  不健康時回 503 並寫 journal。

## 未實作 / 待驗證清單（誠實標示）

- [ ] leanai 端 `/df/query`、`/llm/generate` 端點：未寫（Mac 休眠，
      leanai 現況以既有記錄為準：DataFrame/LLM 模組存在，HTTP 暴露未做）
- [ ] leanux 端閘道範例程式：未寫（Web 框架/session/Cache/Sched 已有，
      組裝範例待 leanai 端點定案）
- [ ] SSE 串流：依賴 v0.9 WebSocket/SSE，未實作
- [ ] unix socket HTTP client：leanux Net 有 unix socket，Web 層
      HTTP client 子集（tools curl 子集，v0.9 規劃）未實作
- [ ] 效能數字：無（未跑過），不預估
- [ ] 認證：共享密鑰 header 僅草案，未實作

## 實作順序建議（Mac 醒來後）

1. leanai 端先加最小 `/healthz` + `/llm/generate`（複用其 Web 框架）。
2. leanux 端寫閘道範例 `web/examples/Gateway.lean` + curl 冒煙。
3. 佇列版長任務 + Cache 快取，補 benchmark。
4. 文件更新為實測版，移除本節未實作標示中已完成項。
