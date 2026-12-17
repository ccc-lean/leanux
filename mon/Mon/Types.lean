/-!
# Mon.Types — 監控棧共用型別（leanux v1.9）

`Sample` 是全棧的貨幣：一筆帶 label 的時序取樣。
時間一律 epoch 毫秒（Nat），值一律 Float（counter/gauge 不分，
語意由 metric 名稱與 TYPE metadata 表達，比照 Prometheus）。
-/

namespace Mon

/-- 一筆取樣：metric 名 + label 集 + epoch 毫秒 + 值。 -/
structure Sample where
  name : String
  labels : List (String × String) := []
  tsMs : Nat
  value : Float
deriving Repr, Inhabited

namespace Sample

/-- label 依 key 排序（series 身份的正規化；同 key 保留原相對序）。 -/
def sortedLabels (s : Sample) : List (String × String) :=
  s.labels.mergeSort (fun a b => a.1 ≤ b.1)

/-- label 值跳脫（Prometheus exposition 規則：`\`、`"`、換行）。 -/
def escapeLabelValue (v : String) : String :=
  v.foldl (fun acc c =>
    acc ++ match c with
      | '\\' => "\\\\"
      | '"' => "\\\""
      | '\n' => "\\n"
      | _ => String.singleton c) ""

/-- series 身份鍵：`name{k="v",...}`（label 已排序），無 label 時就是 name。
    Store 以此鍵區分 series；同鍵即同 series。 -/
def seriesKey (s : Sample) : String :=
  match s.sortedLabels with
  | [] => s.name
  | ls =>
      s.name ++ "{" ++
        String.intercalate ","
          (ls.map (fun (k, v) => k ++ "=\"" ++ escapeLabelValue v ++ "\"")) ++
        "}"

/-- 加/覆寫一個 label（同 key 先移除再加），scrape 時貼 job/instance 用。 -/
def withLabel (s : Sample) (k v : String) : Sample :=
  { s with labels := (k, v) :: s.labels.filter (fun p => p.1 != k) }

theorem sortedLabels_perm (s : Sample) : s.sortedLabels.Perm s.labels :=
  List.mergeSort_perm _ _

theorem sortedLabels_length (s : Sample) :
    s.sortedLabels.length = s.labels.length :=
  (sortedLabels_perm s).length_eq

theorem seriesKey_no_labels (s : Sample) (h : s.labels = []) :
    s.seriesKey = s.name := by
  simp [seriesKey, sortedLabels, h]

theorem withLabel_name (s : Sample) (k v : String) :
    (s.withLabel k v).name = s.name := rfl

theorem withLabel_tsMs (s : Sample) (k v : String) :
    (s.withLabel k v).tsMs = s.tsMs := rfl

end Sample

/-- 解析 Float 字面：`[-+]?digits[.digits][eE[-+]digits]`，
    另接受 Prometheus 的 `+Inf` / `-Inf` / `Inf` / `NaN`。
    純函數；格式不合回 none（不接受空字串、裸 `.`、尾隨垃圾）。 -/
def parseFloat? (s : String) : Option Float := do
  match s with
  | "+Inf" | "Inf" => return (1.0 / 0.0)
  | "-Inf" => return (-1.0 / 0.0)
  | "NaN" => return (0.0 / 0.0)
  | _ => pure ()
  let (neg, rest) :=
    if s.startsWith "-" then (true, (s.drop 1).toString)
    else if s.startsWith "+" then (false, (s.drop 1).toString)
    else (false, s)
  -- 切 exponent
  let (mantissa, exp) ← match rest.splitOn "e" with
    | [m] => match m.splitOn "E" with
        | [m'] => some (m', 0)
        | [m', e] => do
            let ev ← parseSignedNat? e
            some (m', ev)
        | _ => none
    | [m, e] => do
        let ev ← parseSignedNat? e
        some (m, ev)
    | _ => none
  let (intPart, fracPart) ← match mantissa.splitOn "." with
    | [i] => some (i, "")
    | [i, f] => some (i, f)
    | _ => none
  if intPart.isEmpty && fracPart.isEmpty then none
  else if !(intPart.all Char.isDigit && fracPart.all Char.isDigit) then none
  else
    let iv := (intPart.toNat?.getD 0).toFloat
    let fv := if fracPart.isEmpty then 0.0
              else (fracPart.toNat?.getD 0).toFloat /
                   (10.0 : Float) ^ fracPart.length.toFloat
    let v := (iv + fv) * (10.0 : Float) ^ exp.toFloat
    return if neg then -v else v
where
  parseSignedNat? (e : String) : Option Int :=
    if e.startsWith "-" then (e.drop 1).toString.toNat?.map (fun n => -(n : Int))
    else if e.startsWith "+" then (e.drop 1).toString.toNat?.map (fun n => (n : Int))
    else e.toNat?.map (fun n => (n : Int))

/-- 現在 epoch 毫秒：/proc/stat btime（開機 epoch 秒）+ /proc/uptime。
    純檔案讀取、無 FFI；精度受 uptime 小數位數限制（通常 10ms）。 -/
def nowEpochMs : IO Nat := do
  let stat ← IO.FS.readFile "/proc/stat"
  let up ← IO.FS.readFile "/proc/uptime"
  let btime := (stat.splitOn "\n").findSome? (fun l =>
    if l.startsWith "btime " then (l.drop 6).toString.trimAscii.toString.toNat?
    else none) |>.getD 0
  let upSec := (parseFloat? ((up.splitOn " ").head?.getD "0")).getD 0.0
  return btime * 1000 + (upSec * 1000.0).toUInt64.toNat

end Mon
