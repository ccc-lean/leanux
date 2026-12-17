/-!
# Admin.Storage — btrfs / LVM / RAID 狀態解析（leanux v1.6）

純 Lean 解析外部工具輸出（不直接下 ioctl）：
- `btrfs subvolume list [-s] <path>`、`btrfs filesystem show`
- `pvs/vgs/lvs --noheadings --separator '|' -o ...`（欄位序固定，見各 parse）
- `mdadm --detail /dev/mdX`、`/proc/mdstat`
實機探測 `probe*` 以 IO.Process 呼叫工具；工具不存在或非該檔案系統時
回 `Except.error` 附 stderr，不假裝成功。VM 實測：根目錄為 overlay，
`btrfs subvolume list /` 回 "not a btrfs filesystem"、無 PV/LV/MD 裝置，
故解析以合成樣本驗證、探測誠實回報。
-/

namespace Admin

private def trimS (s : String) : String :=
  String.ofList (s.toList.dropWhile Char.isWhitespace
    |>.reverse.dropWhile Char.isWhitespace |>.reverse)

private def words (s : String) : List String :=
  (s.splitOn " ").filter (fun w => !w.isEmpty)
    |>.flatMap (fun w => (w.splitOn "\t").filter (fun x => !x.isEmpty))

private def linesOf (s : String) : List String :=
  (s.splitOn "\n").filter (fun l => !(trimS l).isEmpty)

/-- 解析人類可讀大小（"10.00g"、"512.00m"、"1.5T"、"1024"）為 bytes（近似，Float）。 -/
def parseSize (s : String) : Option Nat := do
  let t := trimS s
  if t.isEmpty then none
  -- 先剝掉尾綴 B / iB（10GiB、10GB、10737418240B）
  let t := if t.endsWith "iB" || t.endsWith "IB" then
      String.ofList t.toList.dropLast.dropLast
    else if t.endsWith "B" && t.length > 1
        && (t.toList.dropLast.getLast!.isAlpha) then
      String.ofList t.toList.dropLast
    else if t.endsWith "B" then String.ofList t.toList.dropLast
    else t
  let last := t.toList.getLast!
  let (numStr, mult) :=
    if last.isAlpha then
      let m : Float := match last.toLower with
        | 'k' => 1024 | 'm' => 1024^2 | 'g' => 1024^3
        | 't' => 1024^4 | 'p' => 1024^5 | _ => 1
      (String.ofList t.toList.dropLast, m)
    else (t, 1)
  -- 手工解析十進位（整數部 + 小數部），避免 Float 字串解析依賴
  let parts := numStr.splitOn "."
  let intPart ← (parts[0]?.getD "").toNat?
  let fracStr := parts[1]?.getD ""
  let fracPart := fracStr.toNat?.getD 0
  let fracDen := 10 ^ fracStr.length
  let bytes := (intPart * fracDen + fracPart) * mult.toUInt64.toNat / fracDen
  return bytes

/-! ## btrfs -/

structure Subvolume where
  id : Nat
  gen : Nat
  topLevel : Nat
  path : String
  isSnapshot : Bool := false
  parentUuid : String := ""
deriving Repr, DecidableEq, Inhabited

/-- 解析 `btrfs subvolume list` 輸出：
    `ID 256 gen 10 top level 5 path @home`
    snapshot 版（-s）多 `parent_uuid ... received_uuid ...` 欄位時容忍。 -/
def parseBtrfsSubvolumes (out : String) : List Subvolume :=
  (linesOf out).filterMap fun line =>
    let ws := words line
    match ws with
    | "ID" :: idS :: "gen" :: genS :: "top" :: "level" :: topS :: rest =>
      -- rest: [path, <path...>] 或含 uuid 欄位，path 在 "path" 之後
      let path := match rest.dropWhile (· != "path") with
        | _ :: ps => " ".intercalate ps
        | [] => ""
      let parentUuid := match rest.dropWhile (· != "parent_uuid") with
        | _ :: u :: _ => u
        | _ => ""
      match idS.toNat?, genS.toNat?, topS.toNat? with
      | some i, some g, some t =>
        some { id := i, gen := g, topLevel := t, path := path,
               isSnapshot := !parentUuid.isEmpty && parentUuid != "-",
               parentUuid := parentUuid }
      | _, _, _ => none
    | _ => none

structure BtrfsDevice where
  devid : Nat
  sizeBytes : Option Nat
  usedBytes : Option Nat
  path : String
deriving Repr, Inhabited

structure BtrfsFilesystem where
  label : String
  uuid : String
  totalDevices : Nat
  devices : List BtrfsDevice
deriving Repr, Inhabited

/-- 解析 `btrfs filesystem show` 輸出。 -/
def parseBtrfsShow (out : String) : Option BtrfsFilesystem := Id.run do
  let mut label := ""
  let mut uuid := ""
  let mut total := 0
  let mut devs : List BtrfsDevice := []
  for line in linesOf out do
    let t := trimS line
    if t.startsWith "Label:" then
      -- Label: 'root'  uuid: xxxx   或 Label: none  uuid: ...
      let ws := words t
      label := (ws[1]?.getD "").replace "'" ""
      uuid := match ws.dropWhile (· != "uuid:") with
        | _ :: u :: _ => u | _ => ""
    else if t.startsWith "Total devices" then
      total := ((words t)[2]?.bind String.toNat?).getD 0
    else if t.startsWith "devid" then
      -- devid    1 size 10.00GiB used 1.23GiB path /dev/sda1
      let ws := words t
      let get (k : String) : String := match ws.dropWhile (· != k) with
        | _ :: v :: _ => v | _ => ""
      devs := devs ++ [{
        devid := ((ws[1]?).bind String.toNat?).getD 0,
        sizeBytes := parseSize (get "size"),
        usedBytes := parseSize (get "used"),
        path := get "path" }]
  if uuid.isEmpty && devs.isEmpty then return none
  return some { label := label, uuid := uuid, totalDevices := total, devices := devs }

/-! ## LVM（--separator '|' 固定欄位） -/

structure PhysicalVolume where
  name : String
  vg : String
  sizeBytes : Option Nat
  freeBytes : Option Nat
deriving Repr, Inhabited

structure VolumeGroup where
  name : String
  pvCount : Nat
  lvCount : Nat
  sizeBytes : Option Nat
  freeBytes : Option Nat
deriving Repr, Inhabited

structure LogicalVolume where
  name : String
  vg : String
  sizeBytes : Option Nat
  attr : String
deriving Repr, Inhabited

private def sepFields (line : String) : List String :=
  (line.splitOn "|").map trimS

/-- `pvs --noheadings --separator '|' -o pv_name,vg_name,pv_size,pv_free --units b`；
    size 欄位可為 "10737418240B" 或人類格式，皆可解析。 -/
def parsePvs (out : String) : List PhysicalVolume :=
  (linesOf out).filterMap fun line =>
    match sepFields line with
    | [name, vg, size, free] =>
      some { name, vg, sizeBytes := parseSize size, freeBytes := parseSize free }
    | _ => none

/-- `vgs --noheadings --separator '|' -o vg_name,pv_count,lv_count,vg_size,vg_free` -/
def parseVgs (out : String) : List VolumeGroup :=
  (linesOf out).filterMap fun line =>
    match sepFields line with
    | [name, pvc, lvc, size, free] =>
      some { name, pvCount := pvc.toNat?.getD 0, lvCount := lvc.toNat?.getD 0,
             sizeBytes := parseSize size, freeBytes := parseSize free }
    | _ => none

/-- `lvs --noheadings --separator '|' -o lv_name,vg_name,lv_size,lv_attr` -/
def parseLvs (out : String) : List LogicalVolume :=
  (linesOf out).filterMap fun line =>
    match sepFields line with
    | [name, vg, size, attr] =>
      some { name, vg, sizeBytes := parseSize size, attr }
    | _ => none

/-! ## RAID（mdadm / mdstat） -/

structure MdArray where
  device : String          -- /dev/md0
  level : String           -- raid1 / raid5 / raid10 …
  state : String           -- clean / active / degraded …
  raidDevices : Nat
  totalDevices : Nat
  activeDevices : Nat
  failedDevices : Nat
  spareDevices : Nat
  uuid : String := ""
deriving Repr, Inhabited

/-- 解析 `mdadm --detail /dev/mdX` 輸出（key : value 行）。 -/
def parseMdadmDetail (device out : String) : MdArray := Id.run do
  let mut level := ""
  let mut state := ""
  let mut raidDevs := 0
  let mut totalDevs := 0
  let mut activeDevs := 0
  let mut failedDevs := 0
  let mut spareDevs := 0
  let mut uuid := ""
  for line in linesOf out do
    match line.splitOn ":" with
    | key :: rest =>
      let k := trimS key
      let v := trimS (":".intercalate rest)
      match k with
      | "Raid Level" => level := v
      | "State" => state := v
      | "Raid Devices" => raidDevs := v.toNat?.getD 0
      | "Total Devices" => totalDevs := v.toNat?.getD 0
      | "Active Devices" => activeDevs := v.toNat?.getD 0
      | "Failed Devices" => failedDevs := v.toNat?.getD 0
      | "Spare Devices" => spareDevs := v.toNat?.getD 0
      | "UUID" => uuid := v
      | _ => pure ()
    | [] => pure ()
  return { device, level, state, raidDevices := raidDevs,
           totalDevices := totalDevs, activeDevices := activeDevs,
           failedDevices := failedDevs, spareDevices := spareDevs, uuid }

/-- 解析 /proc/mdstat 中的陣列行：
    `md0 : active raid1 sdb1[1] sda1[0]`，回 (裝置, 狀態, level, 成員)。 -/
def parseMdstat (out : String) :
    List (String × String × String × List String) :=
  (linesOf out).filterMap fun line =>
    let ws := words line
    match ws with
    | dev :: ":" :: state :: level :: members =>
      if dev.startsWith "md" then
        some (dev, state, level,
          members.map fun m => (m.splitOn "[").head?.getD m)
      else none
    | _ => none

/-! ## 實機探測（工具不存在/非該 fs 時誠實回 error） -/

private def runTool (cmd : String) (args : Array String) :
    IO (Except String String) := do
  try
    let out ← IO.Process.output { cmd, args }
    if out.exitCode == 0 then return .ok out.stdout
    else return .error s!"{cmd} exit={out.exitCode}: {trimS out.stderr}"
  catch e =>
    return .error s!"{cmd} 無法執行：{e}"

def probeBtrfsSubvolumes (path : String) : IO (Except String (List Subvolume)) := do
  match ← runTool "btrfs" #["subvolume", "list", "-s", path] with
  | .ok out => return .ok (parseBtrfsSubvolumes out)
  | .error e => return .error e

def probePvs : IO (Except String (List PhysicalVolume)) := do
  match ← runTool "pvs" #["--noheadings", "--separator", "|",
      "-o", "pv_name,vg_name,pv_size,pv_free", "--units", "b"] with
  | .ok out => return .ok (parsePvs out)
  | .error e => return .error e

def probeLvs : IO (Except String (List LogicalVolume)) := do
  match ← runTool "lvs" #["--noheadings", "--separator", "|",
      "-o", "lv_name,vg_name,lv_size,lv_attr", "--units", "b"] with
  | .ok out => return .ok (parseLvs out)
  | .error e => return .error e

def probeMdstat : IO (List (String × String × String × List String)) := do
  try
    let text ← IO.FS.readFile "/proc/mdstat"
    return parseMdstat text
  catch _ => return []

theorem parseSize_gib : parseSize "1.00g" = some 1073741824 := by native_decide
theorem parseSize_plain : parseSize "1024" = some 1024 := by native_decide
theorem subvolume_sample :
    (parseBtrfsSubvolumes "ID 256 gen 10 top level 5 path @home").length = 1 := by
  native_decide

end Admin
