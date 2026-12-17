import Svc.Journal
import Tty.Widget

/-!
# Log — log 分析器（leanux v0.4 旗艦應用）

輸入 `Svc.JournalEntry` 列表（journalctl -o json 或 syslog 文字解析而來），
做純函數統計：依 unit / priority 分佈、關鍵字搜尋、時間範圍過濾、
top N 訊息樣板（數字正規化後計數，如 "took 123 ms" 與 "took 45 ms"
歸同一樣板 "took # ms"）。

IO 入口：`analyzeJournal n` 讀 journalctl 最近 n 筆印報告；
`analyzeFile path` 讀 syslog 文字檔（或 journal JSON 行）印報告。
報告表格用 `Tty.Widget.table` 渲染。
-/

namespace Log

open Svc

/-- 把 key 計數 +1 插入計數表（保持首次出現順序）。 -/
def insertCount (k : String) : List (String × Nat) → List (String × Nat)
  | [] => [(k, 1)]
  | (k', c) :: rest => if k' == k then (k', c + 1) :: rest
    else (k', c) :: insertCount k rest

/-- 未排序計數（首次出現順序）。 -/
def countByRaw (key : JournalEntry → String) (entries : List JournalEntry) :
    List (String × Nat) :=
  entries.foldl (fun acc e => insertCount (key e) acc) []

/-- 依 key 計數，次數降冪、同次數依名稱升冪。 -/
def countBy (key : JournalEntry → String) (entries : List JournalEntry) :
    List (String × Nat) :=
  (countByRaw key entries).mergeSort fun a b =>
    if a.2 == b.2 then a.1 ≤ b.1 else b.2 ≤ a.2

/-- 依 unit 統計（無 unit 歸 "(unknown)"）。 -/
def byUnit (entries : List JournalEntry) : List (String × Nat) :=
  countBy (fun e => e.unit.getD "(unknown)") entries

/-- syslog priority 名稱（0=emerg … 7=debug）。 -/
def priorityName : Option Nat → String
  | some 0 => "0 emerg" | some 1 => "1 alert" | some 2 => "2 crit"
  | some 3 => "3 err" | some 4 => "4 warning" | some 5 => "5 notice"
  | some 6 => "6 info" | some 7 => "7 debug"
  | some n => s!"{n} ?"
  | none => "(none)"

/-- 依 priority 統計。 -/
def byPriority (entries : List JournalEntry) : List (String × Nat) :=
  countBy (fun e => priorityName e.priority) entries

/-- 關鍵字搜尋（大小寫不敏感，比對 message 與 unit）。 -/
def search (keyword : String) (entries : List JournalEntry) :
    List JournalEntry :=
  let kw := keyword.toLower
  entries.filter fun e =>
    (e.message.toLower.splitOn kw).length > 1 ||
    ((e.unit.getD "").toLower.splitOn kw).length > 1

/-- 時間範圍過濾（realtimeUsec，含界；無時間戳者：有任一界時排除，
    無界時保留）。 -/
def filterTimeRange (lo hi : Option Nat) (entries : List JournalEntry) :
    List JournalEntry :=
  entries.filter fun e => match e.realtimeUsec with
    | none => lo.isNone && hi.isNone
    | some t => (lo.all (· ≤ t)) && (hi.all (t ≤ ·))

/-- 訊息樣板正規化：連續數字（含小數點後數字）換成 `#`，
    十六進位 0x… 換成 `0x#`。 -/
def normalizeTemplate (msg : String) : String :=
  let rec go : List Char → Bool → List Char
    | [], _ => []
    | c :: rest, inNum =>
      if c.isDigit then
        if inNum then go rest true else '#' :: go rest true
      else if c == '.' && inNum && (rest.head?.any Char.isDigit) then
        go rest true
      else c :: go rest false
  String.ofList (go msg.toList false)

/-- top N 訊息樣板（正規化後計數，降冪）。 -/
def topTemplates (n : Nat) (entries : List JournalEntry) :
    List (String × Nat) :=
  (countBy (fun e => normalizeTemplate e.message) entries).take n

/-! ## syslog 文字解析 -/

private def splitOnce (s : String) (sep : String) : Option (String × String) :=
  match s.splitOn sep with
  | a :: b :: rest => some (a, String.intercalate sep (b :: rest))
  | _ => none

/-- 解析一行 syslog：
    經典格式 `Dec 17 11:48:42 host unit[123]: message`（unit 可無 [pid]），
    或 ISO 格式 `2026-12-17T11:48:42+00:00 host unit[123]: message`。
    經典格式無年份，realtimeUsec 為 none；priority 文字格式不帶，為 none。 -/
def parseSyslogLine (line : String) : Option JournalEntry := do
  let (head, message) ← splitOnce line ": "
  -- head = "<時間> <host> <unit[pid]>"；unit 是最後一個空白分隔 token
  let toks := head.splitOn " " |>.filter (· != "")
  let unitTok ← toks.getLast?
  let host := if toks.length ≥ 2 then toks.getD (toks.length - 2) "" else ""
  let (unit, pid) := match splitOnce unitTok "[" with
    | some (u, rest) => (u, (String.ofList rest.toList.dropLast).toNat?)
    | none => (unitTok, none)
  if unit.isEmpty || toks.length < 3 then none
  else some {
    message, messageBinary := false, realtimeUsec := none
    priority := none, unit := some unit, pid
    hostname := if host.isEmpty then none else some host
    fields := [] }

/-- 解析整份 syslog 文字（無法解析的行跳過）。 -/
def parseSyslog (text : String) : List JournalEntry :=
  (text.splitOn "\n").filterMap parseSyslogLine

/-! ## 報告 -/

private def pct (c total : Nat) : String :=
  if total == 0 then "0%" else s!"{c * 100 / total}%"

private def distTable (title : String) (rows : List (String × Nat))
    (total : Nat) : List String :=
  title :: Tty.Widget.table ["名稱", "筆數", "佔比"]
    (rows.map fun (k, c) => [k, toString c, pct c total])
    [.left, .right, .right]

/-- 產生分析報告文字（總筆數、unit 分佈、priority 分佈、top 10 樣板）。 -/
def report (entries : List JournalEntry) : String :=
  let total := entries.length
  let lines := [s!"log 分析報告：共 {total} 筆", ""]
    ++ distTable "依 unit：" (byUnit entries) total ++ [""]
    ++ distTable "依 priority：" (byPriority entries) total ++ [""]
    ++ distTable "top 10 訊息樣板（數字→#）：" (topTemplates 10 entries) total
  String.intercalate "\n" lines

/-- 讀 journalctl 最近 n 筆並印報告。 -/
def analyzeJournal (n : Nat := 500) : IO Unit := do
  match ← queryJournal n with
  | .error e => IO.eprintln s!"讀取 journal 失敗：{e}"
  | .ok entries => IO.println (report entries)

/-- 讀檔案並印報告：首行以 `{` 開頭視為 journal JSON 行，否則 syslog 文字。 -/
def analyzeFile (path : String) : IO Unit := do
  let text ← IO.FS.readFile path
  let first := (text.splitOn "\n").find? (fun l => !l.isEmpty)
  match first with
  | some l =>
    if l.startsWith "{" then
      match parseJournalJson text with
      | .error e => IO.eprintln s!"解析 journal JSON 失敗：{e}"
      | .ok entries => IO.println (report entries)
    else IO.println (report (parseSyslog text))
  | none => IO.println (report [])

/-! ## 定理：計數總和 = 輸入筆數 -/

/-- 計數表各類筆數總和。 -/
def countSum (xs : List (String × Nat)) : Nat := (xs.map Prod.snd).sum

private theorem countSum_insertCount (k : String) (xs : List (String × Nat)) :
    countSum (insertCount k xs) = countSum xs + 1 := by
  induction xs with
  | nil => rfl
  | cons x xs ih =>
    obtain ⟨k', c⟩ := x
    simp only [insertCount, countSum, List.map_cons, List.sum_cons]
    by_cases h : k' == k
    · rw [ite_eq_left h]; simp only [List.map_cons, List.sum_cons]; omega
    · rw [ite_eq_right h]
      have := ih
      simp only [countSum, List.map_cons, List.sum_cons] at this ⊢
      omega

/-- 依任意 key 計數，各類筆數總和等於輸入總筆數（不漏不重）。 -/
theorem countBy_sum (key : JournalEntry → String)
    (entries : List JournalEntry) :
    countSum (countBy key entries) = entries.length := by
  have hperm := List.mergeSort_perm (countByRaw key entries)
    (fun a b => if a.2 == b.2 then a.1 ≤ b.1 else b.2 ≤ a.2)
  have h1 : countSum (countBy key entries) = countSum (countByRaw key entries) :=
    List.Perm.sum_nat (hperm.map Prod.snd)
  rw [h1]
  have hgen : ∀ (es : List JournalEntry) (acc : List (String × Nat)),
      countSum (es.foldl (fun a e => insertCount (key e) a) acc) =
        countSum acc + es.length := by
    intro es; induction es with
    | nil => intro acc; simp
    | cons e es ih =>
      intro acc; simp only [List.foldl, List.length_cons]
      rw [ih, countSum_insertCount]; omega
  have := hgen entries []
  simpa [countByRaw, countSum] using this

end Log
