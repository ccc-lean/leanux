/-!
# Proc.Parse — /proc 文字解析工具

純 Lean、無 FFI。/proc 檔案多為「空白分隔欄位」或「key: value」行，
這裡提供共用切分與數字解析，供 Stat/Meminfo/Process/NetDev/System 使用。
-/

namespace Proc

/-- 去掉頭尾空白（Lean 4.36 無 String.trim，自行實作）。 -/
def trimWs (s : String) : String :=
  String.ofList ((s.toList.dropWhile Char.isWhitespace).reverse
    |>.dropWhile Char.isWhitespace |>.reverse)

/-- 以空白（space/tab）切分一行，丟棄空欄位。 -/
def fields (s : String) : List String :=
  ((((s.replace "\t" " ").replace "\r" " ").replace "\n" " ").splitOn " ").filter (· != "")

/-- 非空行清單（去掉行尾 \r）。 -/
def lines (s : String) : List String :=
  (s.splitOn "\n").map (fun l =>
      if l.endsWith "\r" then String.ofList (l.toList.dropLast) else l)
    |>.filter (· != "")

/-- 解析 Nat（只接受十進位數字，空字串失敗）。 -/
def parseNat? (s : String) : Option Nat :=
  if s.isEmpty then none
  else if s.all Char.isDigit then s.toNat? else none

/-- 解析 Int（可帶負號）。/proc/<pid>/stat 有 -1、rss 可為負等欄位。 -/
def parseInt? (s : String) : Option Int :=
  if s.startsWith "-" then
    (parseNat? (s.drop 1).toString).map (fun n => -(n : Int))
  else
    (parseNat? s).map (fun n => (n : Int))

/-- 逐一解析 Nat 清單，任一失敗則整體失敗。 -/
def parseNatList : List String → Option (List Nat)
  | [] => some []
  | s :: rest => do
      let n ← parseNat? s
      let ns ← parseNatList rest
      return n :: ns

/-- 解析十進位小數為 Float（uptime/loadavg 用），如 "5952.47"、"0.49"、"3"。 -/
def parseDecimal? (s : String) : Option Float := do
  let neg := s.startsWith "-"
  let body := if neg then (s.drop 1).toString else s
  match body.splitOn "." with
  | [intPart] =>
      let n ← parseNat? intPart
      return (if neg then -1.0 else 1.0) * n.toFloat
  | [intPart, fracPart] =>
      let n ← parseNat? intPart
      let f ← parseNat? fracPart
      let scale := (10 : Float) ^ fracPart.length.toFloat
      return (if neg then -1.0 else 1.0) * (n.toFloat + f.toFloat / scale)
  | _ => none

/-- 切分 "key: value" 行，回傳 (key.trim, value.trim)；無 ':' 則 none。
    只切第一個 ':'，value 內含 ':'（如 cpuinfo model name）不受影響。 -/
def keyValue (line : String) : Option (String × String) :=
  match line.splitOn ":" with
  | [] => none
  | [_] => none
  | k :: rest => some (trimWs k, trimWs (String.intercalate ":" rest))

/-- 在 (key, value) 清單中查找（取第一個符合者）。 -/
def lookupEntry (key : String) : List (String × Nat) → Option Nat
  | [] => none
  | (k, v) :: rest => if k == key then some v else lookupEntry key rest

/-- 讀檔並以 parse 解析；解析失敗丟 IO error（訊息含路徑）。 -/
def readParsed {α : Type} (path : String) (parse : String → Except String α) : IO α := do
  let content ← IO.FS.readFile path
  match parse content with
  | .ok a => return a
  | .error e => throw (IO.userError s!"{path}: {e}")

end Proc
