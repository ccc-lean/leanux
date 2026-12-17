import Svc.Dbus
import Svc.Sandbox

/-! DbusCheck：編解碼固定樣本 + sandbox 實測 + 真實 session bus 冒煙。
    位址由環境變數 DBUS_TEST_ADDR 傳入（run-dbus.sh 起 dbus-daemon）。 -/

open Svc.Dbus

def check (name : String) (cond : Bool) : IO Bool := do
  IO.println s!"{if cond then "PASS" else "FAIL"} {name}"
  return cond

def roundtrip (vals : List Value) : Bool :=
  let sigStr := String.join (vals.map (·.sig.toString))
  let bytes := encodeValues (ByteArray.mk (Array.replicate 8 0)) vals
  match decodeValues bytes sigStr 8 with
  | .ok back => (repr back).pretty == (repr vals).pretty
  | .error _ => false

def main : IO UInt32 := do
  let mut results : List Bool := []
  -- 編解碼往返
  results := (← check "codec basic types" (roundtrip
    [.byte 7, .bool true, .int16 (-3), .uint16 60000, .int32 (-123456),
     .uint32 4000000000, .int64 (-9000000000), .uint64 18000000000000000000,
     .double 3.25, .string "héllo", .objectPath "/org/example",
     .signature "a{sv}"])) :: results
  results := (← check "codec array/struct/dict/variant" (roundtrip
    [.array .string [.string "a", .string "bb"],
     .array (.dictEntry .string .variant)
       [.dictEntry (.string "k") (.variant .int32 (.int32 42))],
     .struct [.string "x", .uint32 9],
     .variant (.array .byte) (.array .byte [.byte 1, .byte 2])])) :: results
  results := (← check "codec empty array" (roundtrip
    [.array .string [], .string "after"])) :: results
  -- 訊息往返
  let msg := methodCall 5 "org.freedesktop.DBus" "/org/freedesktop/DBus"
    "org.freedesktop.DBus" "GetNameOwner" [.string "org.freedesktop.DBus"]
  let decoded := Message.decode msg.encode
  results := (← check "message roundtrip" (match decoded with
    | .ok m => m.serial == 5 && m.signature == "s" &&
        (m.body.head?.bind Value.asString) == some "org.freedesktop.DBus" &&
        (m.field 3).bind Value.asString == some "GetNameOwner"
    | .error _ => false)) :: results
  results := (← check "parseAddress abstract"
    (parseAddress "unix:abstract=/tmp/dbus-xyz,guid=abc" ==
      some ("/tmp/dbus-xyz", true))) :: results
  results := (← check "parseAddress path"
    (parseAddress "unix:path=/run/user/1000/bus" ==
      some ("/run/user/1000/bus", false))) :: results
  -- sandbox
  let secErrno ← Svc.Sandbox.seccompTest false
  IO.println s!"seccomp errno-mode child exit={secErrno} (expect 42)"
  results := (← check "seccomp errno blocks open" (secErrno == 42)) :: results
  let secKill ← Svc.Sandbox.seccompTest true
  IO.println s!"seccomp kill-mode child status={secKill} (expect 1031 SIGSYS)"
  results := (← check "seccomp kill mode" (secKill == 1031)) :: results
  let llVer ← Svc.Sandbox.landlockVersion
  IO.println s!"landlock ABI version={llVer} (negative = unsupported/blocked)"
  if llVer >= 1 then
    let llTest ← Svc.Sandbox.landlockTest "/usr" "/usr/bin/env" "/etc/hostname"
    IO.println s!"landlock child exit={llTest} (expect 42)"
    results := (← check "landlock readonly" (llTest == 42)) :: results
  else
    IO.println "SKIP landlock test (unavailable in this VM)"
  -- 真實 session bus
  match ← IO.getEnv "DBUS_TEST_ADDR" with
  | none => IO.println "SKIP dbus smoke (no DBUS_TEST_ADDR)"
  | some addr =>
      let conn ← connect addr
      IO.println s!"unique name: {conn.uniqueName}"
      results := (← check "hello unique name" (conn.uniqueName.startsWith ":")) :: results
      let names ← conn.listNames
      IO.println s!"ListNames: {names}"
      results := (← check "listNames contains org.freedesktop.DBus"
        (names.contains "org.freedesktop.DBus")) :: results
      let owner ← conn.getNameOwner "org.freedesktop.DBus"
      IO.println s!"GetNameOwner(org.freedesktop.DBus) = {owner}"
      results := (← check "getNameOwner" (owner == "org.freedesktop.DBus")) :: results
      -- Properties.Get：org.freedesktop.DBus.Features (as) 或 Interfaces
      try
        let feats ← conn.propertiesGet "org.freedesktop.DBus"
          "/org/freedesktop/DBus" "org.freedesktop.DBus" "Features"
        IO.println s!"Properties.Get Features = {repr feats}"
        results := (← check "propertiesGet Features" true) :: results
      catch e =>
        IO.println s!"Properties.Get failed (may be old daemon): {e}"
        results := (← check "propertiesGet Features" false) :: results
      conn.close
  let passed := results.filter id |>.length
  IO.println s!"{passed}/{results.length} passed"
  return if passed == results.length then 0 else 1
