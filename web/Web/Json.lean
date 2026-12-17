/-! # Web.Json — 純 Lean JSON 解析與產生（leanux v0.5）
    物件/陣列/字串/數字/bool/null。數字保留原始文字，避免 Float 往返失真。 -/
namespace Web

inductive Json where
  | null
  | bool (b : Bool)
  | num (raw : String)
  | str (s : String)
  | arr (items : List Json)
  | obj (fields : List (String × Json))
deriving Repr, BEq, Inhabited

namespace Json

def get? : Json → String → Option Json
  | .obj fields, key => (fields.find? (·.1 == key)).map (·.2)
  | _, _ => none

def asString? : Json → Option String
  | .str s => some s | _ => none

def asInt? : Json → Option Int
  | .num raw => raw.toInt? | _ => none

/-- 字串跳脫（產生 JSON 用）。 -/
def escapeStr (s : String) : String := Id.run do
  let mut out := "\""
  for c in s.toList do
    out := out ++ match c with
      | '"' => "\\\"" | '\\' => "\\\\" | '\n' => "\\n" | '\r' => "\\r"
      | '\t' => "\\t" | '\x08' => "\\b" | '\x0c' => "\\f"
      | c => if c.toNat < 0x20 then
          let hex := "0123456789abcdef".toList
          "\\u00" ++ String.ofList [hex.getD (c.toNat / 16) '0', hex.getD (c.toNat % 16) '0']
        else String.ofList [c]
  return out ++ "\""

partial def render : Json → String
  | .null => "null"
  | .bool b => if b then "true" else "false"
  | .num raw => raw
  | .str s => escapeStr s
  | .arr items => "[" ++ String.intercalate "," (items.map render) ++ "]"
  | .obj fields => "{" ++ String.intercalate ","
      (fields.map fun (k, v) => escapeStr k ++ ":" ++ render v) ++ "}"

/-! ## 解析（List Char 遞迴下降，fuel = 輸入長度保證終止） -/

private def isWs (c : Char) : Bool := c == ' ' || c == '\t' || c == '\n' || c == '\r'
private def skipWs : List Char → List Char
  | c :: rest => if isWs c then skipWs rest else c :: rest
  | [] => []

private def hexVal (c : Char) : Option Nat :=
  if '0' ≤ c && c ≤ '9' then some (c.toNat - '0'.toNat)
  else if 'a' ≤ c && c ≤ 'f' then some (c.toNat - 'a'.toNat + 10)
  else if 'A' ≤ c && c ≤ 'F' then some (c.toNat - 'A'.toNat + 10)
  else none

/-- 解析字串內容（開頭引號已消耗），回 (字串, 剩餘)。 -/
private def parseStrChars : Nat → List Char → List Char → Option (String × List Char)
  | 0, _, _ => none
  | _ + 1, [], _ => none
  | _ + 1, '"' :: rest, acc => some (String.ofList acc.reverse, rest)
  | fuel + 1, '\\' :: c :: rest, acc =>
    match c with
    | '"' => parseStrChars fuel rest ('"' :: acc)
    | '\\' => parseStrChars fuel rest ('\\' :: acc)
    | '/' => parseStrChars fuel rest ('/' :: acc)
    | 'n' => parseStrChars fuel rest ('\n' :: acc)
    | 'r' => parseStrChars fuel rest ('\r' :: acc)
    | 't' => parseStrChars fuel rest ('\t' :: acc)
    | 'b' => parseStrChars fuel rest ('\x08' :: acc)
    | 'f' => parseStrChars fuel rest ('\x0c' :: acc)
    | 'u' => match rest with
      | a :: b :: d :: e :: rest' =>
        match hexVal a, hexVal b, hexVal d, hexVal e with
        | some w, some x, some y, some z =>
          parseStrChars fuel rest' (Char.ofNat (w * 4096 + x * 256 + y * 16 + z) :: acc)
        | _, _, _, _ => none
      | _ => none
    | _ => none
  | fuel + 1, c :: rest, acc => parseStrChars fuel rest (c :: acc)

private def isNumChar (c : Char) : Bool :=
  c.isDigit || c == '-' || c == '+' || c == '.' || c == 'e' || c == 'E'

mutual
private def parseValue : Nat → List Char → Option (Json × List Char)
  | 0, _ => none
  | fuel + 1, cs =>
    match skipWs cs with
    | 'n' :: 'u' :: 'l' :: 'l' :: rest => some (.null, rest)
    | 't' :: 'r' :: 'u' :: 'e' :: rest => some (.bool true, rest)
    | 'f' :: 'a' :: 'l' :: 's' :: 'e' :: rest => some (.bool false, rest)
    | '"' :: rest => (parseStrChars fuel rest []).map fun (s, r) => (.str s, r)
    | '[' :: rest => parseArr fuel (skipWs rest) []
    | '{' :: rest => parseObj fuel (skipWs rest) []
    | c :: _ =>
      if c == '-' || c.isDigit then
        let (numCs, rest) := (skipWs cs).span isNumChar
        if numCs.isEmpty then none else some (.num (String.ofList numCs), rest)
      else none
    | [] => none

private def parseArr : Nat → List Char → List Json → Option (Json × List Char)
  | 0, _, _ => none
  | _ + 1, ']' :: rest, acc => some (.arr acc.reverse, rest)
  | fuel + 1, cs, acc => do
    let (v, rest) ← parseValue fuel cs
    match skipWs rest with
    | ',' :: rest' => parseArr fuel (skipWs rest') (v :: acc)
    | ']' :: rest' => some (.arr (v :: acc).reverse, rest')
    | _ => none

private def parseObj : Nat → List Char → List (String × Json) →
    Option (Json × List Char)
  | 0, _, _ => none
  | _ + 1, '}' :: rest, acc => some (.obj acc.reverse, rest)
  | fuel + 1, '"' :: rest, acc => do
    let (key, rest₁) ← parseStrChars fuel rest []
    match skipWs rest₁ with
    | ':' :: rest₂ =>
      let (v, rest₃) ← parseValue fuel rest₂
      match skipWs rest₃ with
      | ',' :: rest₄ => parseObj fuel (skipWs rest₄) ((key, v) :: acc)
      | '}' :: rest₄ => some (.obj ((key, v) :: acc).reverse, rest₄)
      | _ => none
    | _ => none
  | _ + 1, _, _ => none
end

/-- 解析 JSON 文字（尾隨非空白字元視為錯誤）。 -/
def parse (s : String) : Option Json := do
  let (v, rest) ← parseValue (s.length + 1) s.toList
  if (skipWs rest).isEmpty then some v else none

/-- 往返樣本定理。 -/
theorem parse_render_sample :
    (parse (render (.obj [("a", .num "1"), ("b", .arr [.bool true, .null])])) ==
      some (.obj [("a", .num "1"), ("b", .arr [.bool true, .null])])) = true := by
  native_decide

end Json
end Web
