import Proc.Parse

/-!
# Proc.Meminfo — /proc/meminfo 解析

原始單位 kB（實際為 KiB），本模組一律轉成 bytes。
保留 entries 原始清單（key → bytes）供查任意欄位。
-/

namespace Proc

/-- /proc/meminfo 解析結果（單位 bytes）。 -/
structure Meminfo where
  memTotal : Nat
  memFree : Nat
  memAvailable : Nat
  buffers : Nat
  cached : Nat
  swapCached : Nat
  active : Nat
  inactive : Nat
  swapTotal : Nat
  swapFree : Nat
  dirty : Nat
  writeback : Nat
  shmem : Nat
  slab : Nat
  /-- 全部欄位（key → bytes），含未列入上方的欄位。 -/
  entries : List (String × Nat)
deriving Repr, Inhabited

namespace Meminfo

/-- 查任意欄位（bytes），不存在回 none。 -/
def get? (m : Meminfo) (key : String) : Option Nat := lookupEntry key m.entries

/-- 已用記憶體估計：MemTotal - MemAvailable。 -/
def used (m : Meminfo) : Nat := m.memTotal - m.memAvailable

/-- 使用率 0.0–1.0。 -/
def usageRatio (m : Meminfo) : Float :=
  if m.memTotal == 0 then 0.0 else m.used.toFloat / m.memTotal.toFloat

end Meminfo

/-- 解析 /proc/meminfo 內容。缺 MemTotal 則 error；
    無單位或單位非 kB 的行（如 HugePages_Total 無單位）以原值記錄。 -/
def parseMeminfo (content : String) : Except String Meminfo := do
  let mut entries : List (String × Nat) := []
  for line in lines content do
    if let some (key, value) := keyValue line then
      match fields value with
      | numStr :: unit =>
        if let some n := parseNat? numStr then
          let bytes := if unit.head? == some "kB" then n * 1024 else n
          entries := entries ++ [(key, bytes)]
      | [] => pure ()
  let get (key : String) : Nat := (lookupEntry key entries).getD 0
  if lookupEntry "MemTotal" entries |>.isNone then
    .error "缺 MemTotal 欄位"
  else
    .ok { memTotal := get "MemTotal", memFree := get "MemFree",
          memAvailable := get "MemAvailable", buffers := get "Buffers",
          cached := get "Cached", swapCached := get "SwapCached",
          active := get "Active", inactive := get "Inactive",
          swapTotal := get "SwapTotal", swapFree := get "SwapFree",
          dirty := get "Dirty", writeback := get "Writeback",
          shmem := get "Shmem", slab := get "Slab", entries }

/-- 讀取並解析 /proc/meminfo。 -/
def readMeminfo : IO Meminfo := readParsed "/proc/meminfo" parseMeminfo

end Proc
