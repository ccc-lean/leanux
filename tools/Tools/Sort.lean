/-!
# Tools.Sort — sort/uniq/grep 純函數核心

- `sortLines`：字典序或數值序（-n 取行首整數，含正負號），可反轉（-r）。
  數值相等時以整行字典序 tie-break（對照 GNU sort last-resort comparison）。
- `uniqCounts` / `uniqLines`：相鄰重複行合併（對照 GNU uniq，輸入需先排序）。
- `grepLines`：子字串比對（**不是 regex**，與 GNU grep 預設 BRE 不同，見
  tools/README.md），可忽略 ASCII 大小寫（-i），回傳 (行號, 行) 1-based。
-/

namespace Tools

/-- 切成行清單：結尾換行的空段不算一行（sort/uniq/grep 共用）。 -/
def textLines (s : String) : List String :=
  let ls := s.splitOn "\n"
  if ls.getLast? == some "" then ls.dropLast else ls

/-- 行首整數（跳過前導空白，接受正負號；無數字回 0，對照 GNU sort -n 子集）。 -/
def leadingInt (s : String) : Int :=
  let cs := s.toList.dropWhile (fun c => c == ' ' || c == '\t')
  let (neg, cs) := match cs with
    | '-' :: tl => (true, tl)
    | '+' :: tl => (false, tl)
    | _ => (false, cs)
  let digits := cs.takeWhile Char.isDigit
  let v : Int := digits.foldl (fun acc c => acc * 10 + (c.toNat - '0'.toNat : Int)) 0
  if neg then -v else v

/-- sort 比較：numeric 時先比行首整數、再整行字典序；否則字典序。 -/
def sortLe (numeric : Bool) (a b : String) : Bool :=
  if numeric then
    let (x, y) := (leadingInt a, leadingInt b)
    if x != y then x < y else a ≤ b
  else a ≤ b

/-- 排序行清單（rev 反轉結果，對照 GNU sort -r）。 -/
def sortLines (numeric rev : Bool) (ls : List String) : List String :=
  let sorted := ls.mergeSort (sortLe numeric)
  if rev then sorted.reverse else sorted

/-- 相鄰重複合併並計數（對照 GNU uniq -c 的資料面）。 -/
def uniqCounts : List String → List (Nat × String)
  | [] => []
  | x :: xs =>
    match uniqCounts xs with
    | (n, y) :: rest => if x == y then (n + 1, y) :: rest else (1, x) :: (n, y) :: rest
    | [] => [(1, x)]

/-- 相鄰去重（對照 GNU uniq）。 -/
def uniqLines (ls : List String) : List String := (uniqCounts ls).map Prod.snd

/-- ASCII 小寫化（grep -i 用；非 ASCII 不動）。 -/
def lowerAscii (s : String) : String := s.map Char.toLower

/-- 子字串包含（空 pattern 視為匹配，對照 GNU grep ""）。 -/
def containsSub (hay needle : String) : Bool :=
  needle.isEmpty || (hay.splitOn needle).length > 1

/-- grep 單行比對（子字串，非 regex）。 -/
def grepMatch (ignoreCase : Bool) (pattern line : String) : Bool :=
  if ignoreCase then containsSub (lowerAscii line) (lowerAscii pattern)
  else containsSub line pattern

/-- grep 全文：回傳匹配的 (行號 1-based, 行)。 -/
def grepLines (ignoreCase : Bool) (pattern : String) (ls : List String) :
    List (Nat × String) :=
  ((ls.zipIdx 1).filter (fun p => grepMatch ignoreCase pattern p.1)).map
    (fun p => (p.2, p.1))

theorem sortLines_length (numeric rev : Bool) (ls : List String) :
    (sortLines numeric rev ls).length = ls.length := by
  unfold sortLines
  by_cases h : rev <;> simp [h, List.length_mergeSort]

theorem uniqCounts_length_le (ls : List String) :
    (uniqCounts ls).length ≤ ls.length := by
  induction ls with
  | nil => simp [uniqCounts]
  | cons x xs ih =>
    cases h : uniqCounts xs with
    | nil => simp [uniqCounts, h]
    | cons p rest =>
      obtain ⟨n, y⟩ := p
      have ih' : rest.length + 1 ≤ xs.length := by
        have hlen := ih
        rw [h] at hlen
        simpa using hlen
      by_cases hxy : x == y <;> simp [uniqCounts, h, hxy] <;> omega

theorem uniqLines_length_le (ls : List String) :
    (uniqLines ls).length ≤ ls.length := by
  unfold uniqLines
  rw [List.length_map]
  exact uniqCounts_length_le ls

end Tools
