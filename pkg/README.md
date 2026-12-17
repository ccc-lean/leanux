# pkg — dpkg/apt 套件狀態解析層

leanux v0.3。純 Lean、無 FFI、只讀不寫（不安裝/移除套件，不需 root）。

| 模組 | 內容 |
|---|---|
| `Pkg.Dpkg` | deb822 stanza 通用解析（續行、Description 多行、` .` 空行還原）；/var/lib/dpkg/status → `Array Package`；`installed`/`find?`/`findAll`；Depends/Pre-Depends 解析（替代 `\|`、`:arch` 限定、版本關係）；`missingDepends`（含 Provides 虛擬名稱）、`whoDependsOn` 反向依賴 |
| `Pkg.Apt` | /var/lib/apt/lists `*_Packages` 索引解析（同 deb822）；`listIndexFiles`/`readIndexFile`/`findInAllIndexes`；`apt-cache policy` 輸出解析（Installed/Candidate） |

## 使用

```lean
import Pkg
open Pkg

def main : IO Unit := do
  let pkgs ← readStatus
  IO.println s!"installed: {(installed pkgs).size}"
  if let some bash := find? pkgs "bash" then
    IO.println bash.line          -- bash 5.2.21-2ubuntu4 amd64 installed
    IO.println bash.summary
  let pol ← Apt.policyOf "bash"
  IO.println s!"candidate: {pol.candidate}"
```

## 測試

```sh
lake env lean --run pkg/tests/PkgCheck.lean
```

固定樣本（多行 Description、config-files 殘留、Provides 滿足替代依賴等）
+ 真實系統冒煙：dpkg status 套件數、installed 數與 `dpkg -l` 的 `ii`
行數對照、apt 索引找 bash、`apt-cache policy bash` 與 dpkg 版本一致。
Ubuntu 24.04 VM 實測 28/28（dpkg total=installed=824，與 `dpkg -l` 一致）。

## 限制（誠實標示）

- 依賴滿足只查**名稱存在**（含 Provides），不做 Debian 版本關係比較
  （`>= 2.38` 只解析不驗證）；`[amd64]` 架構限制括號被略過。
- apt 索引只讀**未壓縮**的 `*_Packages`；若系統只有 `.lz4`/`.gz`
  壓縮索引，`listIndexFiles` 回空陣列（呼叫端應標示索引不可用）。
- `findInAllIndexes` 逐檔全解析（universe 索引可達數十 MB），
  查不到的名稱會掃完全部索引，較慢；已知套件建議直接指定索引檔。
- 不寫入 dpkg/apt 狀態；安裝/移除請用系統 apt。
