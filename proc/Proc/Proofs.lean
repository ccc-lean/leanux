import Proc.Parse
import Proc.Meminfo
import Proc.Stat

/-!
# Proc.Proofs — proc 層性質定理

無 sorry、只用標準公理（propext / Classical.choice / Quot.sound 以內）。
-/

namespace Proc

/-- parseNatList 成功時，結果長度與輸入相同（不丟欄位、不增欄位）。 -/
theorem parseNatList_length {l : List String} {ns : List Nat}
    (h : parseNatList l = some ns) : ns.length = l.length := by
  induction l generalizing ns with
  | nil =>
      simp [parseNatList] at h
      simp [h]
  | cons s rest ih =>
      unfold parseNatList at h
      cases hn : parseNat? s with
      | none => simp [hn] at h
      | some n =>
          cases hr : parseNatList rest with
          | none => simp [hn, hr] at h
          | some ns' =>
              simp [hn, hr] at h
              simp [← h, ih hr]

/-- lookupEntry 命中清單首項的 key 時回傳其 value（meminfo 欄位查找基礎）。 -/
theorem lookupEntry_head (k : String) (v : Nat) (rest : List (String × Nat)) :
    lookupEntry k ((k, v) :: rest) = some v := by
  simp [lookupEntry]

/-- lookupEntry 對空清單回 none。 -/
theorem lookupEntry_nil (k : String) :
    lookupEntry k [] = none := rfl

/-- CpuTimes.busy 不超過 total（使用率分子不超分母）。 -/
theorem CpuTimes.busy_le_total (c : CpuTimes) : c.busy ≤ c.total := by
  unfold CpuTimes.busy
  omega

/-- Meminfo.used 不超過 memTotal（memAvailable 為 Nat，相減截斷）。 -/
theorem Meminfo.used_le_total (m : Meminfo) : m.used ≤ m.memTotal := by
  unfold Meminfo.used
  omega

end Proc
