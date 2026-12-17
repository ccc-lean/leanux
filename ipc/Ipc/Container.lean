import Ipc.Shm
import Ipc.Seccomp

/-! # Ipc.Container — 容器子集（leanux v0.7）

- `run`：fork 子行程 → unshare(CLONE_NEW*) → user namespace uid/gid
  映射（外層 uid/gid 映射為內層 root）→ UTS hostname → （可選）
  chroot/pivot_root 換 rootfs → exec 命令；擷取 stdout+stderr 與
  exit code。PID namespace 自動再 fork 一層（子行程為新 ns 的 pid 1）。
- cgroup v2 限制寫入：建立子 cgroup、寫 memory.max/cpu.max、
  把 pid 加入 cgroup.procs、移除。需 controller 已委派
  （cgroup.subtree_control 含 memory/cpu）；VM 實測無委派，
  寫入會失敗——API 回 Except 誠實呈現，不假裝成功。

seccomp：預設套用 `Seccomp.dockerDefault`（v1.8），setup 完成後、
exec 前安裝；`seccomp := none` 可關閉。profile 生成見 Ipc.Seccomp。

這是學習/範例子集，非完整容器 runtime（無 image 管理、無網路設定）。
-/

namespace Ipc.Container

@[extern "leanux_ipc_run_container"]
opaque runContainerFF (flags : UInt32) (hostname : @& String)
  (rootfs : @& String) (rootMode : UInt32) (argvBytes : @& ByteArray)
  (seccompSpec : @& String) : IO ByteArray

/-- namespace flags（Linux CLONE_NEW*）。 -/
def CLONE_NEWNS : UInt32 := 0x00020000
def CLONE_NEWUTS : UInt32 := 0x04000000
def CLONE_NEWIPC : UInt32 := 0x08000000
def CLONE_NEWUSER : UInt32 := 0x10000000
def CLONE_NEWPID : UInt32 := 0x20000000
def CLONE_NEWNET : UInt32 := 0x40000000
def CLONE_NEWCGROUP : UInt32 := 0x02000000

/-- 換 rootfs 方式。 -/
inductive RootMode where
  | none        -- 不換 root
  | chroot      -- chroot(rootfs)
  | pivotRoot   -- pivot_root（需 MOUNT ns；rootfs 會被 bind mount）
deriving Repr, DecidableEq, Inhabited

structure Config where
  /-- unshare flags 組合（CLONE_NEW* ||| ...）。 -/
  flags : UInt32 := CLONE_NEWUSER ||| CLONE_NEWUTS ||| CLONE_NEWPID |||
    CLONE_NEWNET ||| CLONE_NEWNS
  /-- UTS namespace 內 hostname（空 = 不設定；需 CLONE_NEWUTS）。 -/
  hostname : String := ""
  /-- rootfs 路徑（rootMode ≠ none 時用）。 -/
  rootfs : String := ""
  rootMode : RootMode := .none
  /-- seccomp profile（預設 dockerDefault；none = 不套用）。 -/
  seccomp : Option Seccomp.Profile := some Seccomp.dockerDefault
deriving Repr

structure Result where
  exitCode : Nat
  output : String
deriving Repr

/-- 在容器子集環境執行命令（argv 非空），擷取合併輸出。
    設定步驟失敗時 exitCode 126、輸出含 "[leanux-container] ..." 說明；
    exec 失敗 127。 -/
def run (cfg : Config) (argv : List String) : IO Result := do
  if argv.isEmpty then throw (IO.userError "Container.run: argv 不可為空")
  let bytes := argv.foldl (fun acc a => acc ++ a.toUTF8 ++ ⟨#[0]⟩) (⟨#[]⟩ : ByteArray)
  let mode : UInt32 := match cfg.rootMode with
    | .none => 0 | .chroot => 1 | .pivotRoot => 2
  if let some prof := cfg.seccomp then
    unless prof.unknownNames.isEmpty do
      throw (IO.userError s!"Container.run: seccomp 未知 syscall {prof.unknownNames}")
  let spec := match cfg.seccomp with
    | some prof => prof.specString
    | none => "off"
  let raw ← runContainerFF cfg.flags cfg.hostname cfg.rootfs mode bytes spec
  if raw.size < 4 then throw (IO.userError "Container.run: shim 回傳異常")
  let code := (raw.get! 0).toNat ||| ((raw.get! 1).toNat <<< 8) |||
    ((raw.get! 2).toNat <<< 16) ||| ((raw.get! 3).toNat <<< 24)
  return ⟨code, String.fromUTF8! (raw.extract 4 raw.size)⟩

/-! ## cgroup v2 限制寫入

路徑固定 /sys/fs/cgroup/<name>。所有操作回 Except String，
失敗原因原樣呈現（權限不足、controller 未委派等）。 -/

def cgroupRoot : String := "/sys/fs/cgroup"

private def tryIO (act : IO α) : IO (Except String α) := do
  try return .ok (← act)
  catch e => return .error (toString e)

/-- 建立子 cgroup（已存在視為成功）。 -/
def cgroupCreate (name : String) : IO (Except String Unit) :=
  tryIO (IO.FS.createDir s!"{cgroupRoot}/{name}")

/-- 寫入限制檔（如 "memory.max" ← "104857600"、"cpu.max" ← "50000 100000"）。
    controller 未委派時檔案不存在，回 error。 -/
def cgroupWriteLimit (name : String) (file : String) (value : String) :
    IO (Except String Unit) :=
  tryIO (IO.FS.writeFile s!"{cgroupRoot}/{name}/{file}" value)

/-- 讀回限制檔內容（驗證寫入）。 -/
def cgroupReadLimit (name : String) (file : String) :
    IO (Except String String) :=
  tryIO (IO.FS.readFile s!"{cgroupRoot}/{name}/{file}")

/-- 把 pid 加入 cgroup（寫 cgroup.procs）。 -/
def cgroupAddPid (name : String) (pid : Nat) : IO (Except String Unit) :=
  cgroupWriteLimit name "cgroup.procs" (toString pid)

/-- 移除子 cgroup（須無 process；以 rmdir 語意，Lean 無 removeDir，
    經 IO.Process 呼叫 rmdir）。 -/
def cgroupRemove (name : String) : IO (Except String Unit) := do
  let out ← IO.Process.output
    { cmd := "rmdir", args := #[s!"{cgroupRoot}/{name}"] }
  if out.exitCode == 0 then return .ok ()
  else return .error s!"rmdir {name}: {out.stderr}"

/-- 一次完成：建 cgroup + 寫 memory.max/cpu.max（None 跳過）+ 讀回驗證。
    回每一步結果清單（步驟名, Except），不中斷於第一個失敗。 -/
def cgroupSetup (name : String) (memoryMax : Option Nat) (cpuMax : Option String) :
    IO (List (String × Except String String)) := do
  let mut results : List (String × Except String String) := []
  match ← cgroupCreate name with
  | .ok () => results := results ++ [("create", .ok "ok")]
  | .error e => results := results ++ [("create", .error e)]
  if let some m := memoryMax then
    match ← cgroupWriteLimit name "memory.max" (toString m) with
    | .ok () =>
      results := results ++ [("memory.max write", .ok "ok"),
        ("memory.max read", ← cgroupReadLimit name "memory.max")]
    | .error e => results := results ++ [("memory.max write", .error e)]
  if let some c := cpuMax then
    match ← cgroupWriteLimit name "cpu.max" c with
    | .ok () =>
      results := results ++ [("cpu.max write", .ok "ok"),
        ("cpu.max read", ← cgroupReadLimit name "cpu.max")]
    | .error e => results := results ++ [("cpu.max write", .error e)]
  return results

/-- 純函數：預設 flags 含 USER/UTS/PID/NET/NS 五種 namespace。 -/
theorem default_flags_sample :
    ({} : Config).flags &&& CLONE_NEWUSER != 0 ∧
    ({} : Config).flags &&& CLONE_NEWPID != 0 ∧
    ({} : Config).flags &&& CLONE_NEWCGROUP == 0 := by
  decide

end Ipc.Container
