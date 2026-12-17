import Ipc
import Tools.Archive
import Tools.Hash
import Web.Json

/-! RuntimeCheck：OCI layout 合成樣本解析/rootfs 組裝（whiteout、
    symlink、gzip layer、digest 驗證）+ 容器生命週期實測
    （create/start/exec/stop/remove、overlay、bind、ro、veth/lo/IP）。
    權限受限項目以 setupLog 誠實印出，不假裝成功。 -/

open Ipc

def check (name : String) (cond : Bool) : IO Bool := do
  IO.println s!"{if cond then "PASS" else "FAIL"} {name}"
  return cond

/-- 修補 tar header 的 linkname 欄位並重算 checksum
    （Tools.tarCreate 不寫 linkname，合成 symlink entry 用）。 -/
def patchLinkname (tar : ByteArray) (headerOffset : Nat) (link : String) :
    ByteArray := Id.run do
  let mut out := tar
  let lb := link.toUTF8
  for i in List.range lb.size do
    out := out.set! (headerOffset + 157 + i) lb[i]!
  -- checksum 欄位先填空格再計算
  for i in List.range 8 do
    out := out.set! (headerOffset + 148 + i) ' '.toNat.toUInt8
  let mut sum := 0
  for i in List.range 512 do
    sum := sum + (out[headerOffset + i]!).toNat
  let digits := Nat.toDigits 8 sum
  let field := List.replicate (6 - digits.length) '0' ++ digits
  for (c, i) in field.zipIdx do
    out := out.set! (headerOffset + 148 + i) c.toNat.toUInt8
  out := out.set! (headerOffset + 154) 0
  out := out.set! (headerOffset + 155) ' '.toNat.toUInt8
  return out

def writeBlob (layout : String) (data : ByteArray) : IO String := do
  let hex := Tools.sha256Hex data
  IO.FS.writeBinFile s!"{layout}/blobs/sha256/{hex}" data
  return s!"sha256:{hex}"

/-- 合成 OCI layout：layer1（busybox + marker + hello，gzip）、
    layer2（覆寫 marker + whiteout hello + symlink sh→busybox）。 -/
def makeLayout (layout : String) : IO Unit := do
  IO.FS.createDirAll s!"{layout}/blobs/sha256"
  IO.FS.writeFile s!"{layout}/oci-layout"
    "{\"imageLayoutVersion\":\"1.0.0\"}"
  let busybox ← IO.FS.readBinFile "/bin/busybox"
  let layer1 ← match Tools.tarCreate [
      { name := "bin/", typeflag := '5', mode := 0o755 },
      { name := "bin/busybox", mode := 0o755, data := busybox },
      { name := "etc/marker.txt", data := "layer1\n".toUTF8 },
      { name := "usr/share/hello.txt", data := "hello\n".toUTF8 } ] with
    | .ok t => pure t
    | .error e => throw (IO.userError e)
  let layer1Digest ← writeBlob layout (Tools.gzipCompress layer1)
  -- layer2 第 3 個 entry 是 symlink bin/sh（header offset 需計算：
  -- entry1 檔案 512+512、entry2 whiteout 512+0 → offset 1536）
  let layer2raw ← match Tools.tarCreate [
      { name := "etc/marker.txt", data := "layer2\n".toUTF8 },
      { name := "usr/share/.wh.hello.txt", data := ByteArray.empty },
      { name := "bin/sh", typeflag := '2', mode := 0o777 } ] with
    | .ok t => pure t
    | .error e => throw (IO.userError e)
  let layer2 := patchLinkname layer2raw 1536 "busybox"
  let layer2Digest ← writeBlob layout layer2
  let config := "{\"architecture\":\"amd64\",\"os\":\"linux\",\"config\":{" ++
    "\"Entrypoint\":[\"/bin/sh\",\"-c\"],\"Cmd\":[\"sleep 30\"]," ++
    "\"Env\":[\"PATH=/bin\",\"GREETING=from-image\"],\"WorkingDir\":\"/\"}," ++
    "\"rootfs\":{\"type\":\"layers\",\"diff_ids\":[]}}"
  let configDigest ← writeBlob layout config.toUTF8
  let manifest := "{\"schemaVersion\":2," ++
    "\"mediaType\":\"application/vnd.oci.image.manifest.v1+json\"," ++
    s!"\"config\":\{\"mediaType\":\"application/vnd.oci.image.config.v1+json\",\"digest\":\"{configDigest}\",\"size\":{config.toUTF8.size}}," ++
    "\"layers\":[" ++
    s!"\{\"mediaType\":\"application/vnd.oci.image.layer.v1.tar+gzip\",\"digest\":\"{layer1Digest}\",\"size\":{(Tools.gzipCompress layer1).size}}," ++
    s!"\{\"mediaType\":\"application/vnd.oci.image.layer.v1.tar\",\"digest\":\"{layer2Digest}\",\"size\":{layer2.size}}]}"
  let manifestDigest ← writeBlob layout manifest.toUTF8
  let index := "{\"schemaVersion\":2,\"manifests\":[{" ++
    "\"mediaType\":\"application/vnd.oci.image.manifest.v1+json\"," ++
    s!"\"digest\":\"{manifestDigest}\",\"size\":{manifest.toUTF8.size}," ++
    "\"annotations\":{\"org.opencontainers.image.ref.name\":\"busybox-test\"}}]}"
  IO.FS.writeFile s!"{layout}/index.json" index

def main : IO UInt32 := do
  let resultsRef ← IO.mkRef ([] : List Bool)
  let add : Bool → IO Unit := fun b => resultsRef.modify (· ++ [b])
  let base := "/tmp/leanux-runtime-check"
  let _ ← IO.Process.output { cmd := "rm", args := #["-rf", base] }
  IO.FS.createDirAll base
  let layout := s!"{base}/layout"
  makeLayout layout

  -- 1. OCI 解析（依 ref 選 manifest、digest 驗證、config 子集）
  let img ← Oci.loadImage layout "busybox-test"
  add (← check "OCI loadImage layers=2" (img.manifest.layers.length == 2))
  add (← check "OCI config entrypoint/cmd/env"
    (img.config.entrypoint == ["/bin/sh", "-c"] &&
     img.config.cmd == ["sleep 30"] &&
     img.config.env.contains "GREETING=from-image"))
  add (← check "OCI defaultArgv" (Oci.defaultArgv img.config ==
    ["/bin/sh", "-c", "sleep 30"]))
  let badRef ← try let _ ← Oci.loadImage layout "nope"; pure false
    catch _ => pure true
  add (← check "OCI 不存在 ref 擲例外" badRef)

  -- 2. rootfs 組裝：覆寫 + whiteout + symlink
  let rootfs := s!"{base}/rootfs"
  let stats ← Oci.assembleRootfs img rootfs
  IO.println s!"  extract stats: {repr stats}"
  let marker ← IO.FS.readFile s!"{rootfs}/etc/marker.txt"
  add (← check "rootfs layer2 覆寫 marker" (marker == "layer2\n"))
  add (← check "rootfs whiteout 刪除 hello"
    !(← System.FilePath.pathExists s!"{rootfs}/usr/share/hello.txt"))
  let linkTarget ← Fs.readlink s!"{rootfs}/bin/sh"
  add (← check "rootfs symlink sh→busybox" (linkTarget == "busybox"))
  add (← check "rootfs stats whiteouts/symlinks"
    (stats.whiteouts == 1 && stats.symlinks == 1))

  -- 3. 生命週期：create → start（overlay+veth+bind）→ exec → stop
  let hostData := s!"{base}/hostdata"
  IO.FS.createDirAll hostData
  IO.FS.writeFile s!"{hostData}/shared.txt" "from-host\n"
  let cfg : Runtime.Config := {
    name := "box1", stateDir := s!"{base}/state",
    imageLayout := layout, imageRef := "busybox-test",
    hostname := "leanbox",
    binds := [{ hostPath := hostData, containerPath := "/data",
                readonly := true }] }
  let created ← Runtime.create cfg
  add (← check "create status=created" (created.status == .created))
  let started ← Runtime.start cfg
  IO.println s!"  setupLog:\n{started.setupLog}"
  add (← check "start status=running pid>0"
    (started.status == .running && started.pid > 0))
  add (← check "overlay mount ok（權限實測）"
    (Runtime.setupValue started.setupLog "overlay" == some "ok"))
  add (← check "veth 建立 ok（權限實測）"
    (Runtime.setupValue started.setupLog "veth" == some "ok"))
  add (← check "lo up ok" (Runtime.setupValue started.setupLog "lo" == some "ok"))
  let st ← Runtime.status cfg
  add (← check "status running" (st.status == .running))

  let r1 ← Runtime.exec cfg ["/bin/sh", "-c",
    "hostname; /bin/busybox cat /etc/marker.txt; echo pid=$$; echo $GREETING; /bin/busybox cat /data/shared.txt"]
  IO.println s!"  exec1 ({r1.exitCode}): {r1.output}"
  add (← check "exec hostname/marker/env/bind"
    (r1.exitCode == 0 && (r1.output.splitOn "leanbox").length > 1 &&
     (r1.output.splitOn "layer2").length > 1 &&
     (r1.output.splitOn "from-image").length > 1 &&
     (r1.output.splitOn "from-host").length > 1))
  let r2 ← Runtime.exec cfg ["/bin/sh", "-c",
    "/bin/busybox ifconfig -a; /bin/busybox ping -c1 -W2 127.0.0.1; /bin/busybox ping -c1 -W2 10.99.0.3"]
  IO.println s!"  exec2 ({r2.exitCode}):\n{r2.output}"
  add (← check "exec 網路介面含 veth0/lo"
    ((r2.output.splitOn "veth0").length > 1 &&
     (r2.output.splitOn "Local Loopback").length > 1))
  add (← check "ping lo + veth peer 通"
    ((r2.output.splitOn "1 packets transmitted, 1 packets received").length > 2))
  -- overlay 寫入應落 upper、不污染 lower
  let r3 ← Runtime.exec cfg ["/bin/sh", "-c", "echo written > /tmp-note.txt && /bin/busybox cat /tmp-note.txt"]
  add (← check "overlay 內寫入可讀" (r3.exitCode == 0 &&
    (r3.output.splitOn "written").length > 1))
  add (← check "upper 有新檔、lower 無污染"
    ((← System.FilePath.pathExists s!"{base}/state/box1/upper/tmp-note.txt") &&
     !(← System.FilePath.pathExists s!"{base}/state/box1/rootfs/tmp-note.txt")))
  -- bind ro 寫入應失敗
  let r4 ← Runtime.exec cfg ["/bin/sh", "-c", "echo x > /data/evil.txt"]
  add (← check "bind ro 寫入被擋" (r4.exitCode != 0))


  -- 3b. seccomp 自動套用（v1.8）：setupLog/bundle JSON/exec 內擋 mount
  add (← check "seccomp 安裝 ok（setupLog）"
    (Runtime.setupValue started.setupLog "seccomp" == some "ok"))
  let secJson ← IO.FS.readFile s!"{base}/state/box1/seccomp.json"
  add (← check "bundle/seccomp.json 內容"
    ((secJson.splitOn "SCMP_ACT_ERRNO").length > 1 &&
     (secJson.splitOn "\"execve\"").length > 1 &&
     (secJson.splitOn "\"mount\"").length == 1))
  let rSec ← Runtime.exec cfg ["/bin/sh", "-c",
    "/bin/busybox mkdir -p /mnt; /bin/busybox mount -t tmpfs tmpfs /mnt; echo mount_rc=$?; /bin/busybox chroot / /bin/true; echo chroot_rc=$?"]
  IO.println s!"  seccomp exec ({rSec.exitCode}):\n{rSec.output}"
  add (← check "exec 內 mount/chroot 被 seccomp 擋"
    ((rSec.output.splitOn "mount_rc=0").length == 1 &&
     (rSec.output.splitOn "chroot_rc=0").length == 1 &&
     ((rSec.output.splitOn "Operation not permitted").length > 1 ||
      (rSec.output.splitOn "Permission denied").length > 1)))

  let stopped ← Runtime.stop cfg
  add (← check "stop status=stopped" (stopped.status == .stopped))
  let execAfterStop ← try let _ ← Runtime.exec cfg ["/bin/true"]; pure false
    catch _ => pure true
  add (← check "stop 後 exec 擲例外" execAfterStop)
  Runtime.remove cfg
  add (← check "remove 後 bundle 不存在"
    !(← System.FilePath.pathExists s!"{base}/state/box1"))

  -- 4. readonly root + 無 overlay（bind rootfs）路徑
  let cfg2 : Runtime.Config := {
    name := "box2", stateDir := s!"{base}/state",
    rootfs := rootfs, argv := ["/bin/sh", "-c", "sleep 30"],
    overlay := false, readonlyRoot := true, veth := "" }
  let _ ← Runtime.create cfg2
  let started2 ← Runtime.start cfg2
  IO.println s!"  box2 setupLog:\n{started2.setupLog}"
  add (← check "box2 bind rootfs + readonly ok"
    (started2.status == .running &&
     Runtime.setupValue started2.setupLog "readonly" == some "ok"))
  let r5 ← Runtime.exec cfg2 ["/bin/sh", "-c", "echo x > /evil.txt; echo rc=$?"]
  IO.println s!"  box2 ro write: {r5.output}"
  add (← check "readonly root 寫入被擋"
    ((r5.output.splitOn "rc=0").length == 1))
  let _ ← Runtime.stop cfg2
  Runtime.remove cfg2

  -- 5. seccomp=none 對照：exec 內 mount tmpfs 應成功
  let cfg3 : Runtime.Config := {
    name := "box3", stateDir := s!"{base}/state",
    rootfs := rootfs, argv := ["/bin/sh", "-c", "sleep 30"],
    overlay := false, veth := "", seccomp := none }
  let _ ← Runtime.create cfg3
  let started3 ← Runtime.start cfg3
  IO.println s!"  box3 setupLog:\n{started3.setupLog}"
  add (← check "box3 seccomp=off（setupLog）"
    (started3.status == .running &&
     Runtime.setupValue started3.setupLog "seccomp" == some "off"))
  let r6 ← Runtime.exec cfg3 ["/bin/sh", "-c",
    "/bin/busybox mkdir -p /mnt; /bin/busybox mount -t tmpfs tmpfs /mnt; echo mount_rc=$?"]
  IO.println s!"  box3 mount: {r6.output}"
  add (← check "seccomp=none 時 exec 內 mount 成功（對照）"
    ((r6.output.splitOn "mount_rc=0").length > 1))
  let _ ← Runtime.stop cfg3
  Runtime.remove cfg3

  let results ← resultsRef.get
  let passed := results.filter id |>.length
  IO.println s!"{passed}/{results.length} passed"
  return if passed == results.length then 0 else 1
