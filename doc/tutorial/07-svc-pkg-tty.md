# 07 svc / pkg / tty / dbus / 沙箱

## svc：systemd、journal、cgroup、namespace

```lean
import Svc

def main : IO Unit := do
  -- journal 查詢（journalctl -o json 純 Lean 解析）
  match ← Svc.queryJournal 100 with
  | .ok entries =>
    for e in entries do IO.println s!"{e.unit.getD "?"} {e.message}"
  | .error err => IO.eprintln err
  -- cgroup v2（本 process 所屬）
  match ← Svc.readSelfCgroup with
  | .ok cg => IO.println s!"memory.current = {cg.memoryCurrent}"
  | .error err => IO.eprintln err
  -- namespace 列舉
  match ← Svc.listNamespaces "1" with
  | .ok refs => for ns in refs do IO.println s!"{ns.kind} {ns.inode}"
  | .error err => IO.eprintln err
```

- `Svc.Unit`：unit 檔解析/產生（多值 key、註解、續行、roundtrip 測試）
- `Svc.Journal`：純 Lean JSON 子集解析 + `queryJournal` 封裝；
  不直接讀 journal 檔案格式
- `Svc.Cgroup`：cpu.max/memory.max/current/cpu.stat；只讀，
  缺檔回 `none`，v1 明確報錯
- `Svc.Namespace`：/proc/\<pid\>/ns 列舉與 inode 比對

VM 實測：systemd 255 為 PID 1、journal 有真實資料。測試
`lake env lean --run svc/tests/SvcCheck.lean`（25 項 + 冒煙）。

## pkg：dpkg/apt 解析

純 Lean、只讀不寫：

```lean
import Pkg
open Pkg

def main : IO Unit := do
  let pkgs ← readStatus
  IO.println s!"installed: {(installed pkgs).size}"
  if let some bash := find? pkgs "bash" then
    IO.println bash.line
  let pol ← Apt.policyOf "bash"
  IO.println s!"candidate: {pol.candidate}"
```

deb822 stanza 解析、Depends（替代 `|`、`:arch`、版本關係）、
`missingDepends`（含 Provides）、`whoDependsOn` 反向依賴、
apt 索引與 `apt-cache policy` 解析。與 `dpkg -l` 數量對照一致
（28/28）。限制：依賴滿足只查名稱不比版本；apt 索引只讀未壓縮檔。

## tty：ANSI、TUI 元件、raw mode

```lean
import Tty

def main : IO Unit := do
  IO.println (Tty.Widget.progressBar 0.75 30)
  IO.println (Tty.Widget.sparkline [1.0, 3, 2, 5, 4, 8])
  IO.println (Tty.Widget.table ["PID", "COMM"] [["1", "systemd"], ["42", "leanux"]])
  if ← Tty.Term.isTTY then
    Tty.Term.withRawMode 0 do
      let key ← Tty.Term.readKey 0 1000
      IO.println s!"key: {key}"
```

`Tty.Ansi`（顏色/游標/alt screen，附定理）、`Tty.Widget`
（table/progress/sparkline/box，CJK 寬度 2）、`Tty.Term`
（withRawMode 保證還原、terminalSize、鍵解析含 F1–F12/Alt/Ctrl）。
lean-top（第 09 章）建在這一層。測試 `sh tty/tests/run.sh`（61/61）。

## dbus client（v0.6）

純 Lean 訊息編解碼（型別子集 y b n q i u x t d s o g a v () {}）
+ unix socket，AUTH EXTERNAL 認證：

```lean
import Svc.Dbus
def main : IO Unit := do
  let addr ← IO.getEnv "DBUS_SESSION_BUS_ADDRESS"
  let conn ← Svc.Dbus.connect addr.get!
  IO.println conn.uniqueName
  IO.println (← conn.listNames)
  conn.close
```

`Conn.callRaw` 通用呼叫、`getNameOwner`、`propertiesGet`；
自起 dbus-daemon 實測 13/13。限制：只做 client、無 fd passing、
VM 無 system bus 故 systemd D-Bus 未驗證。

## 沙箱：seccomp / landlock

```lean
import Svc.Sandbox
-- server 降權（不可逆，套用後無法放寬）
let _ ← Svc.Sandbox.seccompInstall .server false  -- allowlist，違規 EPERM
let _ ← Svc.Sandbox.landlockReadonly "/srv/www"   -- 只允許讀該目錄
```

raw BPF seccomp（.strict/.server profile、kill 模式）與 landlock
唯讀規則皆在子行程實測：open 被擋 EPERM、kill 模式 SIGSYS、
landlock ABI v8 擋 /etc 放行 /usr。測試 `sh svc/tests/run-dbus.sh`。
