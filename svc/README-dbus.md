# Svc.Dbus + Svc.Sandbox（v0.6）

## D-Bus client 子集

純 Lean 訊息編解碼（little-endian）+ unix socket，型別子集
`y b n q i u x t d s o g a v () {}`（array/variant/struct/dict entry）。

```lean
import Svc.Dbus
def main : IO Unit := do
  let addr ← IO.getEnv "DBUS_SESSION_BUS_ADDRESS"
  let conn ← Svc.Dbus.connect addr.get!
  IO.println conn.uniqueName          -- Hello 取得的 :1.x
  IO.println (← conn.listNames)       -- org.freedesktop.DBus.ListNames
  let owner ← conn.getNameOwner "org.freedesktop.DBus"
  let feats ← conn.propertiesGet "org.freedesktop.DBus" "/org/freedesktop/DBus"
    "org.freedesktop.DBus" "Features"
  conn.close
```

- 認證：AUTH EXTERNAL（uid hex）+ BEGIN；位址支援 `unix:path=` 與 `unix:abstract=`
- `Conn.callRaw dest path iface member args` 通用呼叫；error reply 拋例外
  （含 error name 與訊息）；signal/其他訊息自動跳過
- 定理 2 條（簽名解析樣本，native_decide）

限制：只做 client（不提供 service/匯出物件）、不支援 unix fd passing（h 型別）、
big-endian 訊息不解、無 name 申請/訊號訂閱 API。VM 無 system bus，
**systemd D-Bus 未驗證**（只驗自起 dbus-daemon 的 session bus）。

## Sandbox（seccomp / landlock）

```lean
import Svc.Sandbox
-- server 降權範例（不可逆，套用後無法放寬）：
let _ ← Svc.Sandbox.seccompInstall .server false  -- allowlist，違規 EPERM
let _ ← Svc.Sandbox.landlockReadonly "/srv/www"   -- 只允許讀該目錄
```

- seccomp raw BPF（不依賴 libseccomp）：profile `.strict`（無 open/openat）/
  `.server`（允許 openat）；killMode=true 違規 SECCOMP_RET_KILL_PROCESS
- landlock：`landlockVersion` 探測 ABI；`landlockReadonly path` 唯讀規則
- 實測（DbusCheck 子行程）：seccomp errno 模式 open 被擋回 EPERM、
  kill 模式子行程被 SIGSYS 殺；landlock ABI v8 可用，唯讀規則擋 /etc/hostname、
  放行 /usr/bin/env

## 測試

`sh svc/tests/run-dbus.sh`：編譯連結 + 自起 dbus-daemon + dbus-send 對照，
DbusCheck 13/13（編解碼 6 + sandbox 3 + 真實 bus 4）。

## 父層整合需求

- lakefile：svc shim target（跑 `sh svc/build-sandbox.sh`，產物
  `svc/build/leanux_sandbox_shim.o`）並加入 leanux exe moreLinkObjs
- `svc/Svc.lean` 加 `import Svc.Dbus` / `import Svc.Sandbox`
- `.gitignore` 確認 `svc/build/` 已忽略
