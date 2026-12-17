import Mon.Types

/-!
# Mon.Store — 時序儲存（leanux v1.9）

純函數核心 + 薄 IO：
- 記憶體：`Store` = series 清單，每 series 一個依時間排序的點陣列，
  容量上限 capPerSeries（ring 語意：滿了丟最舊）。
- 持久化：append-log，一行一筆 sample，值以 Float bits 十六進位存
  （roundtrip bit 精確）；`loadLog` 重播、`compactLog` 依 retention 重寫。
- 查詢：range / rate（counter reset 感知）/ avg / min / max / last。
- Downsample：任意寬度 bucket（1m/5m/1h 預設常數），count/avg/min/max/last。
- Retention：`prune` 丟 cutoff 之前的點（空 series 一併移除）。
-/

namespace Mon

/-- 時序上一個點。 -/
structure Point where
  tsMs : Nat
  value : Float
deriving Repr, Inhabited

/-- 一條 series：身份（name+labels）+ 依 tsMs 遞增的點。 -/
structure Series where
  name : String
  labels : List (String × String)
  points : Array Point
deriving Repr, Inhabited

namespace Series

/-- series 身份鍵（與 Sample.seriesKey 同規則）。 -/
def key (s : Series) : String :=
  Sample.seriesKey { name := s.name, labels := s.labels, tsMs := 0, value := 0 }

/-- 插入一個點：同 ts 覆寫、亂序插入維持排序、超過 cap 丟最舊。 -/
def insertPoint (cap : Nat) (s : Series) (p : Point) : Series :=
  let pts := s.points.filter (·.tsMs != p.tsMs)
  let merged := pts.filter (·.tsMs < p.tsMs) ++ #[p] ++
    pts.filter (·.tsMs ≥ p.tsMs)
  { s with points := if merged.size > cap
                     then merged.extract (merged.size - cap) merged.size
                     else merged }

/-- 插入後點數不超過 cap（ring 上限，無條件成立）。 -/
theorem insertPoint_size_le_cap (cap : Nat) (s : Series) (p : Point) :
    (s.insertPoint cap p).points.size ≤ cap := by
  unfold insertPoint
  dsimp only
  split
  · rw [Array.size_extract]
    omega
  · omega

end Series

/-- 時序庫：series 清單 + 每 series 容量上限。 -/
structure Store where
  series : List Series := []
  capPerSeries : Nat := 10000
deriving Repr, Inhabited

namespace Store

/-- 空庫（cap 預設 10000 點/series，15s scrape 約 41 小時）。 -/
def empty (capPerSeries : Nat := 10000) : Store := { capPerSeries }

/-- 插入一筆 sample（依 seriesKey 找 series，沒有就建）。 -/
def insert (st : Store) (s : Sample) : Store :=
  let k := s.seriesKey
  if st.series.any (fun ser => ser.key == k) then
    { st with series := st.series.map (fun ser =>
        if ser.key == k
        then ser.insertPoint st.capPerSeries { tsMs := s.tsMs, value := s.value }
        else ser) }
  else
    { st with series := st.series ++
        [{ name := s.name, labels := s.sortedLabels,
           points := #[{ tsMs := s.tsMs, value := s.value }] }] }

/-- 批次插入。 -/
def insertMany (st : Store) (samples : Array Sample) : Store :=
  samples.foldl insert st

/-- 依 name+labels 查 series（labels 順序不拘）。 -/
def find? (st : Store) (name : String)
    (labels : List (String × String) := []) : Option Series :=
  let k := Sample.seriesKey { name, labels, tsMs := 0, value := 0 }
  st.series.find? (fun ser => ser.key == k)

/-- 依 metric 名查全部 series（dashboard 列舉用）。 -/
def byName (st : Store) (name : String) : List Series :=
  st.series.filter (·.name == name)

/-- 全部 metric 名（去重、排序）。 -/
def metricNames (st : Store) : List String :=
  (st.series.map (·.name)).mergeSort (· ≤ ·) |>.eraseReps

/-- 總點數。 -/
def totalPoints (st : Store) : Nat :=
  st.series.foldl (fun acc s => acc + s.points.size) 0

/-- Retention：丟掉 tsMs < cutoffMs 的點，空 series 移除。 -/
def prune (st : Store) (cutoffMs : Nat) : Store :=
  { st with series := (st.series.map (fun s =>
      { s with points := s.points.filter (·.tsMs ≥ cutoffMs) }))
      |>.filter (fun s => !s.points.isEmpty) }

theorem prune_points_ge (st : Store) (cutoffMs : Nat)
    (ser : Series) (h : ser ∈ (st.prune cutoffMs).series)
    (p : Point) (hp : p ∈ ser.points) : p.tsMs ≥ cutoffMs := by
  unfold prune at h
  simp only [List.mem_filter, List.mem_map] at h
  obtain ⟨⟨orig, _, rfl⟩, _⟩ := h
  simp only [Array.mem_filter] at hp
  exact of_decide_eq_true hp.2

end Store

/-! ## 查詢（對點陣列的純函數） -/

/-- 時間範圍查詢 [fromMs, toMs]（含端點）。 -/
def queryRange (points : Array Point) (fromMs toMs : Nat) : Array Point :=
  points.filter (fun p => fromMs ≤ p.tsMs && p.tsMs ≤ toMs)

theorem queryRange_mem (points : Array Point) (fromMs toMs : Nat)
    (p : Point) (h : p ∈ queryRange points fromMs toMs) :
    fromMs ≤ p.tsMs ∧ p.tsMs ≤ toMs := by
  unfold queryRange at h
  rw [Array.mem_filter] at h
  simp only [Bool.and_eq_true, decide_eq_true_eq] at h
  exact h.2

/-- 最後一個點（陣列已排序時即最新）。 -/
def last? (points : Array Point) : Option Point := points.back?

/-- 平均（空回 none）。 -/
def avg? (points : Array Point) : Option Float :=
  if points.isEmpty then none
  else some (points.foldl (fun acc p => acc + p.value) 0.0 / points.size.toFloat)

/-- 最大值（空回 none；NaN 點不參與比較、視同不存在）。 -/
def max? (points : Array Point) : Option Float :=
  points.foldl (fun acc p =>
    if p.value.isNaN then acc
    else match acc with
      | none => some p.value
      | some m => some (max m p.value)) none

/-- 最小值（空回 none；NaN 同 max?）。 -/
def min? (points : Array Point) : Option Float :=
  points.foldl (fun acc p =>
    if p.value.isNaN then acc
    else match acc with
      | none => some p.value
      | some m => some (min m p.value)) none

/-- Counter rate（每秒增量）：逐段加正增量，值變小視為 counter reset
    （重啟歸零，該段以新值本身計，比照 Prometheus rate 的 reset 處理）。
    點數 < 2 或時間跨度 0 回 none。不做外推。 -/
def rate? (points : Array Point) : Option Float := do
  if points.size < 2 then none
  let first ← points[0]?
  let last ← points.back?
  if last.tsMs ≤ first.tsMs then none
  let mut total := 0.0
  let mut prev := first
  for p in points.extract 1 points.size do
    total := total + (if p.value ≥ prev.value
                      then p.value - prev.value else p.value)
    prev := p
  return total / ((last.tsMs - first.tsMs).toFloat / 1000.0)

/-! ## Downsample -/

/-- bucket 寬度常數（毫秒）。 -/
def bucket1m : Nat := 60 * 1000
def bucket5m : Nat := 5 * 60 * 1000
def bucket1h : Nat := 60 * 60 * 1000

/-- ts 所屬 bucket 起點（對齊 epoch）。 -/
def bucketStart (widthMs tsMs : Nat) : Nat := tsMs - tsMs % widthMs

theorem bucketStart_le (widthMs tsMs : Nat) : bucketStart widthMs tsMs ≤ tsMs := by
  unfold bucketStart; omega

theorem lt_bucketStart_add (widthMs tsMs : Nat) (h : 0 < widthMs) :
    tsMs < bucketStart widthMs tsMs + widthMs := by
  unfold bucketStart
  have := Nat.mod_lt tsMs h
  omega

/-- 一個 downsample bucket 的聚合。 -/
structure Bucket where
  startMs : Nat
  count : Nat
  avg : Float
  min : Float
  max : Float
  last : Float
deriving Repr, Inhabited

/-- 把點依 widthMs 分 bucket 聚合（輸入須依 ts 排序，Store 保證）。
    空 bucket 不產生（圖表端自行補洞）。 -/
def downsample (points : Array Point) (widthMs : Nat) : Array Bucket := Id.run do
  if widthMs == 0 then return #[]
  let mut result : Array Bucket := #[]
  let mut curStart : Option Nat := none
  let mut count := 0
  let mut sum := 0.0
  let mut mn := 0.0
  let mut mx := 0.0
  let mut lastV := 0.0
  for p in points do
    let b := bucketStart widthMs p.tsMs
    match curStart with
    | some s =>
        if b != s then
          result := result.push
            { startMs := s, count, avg := sum / count.toFloat,
              min := mn, max := mx, last := lastV }
          curStart := some b
          count := 1; sum := p.value; mn := p.value; mx := p.value
          lastV := p.value
        else
          count := count + 1
          sum := sum + p.value
          mn := min mn p.value
          mx := max mx p.value
          lastV := p.value
    | none =>
        curStart := some b
        count := 1; sum := p.value; mn := p.value; mx := p.value
        lastV := p.value
  if let some s := curStart then
    result := result.push
      { startMs := s, count, avg := sum / count.toFloat,
        min := mn, max := mx, last := lastV }
  return result

/-! ## Append-log 持久化

一行一筆，tab 分隔：`tsMs \t valueBitsHex \t name \t k=v;k=v`
name/label 的 `%`、tab、換行、`;`、`=` 以 %XX 跳脫。
值存 Float.toBits 十六進位，roundtrip bit 精確（含 NaN/Inf）。 -/

private def hexDigit (n : Nat) : Char :=
  if n < 10 then Char.ofNat ('0'.toNat + n)
  else Char.ofNat ('a'.toNat + (n - 10))

private def toHex (n : Nat) : String :=
  if n == 0 then "0"
  else Id.run do
    let mut s := ""
    let mut m := n
    while m > 0 do
      s := String.singleton (hexDigit (m % 16)) ++ s
      m := m / 16
    return s

private def fromHex? (s : String) : Option Nat :=
  if s.isEmpty then none
  else s.toList.foldl (fun acc c =>
    acc.bind (fun n =>
      let d := if c.isDigit then some (c.toNat - '0'.toNat)
               else if 'a' ≤ c && c ≤ 'f' then some (c.toNat - 'a'.toNat + 10)
               else if 'A' ≤ c && c ≤ 'F' then some (c.toNat - 'A'.toNat + 10)
               else none
      d.map (fun d => n * 16 + d))) (some 0)

private def escapeField (s : String) : String :=
  s.foldl (fun acc c =>
    acc ++ match c with
      | '%' => "%25"
      | '\t' => "%09"
      | '\n' => "%0a"
      | ';' => "%3b"
      | '=' => "%3d"
      | _ => String.singleton c) ""

private def unescapeField (s : String) : String := Id.run do
  let mut acc := ""
  let mut cs := s.toList
  while !cs.isEmpty do
    match cs with
    | '%' :: a :: b :: rest =>
        match fromHex? (String.ofList [a, b]) with
        | some n => acc := acc ++ String.singleton (Char.ofNat n); cs := rest
        | none => acc := acc ++ "%"; cs := a :: b :: rest
    | c :: rest => acc := acc ++ String.singleton c; cs := rest
    | [] => pure ()
  return acc

/-- sample → log 行（不含換行）。 -/
def encodeLogLine (s : Sample) : String :=
  toString s.tsMs ++ "\t" ++ toHex s.value.toBits.toNat ++ "\t" ++
    escapeField s.name ++ "\t" ++
    String.intercalate ";"
      (s.sortedLabels.map (fun (k, v) =>
        escapeField k ++ "=" ++ escapeField v))

/-- log 行 → sample；格式不合回 none。 -/
def decodeLogLine (line : String) : Option Sample := do
  match line.splitOn "\t" with
  | [ts, bits, name, labels] =>
      let tsMs ← ts.toNat?
      let bitsNat ← fromHex? bits
      let labelList ← (if labels.isEmpty then some []
        else (labels.splitOn ";").mapM (fun kv =>
          match kv.splitOn "=" with
          | [k, v] => some (unescapeField k, unescapeField v)
          | _ => none))
      return { name := unescapeField name, labels := labelList, tsMs,
               value := Float.ofBits bitsNat.toUInt64 }
  | _ => none

/-- append 一批 samples 到 log 檔（不存在則建立）。 -/
def appendLog (path : String) (samples : Array Sample) : IO Unit := do
  let h ← IO.FS.Handle.mk path .append
  for s in samples do
    h.putStrLn (encodeLogLine s)
  h.flush

/-- 重播 log 建 Store；回 (store, 跳過的壞行數)。檔不存在回空庫。 -/
def loadLog (path : String) (capPerSeries : Nat := 10000) :
    IO (Store × Nat) := do
  if !(← System.FilePath.pathExists path) then
    return (Store.empty capPerSeries, 0)
  let content ← IO.FS.readFile path
  let mut st := Store.empty capPerSeries
  let mut bad := 0
  for line in content.splitOn "\n" do
    if line.isEmpty then pure ()
    else match decodeLogLine line with
      | some s => st := st.insert s
      | none => bad := bad + 1
  return (st, bad)

/-- 依 retention 重寫 log（prune 後全部點寫回，覆寫原檔）。
    先寫 .tmp 再 rename，避免中途崩潰毀檔。 -/
def compactLog (path : String) (cutoffMs : Nat)
    (capPerSeries : Nat := 10000) : IO Store := do
  let (st, _) ← loadLog path capPerSeries
  let st := st.prune cutoffMs
  let tmp := path ++ ".tmp"
  let h ← IO.FS.Handle.mk tmp .write
  for ser in st.series do
    for p in ser.points do
      h.putStrLn (encodeLogLine
        { name := ser.name, labels := ser.labels,
          tsMs := p.tsMs, value := p.value })
  h.flush
  IO.FS.rename tmp path
  return st

end Mon
