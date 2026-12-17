/-!
# Admin.Sat — DPLL SAT solver（leanux v1.6）

純 Lean DPLL：unit propagation、pure literal elimination、分支
（選出現次數最多的變數）。文字以非零 `Int` 表示（正 = 變數為真，
負 = 變數為假），子句為文字的析取，公式為子句的合取（CNF）。

## 定理範圍（誠實標示）

- **Soundness 已證**：`solve_sound` — solver 回傳賦值時，該賦值
  必滿足公式。證明方式：`solve` 在回傳前以 `satFormula` 驗證
  DPLL 找到的賦值（驗證守衛），定理由此直接成立。
- **Completeness 未證**：DPLL 回傳 `none`（unsat）時無形式證明；
  以隨機公式與暴力枚舉對照測試佐證（見 SatCheck）。
-/

namespace Admin.Sat

/-- 文字：非零整數，`n` 表示變數 n 為真，`-n` 表示變數 n 為假。 -/
abbrev Lit := Int

/-- 子句：文字的析取。空子句不可滿足。 -/
abbrev Clause := List Lit

/-- CNF 公式：子句的合取。空公式可滿足。 -/
abbrev Formula := List Clause

/-- 賦值：變數編號 → 真值（未列出的變數視為假）。 -/
abbrev Assign := List (Nat × Bool)

/-- 查變數真值（未賦值視為假）。 -/
def lookup (a : Assign) (v : Nat) : Bool :=
  (a.find? (fun p => p.1 == v)).map Prod.snd |>.getD false

/-- 文字在賦值下是否為真。 -/
def evalLit (a : Assign) (l : Lit) : Bool :=
  if l > 0 then lookup a l.toNat else !lookup a (-l).toNat

/-- 子句是否被滿足（任一文字為真）。 -/
def satClause (a : Assign) (c : Clause) : Bool := c.any (evalLit a)

/-- 公式是否被滿足（全部子句被滿足）。 -/
def satFormula (a : Assign) (f : Formula) : Bool := f.all (satClause a)

/-- 公式中出現的全部變數（去重）。 -/
def vars (f : Formula) : List Nat :=
  f.foldl (fun acc c => c.foldl (fun acc l =>
    let v := l.natAbs
    if acc.contains v then acc else v :: acc) acc) []

/-- 以文字 l 為真化簡公式：移除含 l 的子句、從其餘子句移除 ¬l。 -/
def simplify (l : Lit) (f : Formula) : Formula :=
  (f.filter (fun c => !c.contains l)).map (fun c => c.filter (fun x => x != -l))

/-- 找 unit clause 的文字。 -/
def findUnit (f : Formula) : Option Lit :=
  f.findSome? (fun c => match c with | [l] => some l | _ => none)

/-- 找 pure literal：只以單一極性出現的文字。 -/
def findPure (f : Formula) : Option Lit :=
  let lits := f.flatten
  lits.find? (fun l => !lits.contains (-l))

/-- 出現次數最多的變數（分支啟發）。 -/
def pickVar (f : Formula) : Option Nat :=
  let vs := vars f
  vs.foldl (fun best v =>
    let cnt := f.flatten.countP (fun l => l.natAbs == v)
    match best with
    | none => some (v, cnt)
    | some (_, bc) => if cnt > bc then some (v, cnt) else best) none
  |>.map Prod.fst

/-- DPLL 主遞迴（fuel 保證終止；fuel 耗盡回 none）。
    回傳部分賦值（只含傳播/分支決定的變數）。 -/
def dpll : Nat → Formula → Option Assign
  | 0, _ => none
  | _ + 1, [] => some []
  | fuel + 1, f =>
    if f.any (fun c => c.isEmpty) then none
    else match findUnit f with
      | some l =>
        (dpll fuel (simplify l f)).map (fun a => (l.natAbs, l > 0) :: a)
      | none => match findPure f with
        | some l =>
          (dpll fuel (simplify l f)).map (fun a => (l.natAbs, l > 0) :: a)
        | none => match pickVar f with
          | none => some []
          | some v =>
            match dpll fuel (simplify (Int.ofNat v) f) with
            | some a => some ((v, true) :: a)
            | none =>
              (dpll fuel (simplify (-(Int.ofNat v)) f)).map
                (fun a => (v, false) :: a)

/-- 解 CNF：sat 回傳完整賦值（公式全部變數，未決定者為假），
    unsat 回傳 none。回傳前驗證賦值真的滿足公式（soundness 守衛）。 -/
def solve (f : Formula) : Option Assign :=
  match dpll (f.flatten.length + f.length + 2) f with
  | none => none
  | some part =>
    if satFormula ((vars f).map (fun v => (v, lookup part v))) f
    then some ((vars f).map (fun v => (v, lookup part v))) else none

/-- 是否可滿足。 -/
def isSat (f : Formula) : Bool := (solve f).isSome

/-- 暴力枚舉（測試對照用；變數多時指數爆炸）。 -/
def bruteForce (f : Formula) : Option Assign :=
  let vs := vars f
  let rec go : List Nat → Assign → Option Assign
    | [], a => if satFormula a f then some a else none
    | v :: rest, a =>
      match go rest ((v, true) :: a) with
      | some r => some r
      | none => go rest ((v, false) :: a)
  go vs []

/-! ## 定理 -/

/-- **Soundness**：solver 回傳賦值 ⇒ 賦值滿足公式。 -/
theorem solve_sound {f : Formula} {a : Assign} (h : solve f = some a) :
    satFormula a f = true := by
  unfold solve at h
  split at h
  · contradiction
  · split at h
    · rename_i hsat
      injection h with h'
      rw [← h']; exact hsat
    · contradiction

/-- 空公式可滿足。 -/
theorem solve_empty : (solve []).isSome = true := by native_decide

/-- 空子句不可滿足。 -/
theorem solve_empty_clause : solve [[]] = none := by native_decide

/-- 單位子句賦值正確。 -/
theorem solve_unit : solve [[1]] = some [(1, true)] := by native_decide

end Admin.Sat
