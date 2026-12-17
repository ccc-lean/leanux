import Svc.Desktop

/-! DesktopCheck：mDNS/IPP 解析樣本 + 假服務 dbus 冒煙。
    位址由環境變數 DBUS_TEST_ADDR 傳入（run-desktop.sh 起 dbus-daemon
    + python 假服務：Notifications / Secrets / Avahi / NetworkManager）。 -/

open Svc.Desktop Svc.Dbus

def check (name : String) (cond : Bool) : IO Bool := do
  IO.println s!"{if cond then "PASS" else "FAIL"} {name}"
  return cond

/-- 合成 mDNS response：PTR + SRV + TXT + A，含名稱壓縮指標。 -/
def sampleMdns : ByteArray := Id.run do
  let mut b := ByteArray.empty
  let put16 := fun (x : ByteArray) (v : Nat) =>
    x.push (UInt8.ofNat (v / 256 % 256)) |>.push (UInt8.ofNat (v % 256))
  b := put16 b 0          -- id
  b := put16 b 0x8400     -- flags response+AA
  b := put16 b 1          -- qd
  b := put16 b 1          -- an
  b := put16 b 0          -- ns
  b := put16 b 3          -- ar
  -- question _http._tcp.local PTR（offset 12）
  b := b ++ Mdns.encodeName "_http._tcp.local"
  b := put16 b Mdns.qtypePTR
  b := put16 b Mdns.qclassIN
  -- answer：名稱指標 → 12，PTR → MyWeb._http._tcp.local
  b := b.push 0xc0 |>.push 12
  b := put16 b Mdns.qtypePTR
  b := put16 b (Mdns.qclassIN + 0x8000)  -- cache-flush
  b := put16 b 0; b := put16 b 120        -- ttl
  let ptrData := Mdns.encodeName "MyWeb._http._tcp.local"
  b := put16 b ptrData.size
  b := b ++ ptrData
  -- additional SRV MyWeb._http._tcp.local → myhost.local:8080
  b := b ++ Mdns.encodeName "MyWeb._http._tcp.local"
  b := put16 b Mdns.qtypeSRV
  b := put16 b Mdns.qclassIN
  b := put16 b 0; b := put16 b 120
  let srvTarget := Mdns.encodeName "myhost.local"
  b := put16 b (6 + srvTarget.size)
  b := put16 b 0; b := put16 b 0; b := put16 b 8080
  b := b ++ srvTarget
  -- additional TXT path=/index
  b := b ++ Mdns.encodeName "MyWeb._http._tcp.local"
  b := put16 b Mdns.qtypeTXT
  b := put16 b Mdns.qclassIN
  b := put16 b 0; b := put16 b 120
  let txt := "path=/index".toUTF8
  b := put16 b (txt.size + 1)
  b := b.push (UInt8.ofNat txt.size) ++ txt
  -- additional A myhost.local 192.168.1.10
  b := b ++ Mdns.encodeName "myhost.local"
  b := put16 b Mdns.qtypeA
  b := put16 b Mdns.qclassIN
  b := put16 b 0; b := put16 b 120
  b := put16 b 4
  b := b.push 192 |>.push 168 |>.push 1 |>.push 10
  return b

/-- 合成 IPP response：successful-ok + printer 群組。 -/
def sampleIpp : ByteArray := Id.run do
  let mut b := ByteArray.empty
  let put16 := fun (x : ByteArray) (v : Nat) =>
    x.push (UInt8.ofNat (v / 256 % 256)) |>.push (UInt8.ofNat (v % 256))
  b := b.push 2 |>.push 0
  b := put16 b 0          -- status successful-ok
  b := put16 b 0; b := put16 b 42  -- request-id
  b := b.push 0x01        -- operation group
  let attr := fun (x : ByteArray) (tag : Nat) (name val : String) => Id.run do
    let mut y := x.push (UInt8.ofNat tag)
    y := put16 y name.toUTF8.size ++ name.toUTF8
    y := put16 y val.toUTF8.size ++ val.toUTF8
    return y
  b := attr b Ipp.tagCharset "attributes-charset" "utf-8"
  b := b.push 0x04        -- printer group
  b := attr b Ipp.tagName "printer-name" "OfficeJet"
  b := attr b Ipp.tagUri "printer-uri-supported" "ipp://localhost/printers/OfficeJet"
  -- printer-state enum 3 (idle)
  b := b.push (UInt8.ofNat Ipp.tagEnum)
  b := put16 b "printer-state".toUTF8.size ++ "printer-state".toUTF8
  b := put16 b 4
  b := put16 b 0; b := put16 b 3
  b := b.push 0x03
  return b

def main : IO UInt32 := do
  let mut results : List Bool := []
  -- mDNS 解析樣本
  let pkt := Mdns.parsePacket sampleMdns
  results := (← check "mdns parse response"
    (pkt.map (·.isResponse) == some true)) :: results
  results := (← check "mdns PTR answer + compression"
    (pkt.map (fun p => p.answers.map (·.rdata)) ==
      some ["MyWeb._http._tcp.local"])) :: results
  results := (← check "mdns SRV port/target"
    (pkt.map (fun p => p.additionals.head?.map (fun r => (r.rdata, r.srv))) ==
      some (some ("myhost.local", some (0, 0, 8080))))) :: results
  results := (← check "mdns TXT"
    (pkt.map (fun p => p.additionals[1]?.map (·.rdata)) ==
      some (some "path=/index"))) :: results
  results := (← check "mdns A record"
    (pkt.map (fun p => p.additionals[2]?.map (·.rdata)) ==
      some (some "192.168.1.10"))) :: results
  results := (← check "mdns query build/parse"
    ((Mdns.parsePacket (Mdns.buildQuery "_ipp._tcp.local" Mdns.qtypePTR)).map
      (fun p => (p.questions.map (·.name), p.isResponse)) ==
      some (["_ipp._tcp.local"], false))) :: results
  -- IPP 解析樣本
  let ipp := Ipp.parseMessage sampleIpp
  results := (← check "ipp status/request-id"
    (ipp.map (fun m => (m.code, m.requestId)) == some (0, 42))) :: results
  results := (← check "ipp printer-name"
    (ipp.bind (·.lookup "printer-name") == some "OfficeJet")) :: results
  results := (← check "ipp printer-state enum"
    (ipp.bind (·.lookup "printer-state") == some "3")) :: results
  results := (← check "ipp build/parse roundtrip"
    ((Ipp.parseMessage (Ipp.buildRequest Ipp.opCupsGetPrinters 7
        [{ tag := Ipp.tagKeyword, name := "requested-attributes",
           value := "printer-name" }])).map
      (fun m => (m.code, m.lookup "requested-attributes")) ==
      some (0x4002, some "printer-name"))) :: results
  results := (← check "nm stateName"
    (NetworkManager.stateName 20 == "disconnected")) :: results
  -- 假服務 dbus 冒煙
  match ← IO.getEnv "DBUS_TEST_ADDR" with
  | none =>
      IO.println "SKIP dbus smoke (DBUS_TEST_ADDR unset)"
  | some addr =>
      let c ← connect addr
      IO.println s!"connected uniqueName={c.uniqueName}"
      results := (← check "probe notifications"
        (← probeName c Notify.dest)) :: results
      results := (← check "probe absent service"
        (!(← probeName c "org.example.NoSuchService"))) :: results
      let caps ← Notify.getCapabilities c
      IO.println s!"capabilities={caps}"
      results := (← check "notify capabilities"
        (caps.contains "body" && caps.contains "actions")) :: results
      let (srvName, vendor, ver, spec) ← Notify.getServerInformation c
      IO.println s!"notify server={srvName} {vendor} {ver} spec={spec}"
      results := (← check "notify server info" (srvName == "leanux-fake")) :: results
      let id ← Notify.notify c
        { summary := "Hello from Lean", body := "v1.6 desktop smoke",
          hints := [("urgency", .byte 1)] }
      IO.println s!"notification id={id}"
      results := (← check "notify returns id" (id == 42)) :: results
      Notify.closeNotification c id
      results := (← check "close notification" true) :: results
      let (out, session) ← Secrets.openSession c
      IO.println s!"secrets session={session} out={repr out}"
      results := (← check "secrets openSession"
        (session == "/org/freedesktop/secrets/session/s1")) :: results
      let (unlocked, locked) ← Secrets.searchItems c [("application", "leanux")]
      IO.println s!"secrets unlocked={unlocked} locked={locked}"
      results := (← check "secrets searchItems"
        (unlocked.length == 1 && locked.length == 1)) :: results
      let alias ← Secrets.readAlias c "default"
      results := (← check "secrets readAlias"
        (alias == "/org/freedesktop/secrets/collection/login")) :: results
      let avahiVer ← Avahi.getVersionString c
      IO.println s!"avahi version={avahiVer}"
      results := (← check "avahi version" (avahiVer == "avahi 0.8-fake")) :: results
      results := (← check "avahi hostname"
        ((← Avahi.getHostName c) == "leanuxhost")) :: results
      let nmState ← NetworkManager.getState c
      IO.println s!"nm state={nmState} ({NetworkManager.stateName nmState})"
      results := (← check "nm state" (nmState == 70)) :: results
      results := (← check "nm version"
        ((← NetworkManager.getVersion c) == "1.46.0-fake")) :: results
      let devices ← NetworkManager.getDevices c
      results := (← check "nm devices" (devices.length == 2)) :: results
      c.close
  let passed := results.filter id |>.length
  IO.println s!"{passed}/{results.length} passed"
  return if passed == results.length then 0 else 1
