/-!
# Kern.Uevent — udev uevent 監聽 / /sys 裝置列舉 / KVM 探測（leanux v1.3）

- uevent：NETLINK_KOBJECT_UEVENT 監聽（shim 綁 group 1），
  訊息解析純 Lean（`action@devpath` 首行 + `KEY=VALUE` 行）。
  VM 實測：綁定成功，無裝置事件時逾時回空（正常）。
- /sys 列舉：讀 `/sys/class/<class>` 目錄與各裝置 `uevent` 檔。
- KVM：只有探測 + API 骨架。VM 無 /dev/kvm，**未驗證**；
  實機步驟見 README-perf.md，不得宣稱已支援。
-/

namespace Kern.Uevent

@[extern "leanux_perf_uevent_listen"]
private opaque ueventListenFFI (timeoutMs : UInt32) : String

@[extern "leanux_perf_kvm_probe"]
private opaque kvmProbeFFI (u : Unit) : String

/-- 一則 kernel uevent。 -/
structure Uevent where
  action : String        -- add / remove / change / bind / ...
  devpath : String       -- /devices/...
  props : List (String × String)
  deriving Repr

def Uevent.get (u : Uevent) (key : String) : Option String :=
  u.props.lookup key

/-- 解析 uevent 原始文字（shim 已把 \0 換成 \n）。
    首行 `action@devpath`，其後 `KEY=VALUE`。格式不符回 none。 -/
def parseUevent (raw : String) : Option Uevent :=
  match raw.splitOn "\n" |>.filter (· ≠ "") with
  | [] => none
  | head :: rest =>
    match head.splitOn "@" with
    | [action, devpath] =>
      let props := rest.filterMap fun line =>
        match line.splitOn "=" with
        | k :: vs => if vs.isEmpty then none
                     else some (k, String.intercalate "=" vs)
        | [] => none
      some ⟨action, devpath, props⟩
    | _ => none

theorem parseUevent_sample :
    ((parseUevent "add@/devices/pci0000:00/usb1\nACTION=add\nSUBSYSTEM=usb").map
      fun u => (u.action, u.get "SUBSYSTEM")) = some ("add", some "usb") := by
  native_decide

theorem parseUevent_bad : parseUevent "not a uevent" = none := by
  native_decide

/-- 等 timeoutMs 收一則 uevent；逾時回 `ok none`，
    綁定/接收失敗回 error。 -/
def listenOnce (timeoutMs : Nat) : IO (Except String (Option Uevent)) := do
  let out := ueventListenFFI timeoutMs.toUInt32
  if out.startsWith "ERR " then return .error s!"uevent: {(out.drop 4).toString}"
  if out.isEmpty then return .ok none
  return .ok (parseUevent out)

/-! ## /sys 裝置列舉 -/

/-- 列 `/sys/class/<cls>` 下的裝置名（排序；目錄不存在回空清單）。 -/
def sysDevices (cls : String) : IO (List String) := do
  try
    let entries ← System.FilePath.readDir s!"/sys/class/{cls}"
    return entries.map (·.fileName) |>.toList |>.mergeSort (· ≤ ·)
  catch _ => return []

/-- 讀裝置的 uevent 檔並解析成 key-value（讀不到回空清單）。 -/
def sysDeviceProps (cls name : String) : IO (List (String × String)) := do
  try
    let s ← IO.FS.readFile s!"/sys/class/{cls}/{name}/uevent"
    return s.splitOn "\n" |>.filterMap fun line =>
      match line.splitOn "=" with
      | k :: vs => if vs.isEmpty then none
                   else some (k, String.intercalate "=" vs)
      | [] => none
  catch _ => return []

/-- 常用 class 的裝置數摘要（block/net/tty/input）。 -/
def sysSummary : IO (List (String × Nat)) := do
  let classes := ["block", "net", "tty", "input", "mem", "misc"]
  classes.mapM fun cls => do
    let devs ← sysDevices cls
    return (cls, devs.length)

/-! ## KVM（骨架，未驗證） -/

/-- KVM 探測結果。 -/
inductive KvmStatus where
  | available (apiVersion : Nat) (vcpuMmapSize : Nat)
  | unavailable (reason : String)
  deriving Repr

/-- 探測 /dev/kvm 是否存在且可開、API version 為何。
    VM 無此裝置，回 `unavailable`（誠實標示，未假裝驗證）。 -/
def kvmProbe : KvmStatus :=
  let out := kvmProbeFFI ()
  if out.startsWith "ERR " then .unavailable ((out.drop 4).toString)
  else
    -- "OK api=<n> vcpuMmap=<n>"
    let nums := out.splitOn " " |>.filterMap fun tok =>
      match tok.splitOn "=" with
      | [_, v] => v.toNat?
      | _ => none
    match nums with
    | [api, mmap] => .available api mmap
    | _ => .unavailable s!"無法解析探測回傳: {out}"

/-- KVM API 骨架（實機才可驗證，見 README-perf.md 步驟）。
    目前僅型別層級規劃，函數皆回 error 明示未實作。 -/
structure KvmVm where
  fd : Int64
  deriving Repr

def kvmCreateVm : IO (Except String KvmVm) := do
  match kvmProbe with
  | .unavailable r => return .error s!"KVM 不可用: {r}"
  | .available .. =>
    return .error "KVM 建立 VM 尚未實作（待實機驗證，見 README-perf.md）"

end Kern.Uevent
