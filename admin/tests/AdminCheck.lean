import Admin.Storage
import Admin.Coredump
import Admin.Initramfs
import Admin.UnitGen

/-! AdminCheck：storage 解析樣本、合成 core、cpio/initramfs 往返、
    unit 產生往返。另寫出 cpio/initramfs/unit 檔供 run.sh 以
    GNU cpio / systemd-analyze 對照。 -/

open Admin

def check (name : String) (cond : Bool) : IO Bool := do
  IO.println s!"{if cond then "PASS" else "FAIL"} {name}"
  return cond

/-! ## 合成 ELF core 組裝 -/

def put16 (b : ByteArray) (off v : Nat) : ByteArray :=
  (b.set! off v.toUInt8).set! (off + 1) (v / 256).toUInt8

def put32 (b : ByteArray) (off v : Nat) : ByteArray :=
  put16 (put16 b off v) (off + 2) (v / 65536)

def put64 (b : ByteArray) (off v : Nat) : ByteArray :=
  put32 (put32 b off v) (off + 4) (v / 4294967296)

def zeros (n : Nat) : ByteArray := ByteArray.mk (List.replicate n 0).toArray

def noteBytes (ntype : Nat) (desc : ByteArray) : ByteArray := Id.run do
  let name := "CORE".toUTF8.push 0
  let mut out := zeros 12
  out := put32 out 0 name.size
  out := put32 out 4 desc.size
  out := put32 out 8 ntype
  out := out ++ name
  out := out ++ zeros ((4 - out.size % 4) % 4)
  out := out ++ desc
  out := out ++ zeros ((4 - desc.size % 4) % 4)
  return out

def stackBase : Nat := 0x7f0000000000

def syntheticCore : ByteArray := Id.run do
  -- PRSTATUS desc
  let mut pr := zeros 336
  pr := put16 pr 12 6                    -- cursig SIGABRT
  pr := put32 pr 32 4242                 -- pid
  pr := put32 pr 36 1                    -- ppid
  -- regs offset 112，順序見 Admin.regNames：rbp=4, rip=16, rsp=19
  pr := put64 pr (112 + 4 * 8) (stackBase + 0x900)
  pr := put64 pr (112 + 16 * 8) 0x401234
  pr := put64 pr (112 + 19 * 8) (stackBase + 0x800)
  -- PRPSINFO desc
  let mut ps := zeros 136
  ps := ps.set! 1 'R'.toNat.toUInt8
  ps := put32 ps 16 1000
  ps := put32 ps 24 4242
  for (c, i) in "crash".toList.zipIdx do
    ps := ps.set! (40 + i) c.toNat.toUInt8
  for (c, i) in "./crash --boom".toList.zipIdx do
    ps := ps.set! (56 + i) c.toNat.toUInt8
  -- NT_FILE desc：1 個映射
  let mut nf := zeros (16 + 24)
  nf := put64 nf 0 1
  nf := put64 nf 8 4096
  nf := put64 nf 16 0x400000
  nf := put64 nf 24 0x402000
  nf := put64 nf 32 0
  nf := nf ++ "/tmp/crash".toUTF8.push 0
  -- AUXV desc
  let mut aux := zeros 32
  aux := put64 aux 0 6                   -- AT_PAGESZ
  aux := put64 aux 8 4096
  let notes := noteBytes 1 pr ++ noteBytes 3 ps
    ++ noteBytes 0x46494c45 nf ++ noteBytes 6 aux
  -- stack 內容：frame chain rbp → rbp2 → 0
  let mut stack := zeros 0x1000
  stack := put64 stack 0x900 (stackBase + 0x980)
  stack := put64 stack 0x908 0x401100
  stack := put64 stack 0x980 0
  stack := put64 stack 0x988 0x401050
  -- ELF header + 3 phdrs
  let phoff := 64
  let noteOff := phoff + 3 * 56
  let execOff := noteOff + notes.size
  let stackOff := execOff + 0x2000
  let mut elf := zeros noteOff
  elf := elf.set! 0 0x7f
  elf := elf.set! 1 'E'.toNat.toUInt8
  elf := elf.set! 2 'L'.toNat.toUInt8
  elf := elf.set! 3 'F'.toNat.toUInt8
  elf := elf.set! 4 2                    -- ELF64
  elf := elf.set! 5 1                    -- LE
  elf := put16 elf 16 4                  -- ET_CORE
  elf := put16 elf 18 62                 -- x86_64
  elf := put64 elf 32 phoff
  elf := put16 elf 52 64
  elf := put16 elf 54 56
  elf := put16 elf 56 3
  let phdr (i pType flags off vaddr filesz : Nat) (b : ByteArray) : ByteArray :=
    let o := phoff + i * 56
    let b := put32 b o pType
    let b := put32 b (o + 4) flags
    let b := put64 b (o + 8) off
    let b := put64 b (o + 16) vaddr
    let b := put64 b (o + 24) vaddr
    let b := put64 b (o + 32) filesz
    let b := put64 b (o + 40) filesz
    put64 b (o + 48) 0x1000
  elf := phdr 0 4 4 noteOff 0 notes.size elf
  elf := phdr 1 1 5 execOff 0x400000 0x2000 elf
  elf := phdr 2 1 6 stackOff stackBase 0x1000 elf
  return elf ++ notes ++ zeros 0x2000 ++ stack

def main (args : List String) : IO UInt32 := do
  let outDir := args.head?.getD "/tmp"
  let resultsRef ← IO.mkRef ([] : List Bool)
  let t (name : String) (cond : Bool) : IO Unit := do
    let r ← check name cond
    resultsRef.modify (· ++ [r])

  -- Storage 解析樣本
  let subs := parseBtrfsSubvolumes
    "ID 256 gen 10 top level 5 path @\nID 257 gen 12 top level 5 path @home\nID 300 gen 20 top level 256 parent_uuid abc-123 received_uuid - path snapshots/daily"
  t "btrfs subvolumes" (subs.length == 3 && subs[1]!.path == "@home"
    && subs[2]!.isSnapshot && !subs[0]!.isSnapshot)
  let fs := parseBtrfsShow
    "Label: 'root'  uuid: 1111-2222\n\tTotal devices 1 FS bytes used 1.23GiB\n\tdevid    1 size 10.00GiB used 1.23GiB path /dev/sda1"
  t "btrfs show" (match fs with
    | some f => f.label == "root" && f.uuid == "1111-2222"
        && f.devices.length == 1
        && f.devices[0]!.sizeBytes == some 10737418240
    | none => false)
  let pvs := parsePvs "/dev/sda2|vg0|10737418240B|5368709120B\n/dev/sdb1||21474836480B|21474836480B"
  t "pvs" (pvs.length == 2 && pvs[0]!.vg == "vg0"
    && pvs[0]!.sizeBytes == some 10737418240)
  let vgs := parseVgs "vg0|1|2|10.00g|5.00g"
  t "vgs" (vgs.length == 1 && vgs[0]!.lvCount == 2)
  let lvs := parseLvs "root|vg0|8.00g|-wi-ao----\nswap|vg0|2.00g|-wi-ao----"
  t "lvs" (lvs.length == 2 && lvs[0]!.name == "root" && lvs[0]!.attr == "-wi-ao----")
  let md := parseMdadmDetail "/dev/md0"
    "        Version : 1.2\n     Raid Level : raid1\n          State : clean\n    Raid Devices : 2\n   Total Devices : 2\n  Active Devices : 2\n  Failed Devices : 0\n   Spare Devices : 0\n           UUID : aaaa:bbbb:cccc:dddd"
  t "mdadm detail" (md.level == "raid1" && md.state == "clean"
    && md.raidDevices == 2 && md.failedDevices == 0 && md.uuid == "aaaa:bbbb:cccc:dddd")
  let mdstat := parseMdstat
    "Personalities : [raid1]\nmd0 : active raid1 sdb1[1] sda1[0]\n      104320 blocks super 1.2 [2/2] [UU]\nunused devices: <none>"
  t "mdstat" (mdstat == [("md0", "active", "raid1", ["sdb1", "sda1"])])

  -- Coredump 合成 core
  match parseCore syntheticCore with
  | .error e => t s!"core parse ({e})" false
  | .ok core =>
    t "core threads" (core.threads.length == 1
      && core.threads[0]!.pid == 4242 && core.threads[0]!.cursig == 6
      && core.threads[0]!.rip == 0x401234)
    t "core psinfo" (match core.psinfo with
      | some p => p.fname == "crash" && p.psargs == "./crash --boom" && p.uid == 1000
      | none => false)
    t "core nt_file" (core.files.length == 1
      && core.files[0]!.path == "/tmp/crash"
      && core.files[0]!.startAddr == 0x400000)
    t "core auxv" (core.auxv == [(6, 4096)])
    let syms : Array Kern.Symbol := #[
      { name := "main", info := 0x12, other := 0, shndx := 1, value := 0x401000, size := 0x200 },
      { name := "deep", info := 0x12, other := 0, shndx := 1, value := 0x401200, size := 0x80 }]
    let bt := backtrace core core.threads[0]! syms
    t "core backtrace frame chain" (bt.map (·.1) == [0x401234, 0x401100, 0x401050]
      && (bt[0]!.2).startsWith "deep+")
  let cdInfo := parseCoredumpctlInfo
    "           PID: 4242\n           UID: 1000 (user)\n           GID: 1000 (user)\n        Signal: 6 (SIGABRT)\n    Executable: /tmp/crash\n     Timestamp: Thu 2026-12-17 20:00:00 CST"
  t "coredumpctl info" (cdInfo.pid == 4242 && cdInfo.signal == 6
    && cdInfo.exe == "/tmp/crash")
  let cdList := parseCoredumpctlList
    "Thu 2026-12-17 20:00:00 CST 4242 1000 1000 SIGABRT present /tmp/crash"
  t "coredumpctl list" (cdList.length == 1 && cdList[0]!.pid == 4242
    && cdList[0]!.signal == 6 && cdList[0]!.exe == "/tmp/crash")

  -- cpio / initramfs
  let entries : List CpioEntry :=
    [{ name := "init", mode := 0o100755, data := "#!/bin/sh\necho hi\n".toUTF8 },
     { name := "etc", mode := 0o040755, nlink := 2 },
     { name := "etc/hostname", data := "leanux\n".toUTF8 },
     { name := "bin/sh", mode := 0o120777, data := "busybox".toUTF8 }]
  let archive := cpioCreate entries
  t "cpio roundtrip" (match cpioParse archive with
    | .ok es => es.length == 4 && es[0]!.name == "init"
        && es[0]!.mode == 0o100755 && es[3]!.isSymlink && es[1]!.isDir
        && (String.fromUTF8? es[2]!.data).getD "" == "leanux\n"
    | .error _ => false)
  t "cpio bad magic" (match cpioParse "not cpio at all......".toUTF8 with
    | .error _ => true | .ok _ => false)
  let busybox ← IO.FS.readBinFile "/bin/busybox"
  let gz := buildInitramfsGz busybox
  t "initramfs gzip roundtrip" (match parseInitramfs gz with
    | .ok es => es.any (fun e => e.name == "init" && e.mode == 0o100755)
        && es.any (fun e => e.name == "bin/busybox" && e.data.size == busybox.size)
    | .error _ => false)
  IO.FS.writeBinFile s!"{outDir}/admin-test.cpio" archive
  IO.FS.writeBinFile s!"{outDir}/admin-initramfs.cpio.gz" gz

  -- UnitGen
  let svc : ServiceUnit :=
    { description := "Leanux demo",
      execStart := "/usr/local/bin/demo --port 8080",
      restart := .onFailure, restartSec := some 5, user := some "nobody",
      environment := [("MODE", "prod")], afterUnits := ["network.target"] }
  t "service roundtrip" (serviceRoundtripOk svc)
  match renderService svc with
  | .ok text =>
    IO.FS.writeFile s!"{outDir}/leanux-demo.service" text
    t "service render fields" (text.contains "Restart=on-failure"
      && text.contains "Environment=MODE=prod")
  | .error _ => t "service render" false
  t "service requires execStart"
    (match renderService { description := "x", execStart := "" } with
     | .error _ => true | .ok _ => false)
  t "oneshot+always rejected"
    (match renderService { description := "x", execStart := "/bin/true", serviceType := .oneshot, restart := .always } with
     | .error _ => true | .ok _ => false)
  match renderTimer { description := "daily", onCalendar := some "daily", persistent := true } with
  | .ok text =>
    IO.FS.writeFile s!"{outDir}/leanux-demo.timer" text
    t "timer render" (match Svc.parseUnit text with
      | .ok f => f.get? "Timer" "OnCalendar" == some "daily"
          && f.get? "Timer" "Persistent" == some "true"
      | .error _ => false)
  | .error _ => t "timer render" false
  match renderSocket { description := "demo socket", listenStream := some "8080", socketMode := some "0660" } with
  | .ok text =>
    IO.FS.writeFile s!"{outDir}/leanux-demo.socket" text
    t "socket render" (match Svc.parseUnit text with
      | .ok f => f.get? "Socket" "ListenStream" == some "8080"
      | .error _ => false)
  | .error _ => t "socket render" false

  -- 實機探測（誠實回報，不計入 pass/fail 判定外另印）
  match ← probeBtrfsSubvolumes "/" with
  | .ok subs => IO.println s!"PROBE btrfs /: {subs.length} subvolumes"
  | .error e => IO.println s!"PROBE btrfs /: {e}"
  match ← probePvs with
  | .ok pvs => IO.println s!"PROBE pvs: {pvs.length} PVs"
  | .error e => IO.println s!"PROBE pvs: {e}"
  let mds ← probeMdstat
  IO.println s!"PROBE mdstat: {mds.length} arrays"

  let results ← resultsRef.get
  let passed := results.filter id |>.length
  IO.println s!"{passed}/{results.length} passed"
  return if passed == results.length then 0 else 1
