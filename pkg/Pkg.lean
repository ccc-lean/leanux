import Pkg.Dpkg
import Pkg.Apt

/-!
# Pkg — dpkg/apt 套件狀態解析層（leanux v0.3）

- `Pkg.Dpkg`：/var/lib/dpkg/status 純 Lean 解析（deb822 stanza、
  已安裝清單、依名稱查找、Depends 解析、反向依賴）。
- `Pkg.Apt`：/var/lib/apt/lists `*_Packages` 索引解析子集 +
  `apt-cache policy` 輸出解析。

純 Lean、無 FFI、只讀不寫（不安裝/移除套件）。
-/
