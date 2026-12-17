import Fs.Stat

/-! # Fs.Walk：遞迴目錄遍歷與簡化 glob 比對（`*` 任意長、`?` 單字元）。
    glob 為純函數；walk 不跟隨 symlink 目錄（避免迴圈）。 -/
namespace Fs

/-- glob 比對（字元清單版）：`*` 比對任意長度（含空），`?` 比對單一字元。
    fuel 上界 = pat.length + s.length + 1（每步至少消耗一邊）。 -/
def globMatchChars (pat s : List Char) : Bool :=
  go (pat.length + s.length + 1) pat s
where
  go : Nat → List Char → List Char → Bool
    | 0, _, _ => false
    | _ + 1, [], [] => true
    | _ + 1, [], _ :: _ => false
    | fuel + 1, '*' :: ps, s => go fuel ps s || (match s with
        | [] => false
        | _ :: ss => go fuel ('*' :: ps) ss)
    | fuel + 1, '?' :: ps, _ :: ss => go fuel ps ss
    | _ + 1, '?' :: _, [] => false
    | fuel + 1, p :: ps, c :: ss => p == c && go fuel ps ss
    | _ + 1, _ :: _, [] => false

/-- glob 比對（字串版）。注意：`*` 會跨越 `/`（簡化版，無路徑語意）。 -/
def globMatch (pat s : String) : Bool := globMatchChars pat.toList s.toList

theorem globMatch_empty : globMatch "" "" = true := by decide
theorem globMatch_star_empty : globMatch "*" "" = true := by decide
theorem globMatch_star : globMatch "*" "anything.txt" = true := by decide
theorem globMatchChars_nil_nil : globMatchChars [] [] = true := by decide
theorem globMatchChars_nil_cons (c : Char) (s : List Char) :
    globMatchChars [] (c :: s) = false := by
  simp [globMatchChars, globMatchChars.go]

/-- 遞迴遍歷 root（含 root 本身），回所有路徑（目錄在子項之前）。
    maxDepth：0 只回 root；不跟隨 symlink 目錄；讀不到的目錄跳過。 -/
partial def walk (root : String) (maxDepth : Nat := 100) : IO (Array String) := do
  let rec go (path : String) (depth : Nat) : IO (Array String) := do
    let mut acc : Array String := #[path]
    if depth < maxDepth then
      let fi ← try Fs.lstat path catch _ => return acc
      if fi.isDir then
        let entries ← try System.FilePath.readDir path catch _ => return acc
        for e in entries do
          acc := acc ++ (← go (path ++ "/" ++ e.fileName) (depth + 1))
    return acc
  go root 0

/-- 在 dir 下遞迴找檔名（basename）符合 glob 的路徑。 -/
def globWalk (dir pat : String) (maxDepth : Nat := 100) : IO (Array String) := do
  let all ← walk dir maxDepth
  return all.filter fun p =>
    globMatch pat ((p.splitOn "/").getLast?.getD p)

end Fs
