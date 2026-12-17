/-! # Tty.Widget：TUI 元件純函數渲染（table/progress/sparkline/box）。
    全部回傳 String/List String，不碰 IO，可單元測試。
    顯示寬度：CJK 等寬字元以 2 計（簡化版 wcwidth：≥0x1100 的常見寬區間）。 -/
namespace Tty.Widget

/-- 單字元顯示寬度（簡化 wcwidth）。 -/
def charWidth (c : Char) : Nat :=
  let n := c.toNat
  if n < 0x20 then 0
  else if (0x1100 ≤ n ∧ n ≤ 0x115F) ∨ (0x2E80 ≤ n ∧ n ≤ 0xA4CF) ∨
          (0xAC00 ≤ n ∧ n ≤ 0xD7A3) ∨ (0xF900 ≤ n ∧ n ≤ 0xFAFF) ∨
          (0xFE30 ≤ n ∧ n ≤ 0xFE4F) ∨ (0xFF00 ≤ n ∧ n ≤ 0xFF60) ∨
          (0x20000 ≤ n ∧ n ≤ 0x2FFFD) then 2
  else 1

/-- 字串顯示寬度（不含 ANSI 序列；含序列時請先去除）。 -/
def displayWidth (s : String) : Nat :=
  s.toList.foldl (fun acc c => acc + charWidth c) 0

/-- 右側補空白到指定顯示寬度（已超過則原樣）。 -/
def padRight (s : String) (w : Nat) : String :=
  s ++ String.ofList (List.replicate (w - displayWidth s) ' ')
/-- 左側補空白到指定顯示寬度。 -/
def padLeft (s : String) (w : Nat) : String :=
  String.ofList (List.replicate (w - displayWidth s) ' ') ++ s

/-- 欄位對齊方式。 -/
inductive Align where | left | right | center
deriving Repr, BEq, DecidableEq, Inhabited

def alignCell (a : Align) (s : String) (w : Nat) : String :=
  match a with
  | .left => padRight s w
  | .right => padLeft s w
  | .center =>
    let total := w - displayWidth s
    let l := total / 2
    String.ofList (List.replicate l ' ') ++ s ++
      String.ofList (List.replicate (total - l) ' ')

/-- 表格渲染：header + 分隔線 + rows，欄寬自動取該欄最大顯示寬度。
    欄數以 header 為準，rows 多餘欄位截斷、不足補空。 -/
def table (header : List String) (rows : List (List String))
    (aligns : List Align := []) : List String :=
  let ncols := header.length
  let norm := fun (r : List String) =>
    (r ++ List.replicate ncols "").take ncols
  let all := header :: rows.map norm
  let widths : List Nat := (List.range ncols).map fun i =>
    all.foldl (fun acc r => max acc (displayWidth (r.getD i ""))) 0
  let alignOf := fun (i : Nat) => aligns.getD i .left
  let renderRow := fun (r : List String) =>
    String.intercalate " | " ((List.range ncols).map fun i =>
      alignCell (alignOf i) (r.getD i "") (widths.getD i 0))
  let sep := String.intercalate "-+-" (widths.map fun w =>
    String.ofList (List.replicate w '-'))
  renderRow header :: sep :: rows.map (fun r => renderRow (norm r))

/-- 進度條：frac 0.0–1.0（超出夾住），width 為條身字元數。
    例：progressBar 0.5 10 = "[█████░░░░░] 50%" -/
def progressBar (frac : Float) (width : Nat := 20) (showPercent : Bool := true) : String :=
  let f := min 1.0 (max 0.0 frac)
  let filled := (f * width.toFloat).toUInt64.toNat
  let bar := String.ofList (List.replicate filled '█' ++
             List.replicate (width - filled) '░')
  let pct := (f * 100.0).toUInt64.toNat
  "[" ++ bar ++ "]" ++ (if showPercent then s!" {pct}%" else "")

/-- Sparkline：數值序列正規化到 ▁▂▃▄▅▆▇█ 八階。
    全等值（或單一值）一律 ▄；空清單回空字串。 -/
def sparkline (values : List Float) : String :=
  let blocks : Array Char := #['▁','▂','▃','▄','▅','▆','▇','█']
  match values with
  | [] => ""
  | _ =>
    let lo := values.foldl min values.head!
    let hi := values.foldl max values.head!
    if hi == lo then String.ofList (values.map fun _ => '▄')
    else String.ofList (values.map fun v =>
      let idx := ((v - lo) / (hi - lo) * 7.0).toUInt64.toNat
      blocks.getD (min idx 7) '▄')

/-- 邊框盒：title 可空；寬度自動取內容最大顯示寬度（至少容納 title）。
    ╭─ title ─╮ / │ line    │ / ╰─────────╯ -/
def box (title : String) (lines : List String) : List String :=
  let inner := lines.foldl (fun acc l => max acc (displayWidth l)) 0
  let w := max inner (if title.isEmpty then 0 else displayWidth title + 2)
  let top := if title.isEmpty then
      "╭" ++ String.ofList (List.replicate (w + 2) '─') ++ "╮"
    else
      "╭─ " ++ title ++ " " ++
        String.ofList (List.replicate (w - displayWidth title) '─') ++ "╮"
  let body := lines.map fun l => "│ " ++ padRight l w ++ " │"
  let bottom := "╰" ++ String.ofList (List.replicate (w + 2) '─') ++ "╯"
  top :: body ++ [bottom]

/-! ## 定理 -/
theorem charWidth_ascii (c : Char) (h1 : 0x20 ≤ c.toNat) (h2 : c.toNat < 0x1100) :
    charWidth c = 1 := by
  unfold charWidth
  rw [ite_eq_right (by omega), ite_eq_right (by omega)]
theorem sparkline_empty : sparkline [] = "" := rfl
theorem progressBar_zero : progressBar 0.0 4 = "[░░░░] 0%" := by native_decide
theorem progressBar_full : progressBar 1.0 4 = "[████] 100%" := by native_decide

end Tty.Widget
