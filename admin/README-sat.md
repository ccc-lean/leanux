# admin SAT / 套件求解 / 安全解析（v1.6）

## Admin.Sat — DPLL SAT solver
純 Lean：unit propagation、pure literal elimination、分支
（最高頻變數）。`Sat.solve : Formula → Option Assign`，
文字為非零 `Int`，CNF 為 `List (List Int)`。

- **Soundness 已證**：`solve_sound`（回傳賦值必滿足公式；
  回傳前以 `satFormula` 驗證守衛）。
- **Completeness 未證**：unsat 無形式證明；隨機公式與暴力
  枚舉對照 20 組、鴿籠原理 n=3,4 unsat 佐證。

## Admin.PkgSolve — 套件相依求解
dpkg/apt 資料轉 CNF：Depends 替代、Conflicts、Provides 展開、
已安裝固定、貪婪最小化。真實對照：求解 `hello` 得
`[gcc-14-base, libgcc-s1, libc6, hello]`（含已安裝相依），
`apt-get -s install hello` 新增 `hello` 一致（其餘已安裝）。

限制：名稱層級（版本關係未編碼）、無 Recommends/Essential/
移除成本最佳化、最小化為貪婪非全域最小。

## Admin.Security — SELinux/AppArmor/PAM/NSS
只讀解析：SELinux context 與 TE 規則、AppArmor profile、
PAM 設定（含 `[value=action]` control）、nsswitch、
passwd/group/shadow 格式。shadow 只標示密碼種類
（locked/empty/hash/disabled），不保留雜湊、不做驗證。

VM 實測：`/sys/fs/selinux` 存在但未啟用（enforce 檔缺）、
AppArmor securityfs 不存在，探測誠實回報。

## 測試
`sh admin/tests/run-sat.sh` — SatCheck 31 項全 PASS
（含真實 dpkg/apt/nsswitch/passwd/PAM 冒煙）。
