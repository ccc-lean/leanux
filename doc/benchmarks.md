# 效能回歸基準

標準化 benchmark：`sh packaging/bench.sh`，結果寫入
`doc/benchmarks/<日期>.md`（markdown 表格）並印到 stdout。

## 項目與條件（固定）

| 項目 | 工具 | 條件 |
|---|---|---|
| HTTP /hello（Srv.Server） | wrk | -t2 -c16 -d5s loopback |
| HTTP /static/hello.txt（sendfile） | wrk | 同上 |
| HTTPS /hello（Srv.Tls，自簽憑證） | wrk | 同上 |
| Web /（Hello 範例框架） | wrk | 同上 |
| HTTP/2 h2c /（Srv.H2） | h2load | -n 20000 -c 10 -m 10 loopback |

參數可用環境變數覆寫（`BENCH_DURATION`/`BENCH_CONNS`/`BENCH_THREADS`/
`H2_REQUESTS`），但回歸比較必須用預設條件。
需求：wrk、h2load（nghttp2-client）、openssl、curl。

## 退化警示門檻

- 與**同機、同條件**的基準紀錄（doc/benchmarks/ 下最近一筆）比較：
  任一項目 RPS **低於基準 80%**（即退化 >20%）視為退化警示，
  須在合併前說明原因或修正；平均延遲高於基準 150% 同樣警示。
- VM 共用 CPU 變異大（cgroup quota 約 1.5 核、平行編譯會灌水 loadavg）：
  警示觸發時先在安靜條件重跑一輪再判定，不要用單次數字下結論。
- 跨機器數字不可直接比較；CI bench job（workflow_dispatch 手動觸發）
  只作趨勢參考，不擋 PR。

## 歷史數字（參考，非基準）

- v0.4 wrk：leanux /hello ~47k RPS vs nginx ~66k（loopback）
- v0.5 wrk 單 worker：/hello 46–48k、/static 35–38k（nginx 65k/51k）
- v0.6 HTTPS ~31.5k RPS（nginx ssl 0.74 倍）；h2load h2c 49,871 req/s
- v1.0 基準紀錄見 doc/benchmarks/2026-12-17.md（VM 負載偏高時測得，
  loadavg ~1.8–2.4，數字明顯低於上述安靜條件值，僅供同條件比較）
