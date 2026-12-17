import Ipc.Container
import Ipc.Seccomp
import Ipc.Oci
import Web.Json

/-! # Ipc.Runtime — 容器生命週期（leanux v1.2）

bundle 目錄佈局（`<stateDir>/<name>/`）：
- `rootfs/`     OCI layers 組裝結果（overlay lowerdir）
- `upper/`、`work/`、`merged/`  overlay 三目錄（merged 為 pivot 目標）
- `state.json`  狀態檔（status/pid/argv/image/建立時間）
- `log`         init 的 stdout+stderr

生命週期：`create`（組裝 rootfs + 寫狀態 + bundle/seccomp.json）→
`start`（雙 fork 脫離，unshare USER|UTS|PID|NET|NS|IPC，
overlay/bind mount、唯讀 remount、bind mounts、netlink veth pair +
lo up + IP、pivot_root、安裝 seccomp profile、exec init；
exec 子行程同樣在 chroot 後、exec 前安裝同一 profile）→
`exec`（經 supervisor 的 unix socket 在 namespaces 內 fork 執行，
擷取輸出；VM seccomp 擋 setns，nsenter 式不可行）→ `stop`
（SIGTERM，逾時 SIGKILL；pid 1 無 handler 時 SIGTERM 不生效屬正常）→
`remove`（刪 bundle）。`status` 讀狀態檔並以 pid 存活校正。

權限實測（VM 2026-12-17）：userns 內 overlay/bind/ro remount/veth
建立皆可用；host netns 無 CAP_NET_ADMIN，veth peer 留在容器 netns
（未搬到 host，無 NAT/bridge）；cgroup 限制仍受 controller 委派限制
（見 Container.cgroupSetup）。
-/

namespace Ipc.Runtime

open Web

@[extern "leanux_ipc_container_start"]
opaque startFF (spec : @& String) (argvBytes : @& ByteArray) : IO ByteArray

@[extern "leanux_ipc_container_exec"]
opaque execFF (sockPath : @& String) (argvBytes : @& ByteArray) : IO ByteArray

@[extern "leanux_ipc_pid_alive"]
opaque pidAliveFF (pid : Int32) : IO Bool

@[extern "leanux_ipc_kill_pid"]
opaque killPidFF (pid : Int32) (sig : Int32) : IO Bool

structure BindMount where
  hostPath : String
  containerPath : String   -- 容器內絕對路徑，如 "/data"
  readonly : Bool := false
deriving Repr, Inhabited

structure Config where
  name : String
  stateDir : String := "/tmp/leanux-containers"
  hostname : String := ""
  /-- OCI layout 目錄（與 rootfs 二選一；image 優先）。 -/
  imageLayout : String := ""
  imageRef : String := ""
  /-- 既有 rootfs 目錄（不用 OCI 時；create 時複製進 bundle）。 -/
  rootfs : String := ""
  argv : List String := []       -- 空 = image 預設（Entrypoint++Cmd）
  env : List String := []        -- "KEY=VAL"，附加於 image Env 之後
  workingDir : String := ""
  overlay : Bool := true
  readonlyRoot : Bool := false
  binds : List BindMount := []
  /-- 網路：veth 名稱空 = 只 lo up；ip 空 = 不設位址。 -/
  veth : String := "veth0"
  vethPeer : String := "veth1"
  ip : String := "10.99.0.2"
  peerIp : String := "10.99.0.3"
  prefixLen : Nat := 24
  /-- seccomp profile（預設 dockerDefault；none = 不套用）。
      create 寫入 bundle/seccomp.json，start 依此安裝到
      init 與每個 exec 子行程（supervisor 不套用）。 -/
  seccomp : Option Seccomp.Profile := some Seccomp.dockerDefault
deriving Repr

inductive Status where
  | created | running | stopped | failed
deriving Repr, DecidableEq, Inhabited

def Status.toString : Status → String
  | .created => "created" | .running => "running"
  | .stopped => "stopped" | .failed => "failed"

def Status.parse : String → Status
  | "running" => .running | "stopped" => .stopped
  | "failed" => .failed | _ => .created

structure State where
  name : String
  bundleDir : String
  status : Status := .created
  pid : Nat := 0
  argv : List String := []
  imageDigest : String := ""
  setupLog : String := ""    -- start 時 shim 回報的 key=value 狀態行
deriving Repr

def bundleDir (cfg : Config) : String := s!"{cfg.stateDir}/{cfg.name}"

private def statePath (bundle : String) : String := s!"{bundle}/state.json"

private def writeState (st : State) : IO Unit := do
  let j : Json := .obj [
    ("name", .str st.name),
    ("status", .str st.status.toString),
    ("pid", .num (toString st.pid)),
    ("argv", .arr (st.argv.map Json.str)),
    ("imageDigest", .str st.imageDigest),
    ("setupLog", .str st.setupLog) ]
  IO.FS.writeFile (statePath st.bundleDir) (Json.render j)

private def readStateFile (bundle : String) : IO State := do
  let content ← IO.FS.readFile (statePath bundle)
  let some j := Json.parse content
    | throw (IO.userError s!"runtime: state.json 解析失敗 {bundle}")
  let getS := fun k => ((j.get? k).bind Json.asString?).getD ""
  return { name := getS "name", bundleDir := bundle,
           status := Status.parse (getS "status"),
           pid := ((j.get? "pid").bind Json.asInt?).map Int.toNat |>.getD 0,
           argv := match j.get? "argv" with
             | some (.arr items) => items.filterMap Json.asString?
             | _ => [],
           imageDigest := getS "imageDigest",
           setupLog := getS "setupLog" }

private def copyTree (src dst : String) : IO Unit := do
  IO.FS.createDirAll dst
  let out ← IO.Process.output
    { cmd := "cp", args := #["-a", src ++ "/.", dst ++ "/"] }
  if out.exitCode != 0 then
    throw (IO.userError s!"runtime: 複製 rootfs 失敗：{out.stderr}")

/-- 建立容器：組裝 rootfs（OCI 或複製既有目錄）+ 寫狀態檔。
    bundle 已存在時擲例外（先 remove）。 -/
def create (cfg : Config) : IO State := do
  if let some prof := cfg.seccomp then
    unless prof.unknownNames.isEmpty do
      throw (IO.userError
        s!"runtime: seccomp 未知 syscall {prof.unknownNames}")
  let bundle := bundleDir cfg
  if ← System.FilePath.pathExists bundle then
    throw (IO.userError s!"runtime: 容器 {cfg.name} 已存在（{bundle}）")
  IO.FS.createDirAll s!"{bundle}/rootfs"
  IO.FS.createDirAll s!"{bundle}/upper"
  IO.FS.createDirAll s!"{bundle}/work"
  IO.FS.createDirAll s!"{bundle}/merged"
  let (argv, digest, imgEnv, imgWd) ←
    if !cfg.imageLayout.isEmpty then do
      let img ← Oci.loadImage cfg.imageLayout cfg.imageRef
      let _ ← Oci.assembleRootfs img s!"{bundle}/rootfs"
      pure (if cfg.argv.isEmpty then Oci.defaultArgv img.config else cfg.argv,
            img.manifestDigest, img.config.env, img.config.workingDir)
    else if !cfg.rootfs.isEmpty then do
      copyTree cfg.rootfs s!"{bundle}/rootfs"
      pure (if cfg.argv.isEmpty then ["/bin/sh"] else cfg.argv, "", [], "")
    else
      throw (IO.userError "runtime: imageLayout 與 rootfs 至少給一個")
  -- 解析後的 env/workdir 存入 bundle 供 start 使用
  IO.FS.writeFile s!"{bundle}/env" (String.intercalate "\n" (imgEnv ++ cfg.env))
  IO.FS.writeFile s!"{bundle}/workdir"
    (if cfg.workingDir.isEmpty then imgWd else cfg.workingDir)
  IO.FS.writeFile s!"{bundle}/config.json" (Json.render (.obj [
    ("overlay", .bool cfg.overlay),
    ("readonlyRoot", .bool cfg.readonlyRoot),
    ("hostname", .str (if cfg.hostname.isEmpty then cfg.name else cfg.hostname)),
    ("veth", .str cfg.veth), ("vethPeer", .str cfg.vethPeer),
    ("ip", .str cfg.ip), ("peerIp", .str cfg.peerIp),
    ("prefixLen", .num (toString cfg.prefixLen)),
    ("seccomp", .str (match cfg.seccomp with
      | some prof => prof.name | none => "off")),
    ("binds", .arr (cfg.binds.map fun b => .obj [
      ("host", .str b.hostPath), ("cont", .str b.containerPath),
      ("ro", .bool b.readonly)])) ]))
  IO.FS.writeFile s!"{bundle}/seccomp.json" (match cfg.seccomp with
    | some prof => prof.toJson
    | none => "{\"defaultAction\": \"SCMP_ACT_ALLOW\"}\n")
  let st : State := { name := cfg.name, bundleDir := bundle, argv,
                      imageDigest := digest }
  writeState st
  return st

private def argvBytes (argv : List String) : ByteArray :=
  argv.foldl (fun acc a => acc ++ a.toUTF8 ++ ⟨#[0]⟩) (⟨#[]⟩ : ByteArray)

private def decodePidStatus (raw : ByteArray) : Nat × String :=
  if raw.size < 4 then (0, "")
  else
    let pid := (raw.get! 0).toNat ||| ((raw.get! 1).toNat <<< 8) |||
      ((raw.get! 2).toNat <<< 16) ||| ((raw.get! 3).toNat <<< 24)
    (pid, String.fromUTF8! (raw.extract 4 raw.size))

/-- 純函數：setup 狀態行中某 key 的值。 -/
def setupValue (setupLog key : String) : Option String :=
  (setupLog.splitOn "\n").findSome? fun line =>
    match line.splitOn "=" with
    | k :: rest => if k == key then some (String.intercalate "=" rest)
                   else none
    | [] => none

theorem setupValue_sample :
    setupValue "pid=42\noverlay=ok\nready=1\n" "overlay" = some "ok" ∧
    setupValue "pid=42\n" "veth" = none := by
  native_decide

/-- 啟動容器（init 脫離父行程常駐）。setup 失敗回 failed 狀態。 -/
def start (cfg : Config) : IO State := do
  let bundle := bundleDir cfg
  let st ← readStateFile bundle
  if st.status == .running && (← pidAliveFF st.pid.toInt32) then
    throw (IO.userError s!"runtime: 容器 {cfg.name} 已在執行（pid {st.pid}）")
  let envContent ← IO.FS.readFile s!"{bundle}/env"
  let workdir ← IO.FS.readFile s!"{bundle}/workdir"
  let bindsSpec := String.intercalate ";" (cfg.binds.map fun b =>
    s!"{b.hostPath}:{b.containerPath}:{if b.readonly then "ro" else "rw"}")
  let envLines := (envContent.splitOn "\n").filter (!·.isEmpty)
    |>.map (fun e => s!"env={e}")
  let spec := String.intercalate "\n" ([
    s!"hostname={if cfg.hostname.isEmpty then cfg.name else cfg.hostname}",
    s!"lower={bundle}/rootfs",
    s!"upper={bundle}/upper",
    s!"work={bundle}/work",
    s!"merged={bundle}/merged",
    s!"overlay={if cfg.overlay then 1 else 0}",
    s!"readonly={if cfg.readonlyRoot then 1 else 0}",
    s!"logfile={bundle}/log",
    s!"veth={cfg.veth}",
    s!"peer={cfg.vethPeer}",
    s!"ip={cfg.ip}",
    s!"peerIp={cfg.peerIp}",
    s!"prefix={cfg.prefixLen}",
    s!"binds={bindsSpec}",
    s!"execsock={bundle}/exec.sock",
    s!"seccomp={match cfg.seccomp with
        | some prof => prof.specString | none => "off"}",
    s!"workdir={workdir}" ] ++ envLines) ++ "\n"
  let raw ← startFF spec (argvBytes st.argv)
  let (pid, setupLog) := decodePidStatus raw
  let ready := setupValue setupLog "ready" == some "1"
  let newStatus : Status := if ready && pid != 0 then .running else .failed
  let st' : State := { st with pid := pid, status := newStatus, setupLog := setupLog }
  writeState st'
  return st'

/-- 查詢狀態（running 但 pid 已死 → 校正為 stopped 並寫回）。 -/
def status (cfg : Config) : IO State := do
  let st ← readStateFile (bundleDir cfg)
  if st.status == .running && !(← pidAliveFF st.pid.toInt32) then
    let st' := { st with status := .stopped }
    writeState st'
    return st'
  return st

/-- 在執行中容器內執行命令（supervisor 介導），擷取合併輸出。 -/
def exec (cfg : Config) (argv : List String) : IO Container.Result := do
  if argv.isEmpty then throw (IO.userError "runtime.exec: argv 不可為空")
  let st ← status cfg
  if st.status != .running then
    throw (IO.userError s!"runtime: 容器 {cfg.name} 未執行（{st.status.toString}）")
  let raw ← execFF s!"{bundleDir cfg}/exec.sock" (argvBytes argv)
  let (code, output) := decodePidStatus raw
  return ⟨code, output⟩

/-- 停止容器：SIGTERM → 等 graceMs → SIGKILL。 -/
def stop (cfg : Config) (graceMs : Nat := 2000) : IO State := do
  let st ← status cfg
  if st.status == .running then
    let _ ← killPidFF st.pid.toInt32 15
    let mut waited := 0
    while (← pidAliveFF st.pid.toInt32) && waited < graceMs do
      IO.sleep 50
      waited := waited + 50
    if ← pidAliveFF st.pid.toInt32 then
      let _ ← killPidFF st.pid.toInt32 9
      let mut waited2 := 0
      while (← pidAliveFF st.pid.toInt32) && waited2 < 2000 do
        IO.sleep 50
        waited2 := waited2 + 50
  let st' := { st with status := .stopped }
  writeState st'
  return st'

/-- 移除 bundle（執行中先 stop）。 -/
def remove (cfg : Config) : IO Unit := do
  let st ← status cfg
  if st.status == .running then let _ ← stop cfg
  let out ← IO.Process.output
    { cmd := "rm", args := #["-rf", "--", bundleDir cfg] }
  if out.exitCode != 0 then
    throw (IO.userError s!"runtime: remove 失敗：{out.stderr}")

end Ipc.Runtime
