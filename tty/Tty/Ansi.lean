/-! # Tty.Ansi：純 Lean ANSI 逸出序列建構（顏色/樣式/游標/清除/alt screen）。
    全部是純函數回傳 String，可單元測試與證明，不碰 IO。 -/
namespace Tty.Ansi

/-- ESC 字元。 -/
def esc : String := "\u001b"
/-- CSI 前綴 ESC[。 -/
def csi : String := esc ++ "["

/-- SGR 樣式碼序列：sgr [1,31] = ESC[1;31m。空清單 = reset。 -/
def sgr (codes : List Nat) : String :=
  csi ++ String.intercalate ";" (codes.map toString) ++ "m"

def reset : String := sgr [0]
def bold : String := sgr [1]
def dim : String := sgr [2]
def italic : String := sgr [3]
def underline : String := sgr [4]
def blink : String := sgr [5]
def reverse : String := sgr [7]
def strikethrough : String := sgr [9]

/-- 基本 8 色。 -/
inductive Color where
  | black | red | green | yellow | blue | magenta | cyan | white
deriving Repr, BEq, DecidableEq, Inhabited

def Color.code : Color → Nat
  | .black => 0 | .red => 1 | .green => 2 | .yellow => 3
  | .blue => 4 | .magenta => 5 | .cyan => 6 | .white => 7

/-- 前景色（bright=true 用 90–97）。 -/
def fg (c : Color) (bright : Bool := false) : String :=
  sgr [(if bright then 90 else 30) + c.code]
/-- 背景色（bright=true 用 100–107）。 -/
def bg (c : Color) (bright : Bool := false) : String :=
  sgr [(if bright then 100 else 40) + c.code]
/-- 256 色前景/背景。 -/
def fg256 (n : Nat) : String := sgr [38, 5, n % 256]
def bg256 (n : Nat) : String := sgr [48, 5, n % 256]
/-- TrueColor 前景/背景（r/g/b 各 0–255，超出取模）。 -/
def fgRgb (r g b : Nat) : String := sgr [38, 2, r % 256, g % 256, b % 256]
def bgRgb (r g b : Nat) : String := sgr [48, 2, r % 256, g % 256, b % 256]

/-- 用樣式碼包住文字，結尾自動 reset。 -/
def styled (codes : List Nat) (s : String) : String := sgr codes ++ s ++ reset
def boldText (s : String) : String := styled [1] s
def colorText (c : Color) (s : String) (bright : Bool := false) : String :=
  fg c bright ++ s ++ reset

/-! ## 游標移動（n=0 視為 1，符合終端行為下限處理由呼叫端決定；此處原樣輸出） -/
def cursorUp (n : Nat := 1) : String := csi ++ toString n ++ "A"
def cursorDown (n : Nat := 1) : String := csi ++ toString n ++ "B"
def cursorForward (n : Nat := 1) : String := csi ++ toString n ++ "C"
def cursorBack (n : Nat := 1) : String := csi ++ toString n ++ "D"
def cursorNextLine (n : Nat := 1) : String := csi ++ toString n ++ "E"
def cursorPrevLine (n : Nat := 1) : String := csi ++ toString n ++ "F"
def cursorColumn (col : Nat) : String := csi ++ toString col ++ "G"
/-- 移到 (row, col)，1-based。 -/
def moveTo (row col : Nat) : String := csi ++ toString row ++ ";" ++ toString col ++ "H"
def cursorHome : String := moveTo 1 1
def saveCursor : String := esc ++ "7"
def restoreCursor : String := esc ++ "8"
def hideCursor : String := csi ++ "?25l"
def showCursor : String := csi ++ "?25h"

/-! ## 清除 -/
def clearScreen : String := csi ++ "2J"
def clearScreenAndHome : String := clearScreen ++ cursorHome
def clearToEndOfScreen : String := csi ++ "0J"
def clearToStartOfScreen : String := csi ++ "1J"
def clearLine : String := csi ++ "2K"
def clearToEndOfLine : String := csi ++ "0K"
def clearToStartOfLine : String := csi ++ "1K"

/-! ## Alt screen / 其他模式 -/
def enterAltScreen : String := csi ++ "?1049h"
def exitAltScreen : String := csi ++ "?1049l"
def enableBracketedPaste : String := csi ++ "?2004h"
def disableBracketedPaste : String := csi ++ "?2004l"
/-- 設定終端標題（OSC 0）。 -/
def setTitle (t : String) : String := esc ++ "]0;" ++ t ++ "\u0007"

/-! ## 定理（純函數性質） -/
theorem reset_eq : reset = "\u001b[0m" := rfl
theorem moveTo_1_1 : moveTo 1 1 = "\u001b[1;1H" := rfl
theorem fg_red : fg .red = "\u001b[31m" := rfl
theorem bg_blue_bright : bg .blue true = "\u001b[104m" := rfl
theorem cursorUp_ne_empty (n : Nat) : cursorUp n ≠ "" := by
  simp [cursorUp, csi, esc]

end Tty.Ansi
