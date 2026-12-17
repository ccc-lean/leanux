import Admin.Sat
import Pkg

/-!
# Admin.PkgSolve — 套件相依 SAT 求解（leanux v1.6）

把套件 uni 轉成 CNF 交 `Admin.Sat` 求解：

- 每個套件一個布林變數（安裝 = 真）。
- 目標套件：單位子句。
- Depends 子句 `p → (a | b | ...)`：`¬p ∨ a' ∨ b' ...`，
  其中替代選項 a 展開為「名為 a 的套件 ∨ 所有 Provides a 的套件」。
- Conflicts：`¬p ∨ ¬q`（q 同樣展開 Provides）。
- 已安裝套件可固定為真（assumptions），模擬 apt 不移除既有套件。

求解後做最小化：逐一嘗試移除非目標套件，仍滿足全部約束才保留移除。

## 限制（誠實標示）

- 只做名稱層級：版本關係（`>= 2.38`）未編碼，假設 uni 中
  每個名稱只有一個候選版本（apt 索引需先選 candidate）。
- 不處理 Recommends/Suggests、Essential 保護、移除已安裝套件的
  成本最佳化（apt 的評分函數）；最小化是貪婪的，非全域最小。
- 與 `apt-get -s install` 對照只做子集（見 SatCheck 冒煙）。
-/

namespace Admin.PkgSolve

open Admin.Sat

/-- 求解用的套件描述（名稱層級）。 -/
structure PkgInfo where
  name : String
  /-- Depends：子句的合取，每子句為替代名稱的析取。 -/
  depends : List (List String) := []
  conflicts : List String := []
  provides : List String := []
deriving Repr, Inhabited

/-- 從 dpkg Package 轉 PkgInfo（Conflicts 從原始 stanza 讀）。 -/
def ofPackage (p : Pkg.Package) : PkgInfo where
  name := p.name
  depends := p.depends.map (fun clause => clause.map Pkg.DepAlt.name)
  conflicts :=
    (Pkg.parseDepends ((Pkg.stanzaField p.fields "Conflicts").getD ""))
      |>.flatMap (fun clause => clause.map Pkg.DepAlt.name)
  provides := p.providesNames

/-- 從 apt 索引條目轉 PkgInfo。 -/
def ofIndexEntry (e : Pkg.Apt.IndexEntry) : PkgInfo where
  name := e.name
  depends := (Pkg.parseDepends e.dependsRaw).map
    (fun clause => clause.map Pkg.DepAlt.name)
  conflicts :=
    (Pkg.parseDepends ((Pkg.stanzaField e.fields "Conflicts").getD ""))
      |>.flatMap (fun clause => clause.map Pkg.DepAlt.name)
  provides :=
    (Pkg.parseDepends ((Pkg.stanzaField e.fields "Provides").getD ""))
      |>.flatMap (fun clause => clause.map Pkg.DepAlt.name)

/-- 名稱 → 變數編號（1 起）。 -/
def varOf (uni : List PkgInfo) (name : String) : Option Nat :=
  (uni.findIdx? (fun p => p.name == name)).map (· + 1)

/-- 滿足某名稱的全部套件變數（同名 + Provides 者）。 -/
def satisfiers (uni : List PkgInfo) (name : String) : List Nat :=
  uni.zipIdx.filterMap (fun (p, i) =>
    if p.name == name || p.provides.contains name then some (i + 1) else none)

/-- uni + 目標 + 固定安裝集合 → CNF。
    依賴名稱在 uni 中無滿足者時，該子句只剩 ¬p（p 不可安裝）。 -/
def toCnf (uni : List PkgInfo) (targets fixed : List String) : Formula :=
  let targetClauses := targets.filterMap (fun t =>
    (satisfiers uni t).head?.map (fun v => [(Int.ofNat v)]))
  let fixedClauses := fixed.filterMap (fun t =>
    (varOf uni t).map (fun v => [(Int.ofNat v)]))
  let depClauses := uni.zipIdx.flatMap (fun (p, i) =>
    let pv : Lit := Int.ofNat (i + 1)
    p.depends.map (fun clause =>
      (-pv) :: clause.flatMap (fun alt =>
        (satisfiers uni alt).map Int.ofNat)))
  let conflictClauses := uni.zipIdx.flatMap (fun (p, i) =>
    let pv : Lit := Int.ofNat (i + 1)
    p.conflicts.flatMap (fun c =>
      (satisfiers uni c).filter (fun v => v != i + 1)
        |>.map (fun v => [-pv, -(Int.ofNat v)])))
  targetClauses ++ fixedClauses ++ depClauses ++ conflictClauses

/-- 安裝集合是否滿足全部約束（直接檢查，最小化與驗證用）。 -/
def satisfies (uni : List PkgInfo) (targets fixed install : List String) :
    Bool :=
  let present (name : String) : Bool :=
    uni.any (fun p => install.contains p.name &&
      (p.name == name || p.provides.contains name))
  targets.all present && fixed.all (fun t => install.contains t) &&
  uni.all (fun p =>
    !install.contains p.name ||
    (p.depends.all (fun clause => clause.any present) &&
     p.conflicts.all (fun c =>
       !(uni.any (fun q => q.name != p.name &&
         install.contains q.name &&
         (q.name == c || q.provides.contains c))))))

/-- 求安裝集合：sat 回傳套件名稱清單（已最小化），unsat 回 none。 -/
def solveInstall (uni : List PkgInfo) (targets : List String)
    (fixed : List String := []) : Option (List String) :=
  match Sat.solve (toCnf uni targets fixed) with
  | none => none
  | some assign =>
    let install := uni.zipIdx.filterMap (fun (p, i) =>
      if Sat.lookup assign (i + 1) then some p.name else none)
    -- 貪婪最小化：非目標/非固定者逐一嘗試移除
    let minimized := install.foldl (fun cur name =>
      if targets.contains name || fixed.contains name then cur
      else
        let trial := cur.filter (· != name)
        if satisfies uni targets fixed trial then trial else cur) install
    some minimized

/-- 從已安裝套件 + apt 索引組 uni：已安裝者優先，
    索引中同名者不重複加入；只納入目標的依賴閉包（BFS，深度上限）。 -/
def closureUniverse (installed : List PkgInfo) (index : List PkgInfo)
    (targets : List String) (maxDepth : Nat := 6) : List PkgInfo :=
  let lookup (name : String) : Option PkgInfo :=
    installed.find? (fun p => p.name == name) <|>
    index.find? (fun p => p.name == name) <|>
    (installed ++ index).find? (fun p => p.provides.contains name)
  let rec bfs : Nat → List String → List PkgInfo → List PkgInfo
    | 0, _, acc => acc
    | _ + 1, [], acc => acc
    | depth + 1, name :: rest, acc =>
      if acc.any (fun p => p.name == name || p.provides.contains name) then
        bfs (depth + 1) rest acc
      else match lookup name with
        | none => bfs (depth + 1) rest acc
        | some p =>
          let deps := p.depends.flatten
          bfs depth (rest ++ deps) (p :: acc)
  bfs maxDepth targets []

end Admin.PkgSolve
