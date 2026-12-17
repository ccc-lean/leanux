import Kern.Perf
import Kern.Uevent

/-! PerfCheck：perf/fanotify/audit/uevent/sys/KVM 探測測試。
    VM 環境 perf 與 fanotify 被權限擋（paranoid=4 + seccomp），
    測試驗證「誠實回報」：可用時計數必須 >0，被擋時必須回明確錯誤，
    兩者皆不接受假數字。 -/

open Kern

def check (name : String) (cond : Bool) : IO Bool := do
  IO.println s!"{if cond then "PASS" else "FAIL"} {name}"
  return cond

def burn : IO Nat := do
  let mut s : Nat := 0
  for i in List.range 2000000 do
    s := s + i * i
  return s

def main : IO UInt32 := do
  let mut results : List Bool := []

  -- 純函數：格式化
  results := (← check "formatCount 0" (Perf.formatCount 0 = "0")) :: results
  results := (← check "formatCount 999" (Perf.formatCount 999 = "999")) :: results
  results := (← check "formatCount 1234567"
    (Perf.formatCount 1234567 = "1,234,567")) :: results
  results := (← check "formatCount 1000000"
    (Perf.formatCount 1000000 = "1,000,000")) :: results
  results := (← check "ipcPermille"
    (Perf.Counts.ipcPermille ⟨1000, 2500, 3⟩ = 2500)) :: results

  -- 純函數：uevent 解析
  let sample := "add@/devices/virtual/net/lo\nACTION=add\nSUBSYSTEM=net\nINTERFACE=lo"
  results := (← check "parseUevent action"
    ((Uevent.parseUevent sample).map (·.action) = some "add")) :: results
  results := (← check "parseUevent prop"
    ((Uevent.parseUevent sample).bind (·.get "INTERFACE") = some "lo")) :: results
  results := (← check "parseUevent bad"
    (Uevent.parseUevent "garbage" = none)) :: results

  -- paranoid 設定可讀
  let par ← Perf.paranoid
  IO.println s!"perf_event_paranoid = {par}"
  results := (← check "paranoid readable" par.isSome) :: results

  -- perf 探測：可用→量測計數>0；被擋→明確錯誤
  match Perf.probe with
  | .ok () =>
    IO.println "perf_event: 可用"
    match ← Perf.measure burn with
    | .ok (counts, _) =>
      IO.println s!"measure burn: {counts.format}"
      results := (← check "cycles > 0" (counts.cycles > 0)) :: results
      results := (← check "instructions > 0" (counts.instructions > 0)) :: results
    | .error e =>
      IO.println s!"measure 失敗: {e}"
      results := (← check "measure after probe ok" false) :: results
    match ← Perf.measureCmd ["true"] with
    | .ok (counts, code) =>
      IO.println s!"measureCmd true: {counts.format} exit={code}"
      results := (← check "measureCmd exit 0" (code = 0)) :: results
      results := (← check "measureCmd cycles > 0" (counts.cycles > 0)) :: results
    | .error e =>
      IO.println s!"measureCmd 失敗: {e}"
      results := (← check "measureCmd after probe ok" false) :: results
  | .error e =>
    IO.println s!"perf_event: 被擋（誠實回報）: {e}"
    results := (← check "perf blocked reported" (!e.isEmpty)) :: results
    match ← Perf.measure burn with
    | .error e2 =>
      results := (← check "measure blocked reported" (!e2.isEmpty)) :: results
    | .ok _ =>
      results := (← check "measure consistent with probe" false) :: results
    match ← Perf.measureCmd ["true"] with
    | .error e2 =>
      IO.println s!"measureCmd 被擋: {e2}"
      results := (← check "measureCmd blocked reported" (!e2.isEmpty)) :: results
    | .ok _ =>
      results := (← check "measureCmd consistent with probe" false) :: results

  -- fanotify：可用→mark+事件；被擋→明確錯誤
  match Perf.fanotifyInit with
  | .ok f =>
    IO.println "fanotify: 可用"
    let path := "/tmp/leanux-fanotify-test.txt"
    IO.FS.writeFile path "hello"
    match f.mark path (Perf.FAN_OPEN ||| Perf.FAN_ACCESS) with
    | .ok () =>
      let _ ← IO.FS.readFile path
      match ← f.readEvents 1000 with
      | .ok evs =>
        IO.println s!"fanotify events: {evs.length}"
        results := (← check "fanotify events received" (!evs.isEmpty)) :: results
      | .error e =>
        IO.println s!"fanotify read 失敗: {e}"
        results := (← check "fanotify read ok" false) :: results
    | .error e =>
      IO.println s!"fanotify mark 失敗: {e}"
      results := (← check "fanotify mark ok" false) :: results
    f.close
  | .error e =>
    IO.println s!"fanotify: 被擋（誠實回報）: {e}"
    results := (← check "fanotify blocked reported" (!e.isEmpty)) :: results

  -- audit 探測（唯讀）
  match Perf.auditProbe with
  | .ok s =>
    IO.println s!"audit: {s}"
    results := (← check "audit probe ok" (s.startsWith "OK")) :: results
  | .error e =>
    IO.println s!"audit: 被擋（誠實回報）: {e}"
    results := (← check "audit blocked reported" (!e.isEmpty)) :: results

  -- uevent 監聽逾時（無裝置事件屬正常）
  match ← Uevent.listenOnce 300 with
  | .ok none =>
    IO.println "uevent: 逾時無事件（正常）"
    results := (← check "uevent timeout ok" true) :: results
  | .ok (some u) =>
    IO.println s!"uevent: 收到 {u.action} {u.devpath}"
    results := (← check "uevent event parsed" (!u.action.isEmpty)) :: results
  | .error e =>
    IO.println s!"uevent: 被擋（誠實回報）: {e}"
    results := (← check "uevent blocked reported" (!e.isEmpty)) :: results

  -- /sys 列舉
  let net ← Uevent.sysDevices "net"
  IO.println s!"/sys/class/net: {net}"
  results := (← check "sys net contains lo" (net.contains "lo")) :: results
  let block ← Uevent.sysDevices "block"
  IO.println s!"/sys/class/block: {block.length} devices"
  results := (← check "sys block nonempty" (!block.isEmpty)) :: results
  let tty ← Uevent.sysDevices "tty"
  results := (← check "sys tty nonempty" (!tty.isEmpty)) :: results
  let summary ← Uevent.sysSummary
  IO.println s!"sys summary: {summary}"
  results := (← check "sys summary classes" (summary.length = 6)) :: results

  -- KVM 探測（VM 無 /dev/kvm，預期 unavailable）
  match Uevent.kvmProbe with
  | .available api mmap =>
    IO.println s!"KVM: 可用 api={api} vcpuMmap={mmap}"
    results := (← check "kvm api version 12" (api = 12)) :: results
  | .unavailable r =>
    IO.println s!"KVM: 不可用（誠實回報，未驗證）: {r}"
    results := (← check "kvm unavailable reported" (!r.isEmpty)) :: results

  let passed := results.filter id |>.length
  IO.println s!"{passed}/{results.length} passed"
  return if passed = results.length then 0 else 1
