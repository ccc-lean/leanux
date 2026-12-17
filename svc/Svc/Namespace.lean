import Proc.Parse

/-!
# Svc.Namespace — Linux namespace 資訊列舉（leanux v0.3）

- 純 Lean 解析：/proc/<pid>/ns/* symlink 目標 "net:[4026532499]" 的
  類型與 inode；/proc/<pid>/status 的 NSpid/NSpgid/NSsid/Uid/Gid 行。
- IO 列舉：讀 /proc/<pid>/ns 目錄 symlink（IO.FS.readDir + metadata
  取得 symlink 目標需 readlink——Lean std 無 readlink，
  改以 `readlink` 指令封裝；指令不存在時回 error）。
- inode 比對：兩個 pid 是否在同一 namespace（同類型 inode 相等）。
- 只列舉不建立：unshare/setns 需權限且改變 process 狀態，不在 v0.3 範圍。
-/

namespace Svc

/-- 一個 namespace 參照：類型名（net/pid/mnt/...）與 inode。 -/
structure NsRef where
  kind : String
  inode : Nat
deriving Repr, DecidableEq, Inhabited

/-- 解析 symlink 目標 "net:[4026532499]"。 -/
def parseNsLink (target : String) : Except String NsRef := do
  let t := Proc.trimWs target
  match t.splitOn ":[" with
  | [kind, rest] =>
    if !rest.endsWith "]" then throw s!"namespace 連結缺少 ]：{target}"
    match (String.ofList rest.toList.dropLast).toNat? with
    | some inode => return ⟨kind, inode⟩
    | none => throw s!"namespace inode 非數字：{target}"
  | _ => throw s!"namespace 連結格式應為 'kind:[inode]'：{target}"

/-- /proc/<pid>/status 擷取的 namespace 相關欄位。 -/
structure NsStatus where
  nsPid : List Nat    -- NSpid：各 pid namespace 層級的 pid（外→內）
  nsPgid : List Nat
  nsSid : List Nat
  uid : List Nat      -- Uid: real effective saved fs
  gid : List Nat
deriving Repr, Inhabited

/-- 解析 status 文字（只取 NSpid/NSpgid/NSsid/Uid/Gid，缺欄位為 []）。 -/
def parseNsStatus (text : String) : NsStatus := Id.run do
  let mut st : NsStatus := ⟨[], [], [], [], []⟩
  for line in text.splitOn "\n" do
    match line.splitOn ":" with
    | key :: rest =>
      let vals := (Proc.trimWs (":".intercalate rest)).splitOn "\t"
        |>.flatMap (fun s => (Proc.trimWs s).splitOn " ")
        |>.filter (fun s => !s.isEmpty)
        |>.filterMap String.toNat?
      match Proc.trimWs key with
      | "NSpid" => st := { st with nsPid := vals }
      | "NSpgid" => st := { st with nsPgid := vals }
      | "NSsid" => st := { st with nsSid := vals }
      | "Uid" => st := { st with uid := vals }
      | "Gid" => st := { st with gid := vals }
      | _ => pure ()
    | [] => pure ()
  return st

/-- 已知的 namespace 類型（/proc/<pid>/ns 下的檔名）。 -/
def nsKinds : List String :=
  ["cgroup", "ipc", "mnt", "net", "pid", "pid_for_children",
   "time", "time_for_children", "user", "uts"]

/-- 列舉某 pid 的 namespaces（pid = "self" 或數字字串）。
    以 readlink 指令讀 symlink；某類型不存在/無權限時跳過該項，
    全部失敗才回 error。 -/
def listNamespaces (pid : String := "self") :
    IO (Except String (List NsRef)) := do
  let mut refs : List NsRef := []
  let mut lastErr := ""
  for kind in nsKinds do
    try
      let out ← IO.Process.output
        { cmd := "readlink", args := #[s!"/proc/{pid}/ns/{kind}"] }
      if out.exitCode == 0 then
        match parseNsLink (Proc.trimWs out.stdout) with
        | .ok r => refs := refs ++ [r]
        | .error e => lastErr := e
      else
        lastErr := Proc.trimWs out.stderr
    catch e =>
      lastErr := toString e
  if refs.isEmpty then
    return .error s!"無法列舉 /proc/{pid}/ns：{lastErr}"
  return .ok refs

/-- 讀某 pid 的 NsStatus。 -/
def readNsStatus (pid : String := "self") : IO (Except String NsStatus) := do
  try
    let text ← IO.FS.readFile s!"/proc/{pid}/status"
    return .ok (parseNsStatus text)
  catch e =>
    return .error s!"無法讀 /proc/{pid}/status：{e}"

/-- 兩個 namespace 清單中，某類型是否同一 inode（同一 namespace）。 -/
def sameNamespace (a b : List NsRef) (kind : String) : Bool :=
  match a.find? (·.kind == kind), b.find? (·.kind == kind) with
  | some x, some y => x.inode == y.inode
  | _, _ => false

end Svc
