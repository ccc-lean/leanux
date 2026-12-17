/-!
# Tools.Text — head/tail/cat 純函數核心

以 `splitOn "\n"` 切行：結尾有換行的文字，最後一段是空字串。
head/tail 回傳不含結尾換行的字串，印出時由呼叫端補換行
（與 GNU 在「最後一行無換行」時行為略有差異，見 tools/README.md）。
-/

namespace Tools

/-- 切行（保留中間空行；結尾換行產生最後一個空段）。 -/
def linesOf (s : String) : List String := s.splitOn "\n"

/-- 前 n 行。 -/
def takeLines (n : Nat) (s : String) : String :=
  String.intercalate "\n" ((linesOf s).take n)

/-- 後 n 行（結尾空段不算一行）。 -/
def dropLines (n : Nat) (s : String) : String :=
  let ls := linesOf s
  let ls := if ls.getLast? == some "" then ls.dropLast else ls
  String.intercalate "\n" (ls.drop (ls.length - n))

theorem takeLines_zero (s : String) : takeLines 0 s = "" := rfl


end Tools
