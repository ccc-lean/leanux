import Svc.Unit

/-!
# Admin.UnitGen — systemd unit 型別化產生器（leanux v1.6）

Service/Timer/Socket 三種 unit 的型別化 builder：必填欄位驗證
（Service 需 execStart、Timer 需至少一種觸發、Socket 需 listen）、
enum 型別（Restart/Type）避免拼字錯誤，產生文字經 Svc.renderUnit，
可由 Svc.parseUnit 往返解析驗證。
-/

namespace Admin

inductive RestartPolicy
  | no | always | onSuccess | onFailure | onAbnormal | onWatchdog
deriving Repr, DecidableEq, Inhabited

namespace RestartPolicy
def toString : RestartPolicy → String
  | .no => "no" | .always => "always" | .onSuccess => "on-success"
  | .onFailure => "on-failure" | .onAbnormal => "on-abnormal"
  | .onWatchdog => "on-watchdog"
end RestartPolicy

inductive ServiceType
  | simple | exec | forking | oneshot | notify | idle
deriving Repr, DecidableEq, Inhabited

namespace ServiceType
def toString : ServiceType → String
  | .simple => "simple" | .exec => "exec" | .forking => "forking"
  | .oneshot => "oneshot" | .notify => "notify" | .idle => "idle"
end ServiceType

structure ServiceUnit where
  description : String
  execStart : String
  execStop : Option String := none
  serviceType : ServiceType := .simple
  restart : RestartPolicy := .no
  restartSec : Option Nat := none
  user : Option String := none
  workingDirectory : Option String := none
  environment : List (String × String) := []
  afterUnits : List String := []
  wants : List String := []
  wantedBy : List String := ["multi-user.target"]
  remainAfterExit : Bool := false
deriving Repr, Inhabited

structure TimerUnit where
  description : String
  onCalendar : Option String := none
  onBootSec : Option String := none
  onUnitActiveSec : Option String := none
  persistent : Bool := false
  unit : Option String := none       -- 觸發的 service（預設同名 .service）
  wantedBy : List String := ["timers.target"]
deriving Repr, Inhabited

structure SocketUnit where
  description : String
  listenStream : Option String := none
  listenDatagram : Option String := none
  acceptConn : Bool := false
  socketUser : Option String := none
  socketMode : Option String := none
  wantedBy : List String := ["sockets.target"]
deriving Repr, Inhabited

private def entry (k v : String) : Svc.UnitEntry := { key := k, value := v }
private def optEntry (k : String) : Option String → List Svc.UnitEntry
  | some v => [entry k v]
  | none => []
private def listEntries (k : String) (vs : List String) : List Svc.UnitEntry :=
  if vs.isEmpty then [] else [entry k (" ".intercalate vs)]

/-- 驗證並產生 .service 內容。 -/
def renderService (u : ServiceUnit) : Except String String := do
  if u.description.isEmpty then throw "Service: description 不可空"
  if u.execStart.isEmpty then throw "Service: execStart 必填"
  if u.serviceType == .oneshot && u.restart == .always then
    throw "Service: Type=oneshot 不可 Restart=always（systemd 會拒絕）"
  let unitSec : Svc.UnitSection :=
    { name := "Unit", entries := [entry "Description" u.description]
    ++ listEntries "After" u.afterUnits
    ++ listEntries "Wants" u.wants }
  let svcSec : Svc.UnitSection :=
    { name := "Service", entries := [entry "Type" u.serviceType.toString, entry "ExecStart" u.execStart]
    ++ optEntry "ExecStop" u.execStop
    ++ (if u.restart == .no then [] else [entry "Restart" u.restart.toString])
    ++ optEntry "RestartSec" (u.restartSec.map toString)
    ++ optEntry "User" u.user
    ++ optEntry "WorkingDirectory" u.workingDirectory
    ++ u.environment.map (fun (k, v) => entry "Environment" s!"{k}={v}")
    ++ (if u.remainAfterExit then [entry "RemainAfterExit" "yes"] else []) }
  let installSec : Svc.UnitSection :=
    { name := "Install", entries := listEntries "WantedBy" u.wantedBy }
  return Svc.renderUnit { sections := [unitSec, svcSec, installSec] }

/-- 驗證並產生 .timer 內容。 -/
def renderTimer (u : TimerUnit) : Except String String := do
  if u.description.isEmpty then throw "Timer: description 不可空"
  if u.onCalendar.isNone && u.onBootSec.isNone && u.onUnitActiveSec.isNone then
    throw "Timer: 至少需一種觸發（onCalendar/onBootSec/onUnitActiveSec）"
  let timerSec : Svc.UnitSection :=
    { name := "Timer", entries := optEntry "OnCalendar" u.onCalendar
    ++ optEntry "OnBootSec" u.onBootSec
    ++ optEntry "OnUnitActiveSec" u.onUnitActiveSec
    ++ (if u.persistent then [entry "Persistent" "true"] else [])
    ++ optEntry "Unit" u.unit }
  let unitSec : Svc.UnitSection :=
    { name := "Unit", entries := [entry "Description" u.description] }
  let installSec : Svc.UnitSection :=
    { name := "Install", entries := listEntries "WantedBy" u.wantedBy }
  return Svc.renderUnit { sections := [unitSec, timerSec, installSec] }

/-- 驗證並產生 .socket 內容。 -/
def renderSocket (u : SocketUnit) : Except String String := do
  if u.description.isEmpty then throw "Socket: description 不可空"
  if u.listenStream.isNone && u.listenDatagram.isNone then
    throw "Socket: 至少需 ListenStream 或 ListenDatagram"
  let sockSec : Svc.UnitSection :=
    { name := "Socket", entries := optEntry "ListenStream" u.listenStream
    ++ optEntry "ListenDatagram" u.listenDatagram
    ++ (if u.acceptConn then [entry "Accept" "yes"] else [])
    ++ optEntry "SocketUser" u.socketUser
    ++ optEntry "SocketMode" u.socketMode }
  let unitSec : Svc.UnitSection :=
    { name := "Unit", entries := [entry "Description" u.description] }
  let installSec : Svc.UnitSection :=
    { name := "Install", entries := listEntries "WantedBy" u.wantedBy }
  return Svc.renderUnit { sections := [unitSec, sockSec, installSec] }

/-- 往返驗證：產生文字可被 Svc.parseUnit 解析且關鍵欄位一致。 -/
def serviceRoundtripOk (u : ServiceUnit) : Bool :=
  match renderService u with
  | .error _ => false
  | .ok text => match Svc.parseUnit text with
    | .ok f => f.get? "Service" "ExecStart" == some u.execStart
        && f.get? "Unit" "Description" == some u.description
        && f.get? "Service" "Type" == some u.serviceType.toString
    | .error _ => false

theorem service_roundtrip_sample :
    serviceRoundtripOk { description := "demo", execStart := "/usr/bin/true" }
      = true := by native_decide

theorem timer_requires_trigger :
    (match renderTimer { description := "t" } with
     | .error _ => true | .ok _ => false) = true := by native_decide

end Admin
