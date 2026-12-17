# 解析器 Fuzz（v1.0 穩定化）

`FuzzCheck.lean`：固定 seed LCG，每解析器餵三類輸入——純隨機 bytes、
合法種子變異（byte 翻轉/截斷/token 插入/刪除/重複放大）、
結構化產生（接近文法的隨機組合）。斷言：不 crash、不無限迴圈
（`run.sh` 以 `timeout 900` 保護）、錯誤回 Except/None/needMore/
incomplete、成功結果滿足不變量（消耗 ≤ 輸入、body ≤ 上限、
HPACK 動態表 ≤ maxSize、欄位數 ≤ 輸入長度、JSON/unit render 後
可再 parse、tar 資料總量 ≤ 輸入）。

```sh
sh tests/fuzz/run.sh            # seed=20261217，每解析器 10000 案例
sh tests/fuzz/run.sh 42 10000   # 換 seed
lake env lean --run tests/fuzz/FuzzCheck.lean 20261217 2000 dbus  # 單一解析器
```

## 結果（2026-12-17，VM）

seed=20261217，每解析器 10000 案例，共 80000，violations=0，
耗時約 87 秒（`--run` 直譯）：

| 解析器 | ok | err | incomplete |
|---|---|---|---|
| http | 354 | 2338 | 7308 |
| hpack | 948 | 9052 | 0 |
| resp | 833 | 2184 | 6983 |
| dbus | 1562 | 8438 | 0 |
| json | 788 | 9212 | 0 |
| tar | 1170 | 8830 | 0 |
| regex | 3056 | 6944 | 0 |
| unit | 2500 | 7500 | 0 |

seed=42 同規模再跑一輪：80000 案例，violations=0。

## 發現

1. **`String.fromUTF8!` panic（已修 srv/web）**：不可信 bytes 含非法
   UTF-8 時觸發 Lean panic（印 backtrace、回預設值），大量觸發即
   stderr 洪水 + 結果錯誤。srv（Http chunk size、Cache RESP
   simple/error/integer 與 exec key）與 web（Core body、Crypto JWT
   payload、Multipart head/Part.text、Ws recvText、SessionCache）
   全部改為 `String.fromUTF8?` 安全解碼。修後 http/hpack/resp/json
   單獨跑 2000 案例 panic=0。
2. **dbus 仍有 panic（未修，超出本輪範圍）**：`Svc.Dbus` 解碼
   string/signature 用 `String.fromUTF8!`（Dbus.lean:229,239），
   2000 案例觸發 224 次；全量兩輪 stderr panic 1059/1095 次全源於此。
   建議比照改 `fromUTF8?` 失敗回 error。tar 的 `fieldStr`
   （Archive.lean:352）同型問題，checksum 驗證在前故 fuzz 未觸發，
   建議一併改。
3. 其餘解析器在 160000 案例下無 crash、無逾時、無不變量違反；
   regex 對 ReDoS 形狀種子（`(a+)+$` 等）+ 長輸入未爆炸
   （位置集合傳播，無指數回溯）。
