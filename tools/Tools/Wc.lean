/-!
# Tools.Wc — wc 純函數核心

對照 GNU wc：lines = '\n' 個數，words = 以空白（space/tab/newline/CR/VT/FF）
分隔的非空片段數，bytes = UTF-8 byte 數。
純函數 + 定理，無 IO，可單獨測試與證明。
-/

namespace Tools

/-- '\n' 個數（List Char 版，方便證明）。 -/
def countLinesList : List Char → Nat
  | [] => 0
  | '\n' :: t => countLinesList t + 1
  | _ :: t => countLinesList t

/-- 行數：GNU wc -l 語意（數 '\n'，最後一行無換行不計）。 -/
def countLines (s : String) : Nat := countLinesList s.toList

/-- byte 數：UTF-8 編碼長度（GNU wc -c 語意）。 -/
def countBytes (s : String) : Nat := s.toUTF8.size

/-- 是否為 wc 的空白分隔字元（C locale isspace）。 -/
def isWcSpace (c : Char) : Bool :=
  c == ' ' || c == '\t' || c == '\n' || c == '\r' || c == '\x0b' || c == '\x0c'

/-- 字數狀態機：inWord 表示前一字元是否在字內。 -/
def countWordsList : Bool → List Char → Nat
  | _, [] => 0
  | inWord, c :: t =>
    if isWcSpace c then countWordsList false t
    else (if inWord then 0 else 1) + countWordsList true t

/-- 字數：GNU wc -w 語意。 -/
def countWords (s : String) : Nat := countWordsList false s.toList

/-- 三個計數一次算（lines, words, bytes）。 -/
def wcCounts (s : String) : Nat × Nat × Nat :=
  (countLines s, countWords s, countBytes s)

/-! ## 定理 -/

theorem countLinesList_append (a b : List Char) :
    countLinesList (a ++ b) = countLinesList a + countLinesList b := by
  induction a with
  | nil => simp [countLinesList]
  | cons c t ih =>
    by_cases h : c = '\n'
    · subst h; simp [countLinesList, ih]; omega
    · simp [countLinesList, ih]

/-- 在中間插入換行，行數恰好多一（兩側行數相加再 +1）。 -/
theorem countLines_append_newline (a b : String) :
    countLines (a ++ "\n" ++ b) = countLines a + countLines b + 1 := by
  simp [countLines, String.toList_append, countLinesList_append, countLinesList]
  omega

/-- 前導空白不影響字數。 -/
theorem countWordsList_space_cons (t : List Char) :
    countWordsList false (' ' :: t) = countWordsList false t := by
  simp [countWordsList, isWcSpace]

/-- 空字串三計數皆零。 -/
theorem wcCounts_empty : wcCounts "" = (0, 0, 0) := rfl

end Tools
