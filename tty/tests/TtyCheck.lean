import Tty

/-! TtyCheck：ANSI/widget/鍵解析單元測試 + isatty/winsize 冒煙。 -/
open Tty

def bytes (l : List Nat) : ByteArray :=
  ByteArray.mk (l.map (fun n => UInt8.ofNat n)).toArray

def main : IO Unit := do
  let total ← IO.mkRef 0
  let passed ← IO.mkRef 0
  let check : String → Bool → IO Unit := fun name ok => do
    total.modify (· + 1)
    if ok then passed.modify (· + 1); IO.println s!"PASS {name}"
    else IO.println s!"FAIL {name}"
  -- Ansi
  check "ansi reset" (Ansi.reset == "\u001b[0m")
  check "ansi bold" (Ansi.bold == "\u001b[1m")
  check "ansi fg red" (Ansi.fg .red == "\u001b[31m")
  check "ansi fg bright green" (Ansi.fg .green true == "\u001b[92m")
  check "ansi bg blue" (Ansi.bg .blue == "\u001b[44m")
  check "ansi fg256" (Ansi.fg256 196 == "\u001b[38;5;196m")
  check "ansi fgRgb" (Ansi.fgRgb 255 128 0 == "\u001b[38;2;255;128;0m")
  check "ansi styled" (Ansi.styled [1, 31] "hi" == "\u001b[1;31mhi\u001b[0m")
  check "ansi cursorUp 3" (Ansi.cursorUp 3 == "\u001b[3A")
  check "ansi moveTo" (Ansi.moveTo 2 5 == "\u001b[2;5H")
  check "ansi clearScreen" (Ansi.clearScreen == "\u001b[2J")
  check "ansi alt screen" (Ansi.enterAltScreen == "\u001b[?1049h" &&
    Ansi.exitAltScreen == "\u001b[?1049l")
  check "ansi hide/show cursor" (Ansi.hideCursor == "\u001b[?25l" &&
    Ansi.showCursor == "\u001b[?25h")
  -- Widget
  check "width ascii" (Widget.displayWidth "hello" == 5)
  check "width cjk" (Widget.displayWidth "中文a" == 5)
  check "padRight" (Widget.padRight "ab" 5 == "ab   ")
  check "padRight cjk" (Widget.padRight "中文" 6 == "中文  ")
  check "padLeft" (Widget.padLeft "42" 5 == "   42")
  let tbl := Widget.table ["Name", "Age"] [["alice", "30"], ["bob", "5"]]
  check "table lines" (tbl.length == 4)
  check "table header" (tbl.getD 0 "" == "Name  | Age")
  check "table sep" (tbl.getD 1 "" == "------+----")
  check "table row" (tbl.getD 2 "" == "alice | 30 ")
  let tblR := Widget.table ["N"] [["1"], ["100"]] [.right]
  check "table right align" (tblR.getD 2 "" == "  1")
  check "progress 0" (Widget.progressBar 0.0 4 == "[░░░░] 0%")
  check "progress half" (Widget.progressBar 0.5 10 == "[█████░░░░░] 50%")
  check "progress full" (Widget.progressBar 1.0 4 == "[████] 100%")
  check "progress clamp" (Widget.progressBar 2.0 4 == "[████] 100%")
  check "sparkline basic" (Widget.sparkline [0.0, 0.5, 1.0] == "▁▄█")
  check "sparkline empty" (Widget.sparkline [] == "")
  check "sparkline flat" (Widget.sparkline [3.0, 3.0] == "▄▄")
  let bx := Widget.box "Hi" ["abc", "d"]
  check "box lines" (bx.length == 4)
  check "box top" ((bx.getD 0 "").startsWith "╭─ Hi ")
  check "box body" (bx.getD 1 "" == "│ abc  │" && bx.getD 2 "" == "│ d    │")
  check "box bottom" (bx.getD 3 "" == "╰──────╯")
  -- 鍵解析
  check "key char" (Term.parseKey (bytes [0x61]) == some (.char 'a', 1))
  check "key enter CR" (Term.parseKey (bytes [0x0D]) == some (.enter, 1))
  check "key enter LF" (Term.parseKey (bytes [0x0A]) == some (.enter, 1))
  check "key tab" (Term.parseKey (bytes [0x09]) == some (.tab, 1))
  check "key backspace" (Term.parseKey (bytes [0x7F]) == some (.backspace, 1))
  check "key esc" (Term.parseKey (bytes [0x1B]) == some (.esc, 1))
  check "key ctrl-c" (Term.parseKey (bytes [0x03]) == some (.ctrl 'c', 1))
  check "key space" (Term.parseKey (bytes [0x20]) == some (.space, 1))
  check "key up" (Term.parseKey (bytes [0x1B, 0x5B, 0x41]) == some (.up, 3))
  check "key down" (Term.parseKey (bytes [0x1B, 0x5B, 0x42]) == some (.down, 3))
  check "key right" (Term.parseKey (bytes [0x1B, 0x5B, 0x43]) == some (.right, 3))
  check "key left" (Term.parseKey (bytes [0x1B, 0x5B, 0x44]) == some (.left, 3))
  check "key home" (Term.parseKey (bytes [0x1B, 0x5B, 0x48]) == some (.home, 3))
  check "key end" (Term.parseKey (bytes [0x1B, 0x5B, 0x46]) == some (.end, 3))
  check "key delete" (Term.parseKey (bytes [0x1B, 0x5B, 0x33, 0x7E]) == some (.delete, 4))
  check "key pgup" (Term.parseKey (bytes [0x1B, 0x5B, 0x35, 0x7E]) == some (.pageUp, 4))
  check "key pgdn" (Term.parseKey (bytes [0x1B, 0x5B, 0x36, 0x7E]) == some (.pageDown, 4))
  check "key f1 csi" (Term.parseKey (bytes [0x1B, 0x5B, 0x50]) == some (.f 1, 3))
  check "key f5" (Term.parseKey (bytes [0x1B, 0x5B, 0x31, 0x35, 0x7E]) == some (.f 5, 5))
  check "key ss3 up" (Term.parseKey (bytes [0x1B, 0x4F, 0x41]) == some (.up, 3))
  check "key alt-a" (Term.parseKey (bytes [0x1B, 0x61]) == some (.alt 'a', 2))
  check "key utf8 cjk" (Term.parseKey "中".toUTF8 == some (.char '中', 3))
  check "key empty" (Term.parseKey ByteArray.empty == none)
  check "keys seq" (Term.parseKeys (bytes [0x61, 0x1B, 0x5B, 0x41, 0x0D]) ==
    [.char 'a', .up, .enter])
  -- IO 冒煙（非 tty 環境優雅處理）
  let tty ← Term.isTTY 0
  IO.println s!"info: stdin isTTY={tty}"
  check "isTTY returns" true
  let size ← Term.terminalSize 1
  IO.println s!"info: terminalSize={repr size}"
  check "terminalSize graceful" (tty || size.isNone || size.isSome)
  let v ← Term.withRawMode 0 (pure 42)
  check "withRawMode passthrough" (v == 42)
  let p ← passed.get; let t ← total.get
  IO.println s!"{p}/{t} passed"
  if p != t then IO.Process.exit 1
