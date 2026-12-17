/-! # Tty.Term：raw mode 進入/離開、終端大小、讀鍵與鍵解析。
    鍵解析是純函數（ByteArray → Key），可單元測試；IO 部分走 C shim。 -/
namespace Tty.Term

@[extern "leanux_tty_last_error"] opaque lastError : IO String
@[extern "leanux_tty_isatty"] opaque isattyRaw (fd : Int32) : IO Bool
@[extern "leanux_tty_winsize"] opaque winsizeRaw (fd : Int32) : IO UInt32
@[extern "leanux_tty_raw_mode"] opaque rawModeRaw (fd : Int32) : IO Bool
@[extern "leanux_tty_restore"] opaque restoreRaw (fd : Int32) : IO Bool
@[extern "leanux_tty_read_bytes"] opaque readBytesRaw
  (fd : Int32) (maxBytes : UInt32) (timeoutMs : Int32) : IO ByteArray

/-- fd 是否為終端（預設 stdin=0）。 -/
def isTTY (fd : Int32 := 0) : IO Bool := isattyRaw fd

/-- 終端大小 (rows, cols)；非 tty 或失敗回 none。 -/
def terminalSize (fd : Int32 := 1) : IO (Option (Nat × Nat)) := do
  let v ← winsizeRaw fd
  if v == 0 then return none
  return some ((v >>> 16).toNat, (v &&& 0xFFFF).toNat)

/-- 在 raw mode 下執行 action，結束（正常或例外）一律還原 termios。
    非 tty 時直接執行 action（不報錯，方便 pipe/測試環境）。 -/
def withRawMode {α : Type} (fd : Int32 := 0) (action : IO α) : IO α := do
  if !(← isTTY fd) then return ← action
  if !(← rawModeRaw fd) then
    throw (IO.userError s!"raw mode 失敗：{← lastError}")
  try action finally
    let _ ← restoreRaw fd

/-! ## 鍵解析（純函數） -/

/-- 解析出的按鍵。 -/
inductive Key where
  | char (c : Char)
  | enter | tab | backspace | esc | space
  | up | down | left | right
  | home | «end» | pageUp | pageDown | delete | insert
  | ctrl (c : Char)          -- Ctrl-A..Ctrl-Z（Ctrl-C = ctrl 'c'）
  | alt (c : Char)           -- Alt+字元（ESC 前綴）
  | f (n : Nat)              -- F1..F12
  | unknown (bytes : ByteArray)
deriving BEq, Inhabited

private def byteAt (b : ByteArray) (i : Nat) : Nat :=
  (b.data.getD i 0).toNat

/-- UTF-8 解碼一個字元，回傳 (字元, 消耗 bytes)；無效回 none。 -/
def decodeUtf8 (b : ByteArray) (i : Nat) : Option (Char × Nat) :=
  let b0 := byteAt b i
  if b0 < 0x80 then some (Char.ofNat b0, 1)
  else if b0 ≥ 0xC2 && b0 < 0xE0 then
    let b1 := byteAt b (i+1)
    if b1 ≥ 0x80 && b1 < 0xC0 then
      some (Char.ofNat ((b0 &&& 0x1F) * 64 + (b1 &&& 0x3F)), 2) else none
  else if b0 ≥ 0xE0 && b0 < 0xF0 then
    let b1 := byteAt b (i+1); let b2 := byteAt b (i+2)
    if b1 ≥ 0x80 && b1 < 0xC0 && b2 ≥ 0x80 && b2 < 0xC0 then
      some (Char.ofNat ((b0 &&& 0x0F) * 4096 + (b1 &&& 0x3F) * 64 + (b2 &&& 0x3F)), 3)
    else none
  else if b0 ≥ 0xF0 && b0 < 0xF5 then
    let b1 := byteAt b (i+1); let b2 := byteAt b (i+2); let b3 := byteAt b (i+3)
    if b1 ≥ 0x80 && b1 < 0xC0 && b2 ≥ 0x80 && b2 < 0xC0 && b3 ≥ 0x80 && b3 < 0xC0 then
      some (Char.ofNat ((b0 &&& 0x07) * 262144 + (b1 &&& 0x3F) * 4096 +
        (b2 &&& 0x3F) * 64 + (b3 &&& 0x3F)), 4)
    else none
  else none

/-- CSI 序列（ESC [ ... 終結字母）→ Key。支援方向/Home/End/PgUp/PgDn/
    Delete/Insert/F1-F12（ESC [ 11~ 等）與修飾參數（忽略修飾，只取鍵）。 -/
def parseCsi (b : ByteArray) (i : Nat) : Option (Key × Nat) :=
  -- i 指向 ESC，b[i+1]='['；掃描參數 bytes 直到 0x40–0x7E 終結
  let rec scan (j : Nat) (acc : Nat) : Option (Key × Nat) :=
    if j ≥ b.size then none
    else
      let c := byteAt b j
      if c ≥ 0x30 && c ≤ 0x3F then
        scan (j+1) (if c ≥ 0x30 && c ≤ 0x39 then acc * 10 + (c - 0x30) else acc)
      else if c ≥ 0x40 && c ≤ 0x7E then
        let key : Key := match Char.ofNat c with
          | 'A' => .up | 'B' => .down | 'C' => .right | 'D' => .left
          | 'H' => .home | 'F' => .«end»
          | 'P' => .f 1 | 'Q' => .f 2 | 'R' => .f 3 | 'S' => .f 4
          | '~' => match acc with
            | 1 => .home | 2 => .insert | 3 => .delete | 4 => .«end»
            | 5 => .pageUp | 6 => .pageDown | 7 => .home | 8 => .«end»
            | 11 => .f 1 | 12 => .f 2 | 13 => .f 3 | 14 => .f 4
            | 15 => .f 5 | 17 => .f 6 | 18 => .f 7 | 19 => .f 8
            | 20 => .f 9 | 21 => .f 10 | 23 => .f 11 | 24 => .f 12
            | _ => .unknown (b.extract i (j+1))
          | _ => .unknown (b.extract i (j+1))
        some (key, j + 1 - i)
      else none
  scan (i + 2) 0

/-- 解析開頭一個按鍵，回傳 (Key, 消耗 bytes)；空輸入或不完整序列回 none。 -/
def parseKey (b : ByteArray) : Option (Key × Nat) :=
  if b.size == 0 then none
  else
    let b0 := byteAt b 0
    match b0 with
    | 0x1B =>
      if b.size == 1 then some (.esc, 1)
      else if byteAt b 1 == 0x5B then parseCsi b 0          -- ESC [
      else if byteAt b 1 == 0x4F then                        -- ESC O (SS3)
        if b.size < 3 then none
        else some (match Char.ofNat (byteAt b 2) with
          | 'A' => .up | 'B' => .down | 'C' => .right | 'D' => .left
          | 'H' => .home | 'F' => .«end»
          | 'P' => .f 1 | 'Q' => .f 2 | 'R' => .f 3 | 'S' => .f 4
          | _ => .unknown (b.extract 0 3), 3)
      else match decodeUtf8 b 1 with
        | some (c, n) => some (.alt c, 1 + n)
        | none => some (.esc, 1)
    | 0x0D => some (.enter, 1)
    | 0x0A => some (.enter, 1)
    | 0x09 => some (.tab, 1)
    | 0x7F => some (.backspace, 1)
    | 0x08 => some (.backspace, 1)
    | 0x20 => some (.space, 1)
    | _ =>
      if b0 ≥ 1 && b0 ≤ 26 then
        some (.ctrl (Char.ofNat (b0 + 0x60)), 1)
      else match decodeUtf8 b 0 with
        | some (c, n) => some (.char c, n)
        | none => some (.unknown (b.extract 0 1), 1)

/-- 解析整段 bytes 為按鍵清單（不完整尾段丟棄）。 -/
def parseKeys (b : ByteArray) : List Key :=
  let rec go (off : Nat) (fuel : Nat) (acc : List Key) : List Key :=
    match fuel with
    | 0 => acc.reverse
    | fuel + 1 =>
      if off ≥ b.size then acc.reverse
      else match parseKey (b.extract off b.size) with
        | some (k, n) => go (off + n) fuel (k :: acc)
        | none => acc.reverse
  go 0 b.size []

/-- 讀一個按鍵（raw mode 下使用；timeoutMs<0 無限等）。
    逾時/EOF 回 none。一次 read 可能含多鍵，餘下 bytes 丟棄——
    需要完整串流請用 readKeys。 -/
def readKey (fd : Int32 := 0) (timeoutMs : Int32 := -1) : IO (Option Key) := do
  let bytes ← readBytesRaw fd 64 timeoutMs
  if bytes.isEmpty then return none
  return (parseKey bytes).map (·.1)

/-- 讀一批按鍵（一次 read 的全部解析結果）。 -/
def readKeys (fd : Int32 := 0) (timeoutMs : Int32 := -1) : IO (List Key) := do
  let bytes ← readBytesRaw fd 4096 timeoutMs
  return parseKeys bytes

end Tty.Term
