import Proc.Parse

/-!
# Svc.Journal — journalctl -o json 解析與查詢封裝（leanux v0.3）

- 純 Lean JSON 子集解析器（object/array/string/number/bool/null，
  string 含 \" \\ \/ \b \f \n \r \t \uXXXX 跳脫）。
- `JournalEntry`：擷取常用欄位（MESSAGE、__REALTIME_TIMESTAMP、
  PRIORITY、_SYSTEMD_UNIT/UNIT、_PID、_HOSTNAME），其餘欄位保留在
  `fields` 供查詢。MESSAGE 為 byte array（二進位訊息）時以
  Latin-1 方式還原為字串並標記 `messageBinary`。
- `queryJournal`：封裝 `journalctl --no-pager -o json -n N [unit]`。
  VM 環境（2026-12-17 實測）：systemd 255 為 PID 1、journal 有真實
  資料，查詢可測；無 systemd/journal 的環境回傳 error 說明。
- 直接讀 journal 檔案格式（systemd-journal file format）不在 v0.3 範圍。
-/

namespace Svc

/-- JSON 值（子集，足夠 journal -o json 輸出）。 -/
inductive Json where
  | null
  | bool (b : Bool)
  | num (s : String)
  | str (s : String)
  | arr (xs : List Json)
  | obj (kvs : List (String × Json))
deriving Repr, Inhabited

namespace Json

def get? : Json → String → Option Json
  | .obj kvs, k => (kvs.find? (·.1 == k)).map (·.2)
  | _, _ => none

def asString? : Json → Option String
  | .str s => some s
  | .num s => some s
  | _ => none

end Json

private structure PState where
  chars : List Char
  pos : Nat

private def peek (s : PState) : Option Char := s.chars.head?
private def adv (s : PState) : PState := ⟨s.chars.tail!, s.pos + 1⟩

private partial def skipWs (s : PState) : PState :=
  match peek s with
  | some c => if c.isWhitespace then skipWs (adv s) else s
  | none => s

private def hexVal (c : Char) : Option Nat :=
  if '0' ≤ c && c ≤ '9' then some (c.toNat - '0'.toNat)
  else if 'a' ≤ c && c ≤ 'f' then some (c.toNat - 'a'.toNat + 10)
  else if 'A' ≤ c && c ≤ 'F' then some (c.toNat - 'A'.toNat + 10)
  else none

private partial def parseStringChars (s : PState) (acc : List Char) :
    Except String (String × PState) :=
  match peek s with
  | none => throw "JSON string 未結束"
  | some '"' => return (String.ofList acc.reverse, adv s)
  | some '\\' =>
    let s := adv s
    match peek s with
    | none => throw "JSON 跳脫未結束"
    | some e =>
      let simple : Option Char := match e with
        | '"' => some '"' | '\\' => some '\\' | '/' => some '/'
        | 'b' => some '\x08' | 'f' => some '\x0c' | 'n' => some '\n'
        | 'r' => some '\r' | 't' => some '\t' | _ => none
      match simple with
      | some c => parseStringChars (adv s) (c :: acc)
      | none =>
        if e == 'u' then
          let hex := (adv s).chars.take 4
          if hex.length != 4 then throw "JSON \\u 跳脫長度不足"
          else
            let vals := hex.map hexVal
            if vals.any (·.isNone) then throw "JSON \\u 跳脫非十六進位"
            else
              let code := vals.foldl (fun a v => a * 16 + v.getD 0) 0
              let s' : PState := ⟨(adv s).chars.drop 4, s.pos + 5⟩
              parseStringChars s' (Char.ofNat code :: acc)
        else throw s!"JSON 未知跳脫 \\{e}"
  | some c => parseStringChars (adv s) (c :: acc)

private partial def parseValue (s : PState) : Except String (Json × PState) := do
  let s := skipWs s
  match peek s with
  | none => throw "JSON 提前結束"
  | some '{' =>
    let rec loopObj (s : PState) (acc : List (String × Json)) :
        Except String (Json × PState) := do
      let s := skipWs s
      match peek s with
      | some '}' => return (.obj acc.reverse, adv s)
      | some '"' =>
        let (k, s) ← parseStringChars (adv s) []
        let s := skipWs s
        if peek s != some ':' then throw "JSON object 缺少 :"
        let (v, s) ← parseValue (adv s)
        let s := skipWs s
        match peek s with
        | some ',' => loopObj (adv s) ((k, v) :: acc)
        | some '}' => return (.obj ((k, v) :: acc).reverse, adv s)
        | _ => throw "JSON object 缺少 , 或 }"
      | _ => throw "JSON object key 必須是 string"
    loopObj (adv s) []
  | some '[' =>
    let rec loopArr (s : PState) (acc : List Json) :
        Except String (Json × PState) := do
      let s := skipWs s
      if peek s == some ']' then return (.arr acc.reverse, adv s)
      let (v, s) ← parseValue s
      let s := skipWs s
      match peek s with
      | some ',' => loopArr (adv s) (v :: acc)
      | some ']' => return (.arr (v :: acc).reverse, adv s)
      | _ => throw "JSON array 缺少 , 或 ]"
    loopArr (adv s) []
  | some '"' =>
    let (str, s) ← parseStringChars (adv s) []
    return (.str str, s)
  | some c =>
    let rest := String.ofList s.chars
    if rest.startsWith "true" then
      return (.bool true, ⟨s.chars.drop 4, s.pos + 4⟩)
    else if rest.startsWith "false" then
      return (.bool false, ⟨s.chars.drop 5, s.pos + 5⟩)
    else if rest.startsWith "null" then
      return (.null, ⟨s.chars.drop 4, s.pos + 4⟩)
    else if c == '-' || c.isDigit then
      let numChars := s.chars.takeWhile fun ch =>
        ch.isDigit || ch == '-' || ch == '+' || ch == '.' || ch == 'e' || ch == 'E'
      return (.num (String.ofList numChars),
        ⟨s.chars.drop numChars.length, s.pos + numChars.length⟩)
    else throw s!"JSON 無法解析的字元：{c}"

/-- 解析一份 JSON 文字（尾隨空白允許，其餘尾隨內容報錯）。 -/
def parseJson (text : String) : Except String Json := do
  let (v, s) ← parseValue ⟨text.toList, 0⟩
  let s := skipWs s
  if s.chars.isEmpty then return v
  else throw s!"JSON 尾隨多餘內容（位置 {s.pos}）"

/-- 一筆 journal 記錄的常用欄位 + 全部原始欄位。 -/
structure JournalEntry where
  message : String
  messageBinary : Bool
  realtimeUsec : Option Nat
  priority : Option Nat
  unit : Option String
  pid : Option Nat
  hostname : Option String
  fields : List (String × Json)
deriving Repr, Inhabited

private def natOfString? (s : String) : Option Nat := s.toNat?

/-- 由 JSON object 建 JournalEntry。 -/
def journalEntryOfJson (j : Json) : Except String JournalEntry := do
  let .obj kvs := j | throw "journal 記錄不是 JSON object"
  let get k := (j.get? k).bind Json.asString?
  let (message, binary) := match j.get? "MESSAGE" with
    | some (.str s) => (s, false)
    | some (.arr xs) =>
      -- 二進位訊息：byte array，以 Latin-1 還原
      (String.ofList (xs.filterMap fun x => x.asString?.bind natOfString?
        |>.map Char.ofNat), true)
    | _ => ("", false)
  return {
    message, messageBinary := binary
    realtimeUsec := (get "__REALTIME_TIMESTAMP").bind natOfString?
    priority := (get "PRIORITY").bind natOfString?
    unit := get "_SYSTEMD_UNIT" <|> get "UNIT"
    pid := (get "_PID").bind natOfString?
    hostname := get "_HOSTNAME"
    fields := kvs }

/-- 解析 journalctl -o json 輸出（每行一個 JSON object）。 -/
def parseJournalJson (text : String) : Except String (List JournalEntry) := do
  let lines := text.splitOn "\n" |>.filter (fun l => !(Proc.trimWs l).isEmpty)
  lines.mapM fun l => parseJson l >>= journalEntryOfJson

/-- 查詢 journal：`journalctl --no-pager -o json -n <count> [-u unit]`。
    journalctl 不存在或失敗時回 error（含 stderr），不假裝成功。 -/
def queryJournal (count : Nat := 20) (unit : Option String := none) :
    IO (Except String (List JournalEntry)) := do
  let args := #["--no-pager", "-o", "json", "-n", toString count] ++
    (match unit with | some u => #["-u", u] | none => #[])
  try
    let out ← IO.Process.output { cmd := "journalctl", args }
    if out.exitCode != 0 then
      return .error s!"journalctl 失敗（exit {out.exitCode}）：{Proc.trimWs out.stderr}"
    return parseJournalJson out.stdout
  catch e =>
    return .error s!"無法執行 journalctl：{e}"

end Svc
