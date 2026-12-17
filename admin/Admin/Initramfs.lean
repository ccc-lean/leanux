import Tools.Archive

/-!
# Admin.Initramfs — cpio newc 產生/解析 + 最小 initramfs 組裝（leanux v1.6）

cpio "new ASCII"（newc，magic 070701；070702 為 CRC 版，check 欄位為
資料 byte 和）：110-byte ASCII header（13 個 8 位十六進位欄位）、
檔名含結尾 NUL、header+name 與 data 各補齊 4-byte 邊界、
`TRAILER!!!` 結尾。純 Lean 實作，與 GNU cpio 互通（測試以 cpio -t 對照）。

最小 initramfs：目錄骨架 + /bin/busybox + /init script（掛載
proc/sys/dev、exec sh），gzip 壓縮接 Tools.Archive.gzipCompress
（stored block，合法但不縮小；解壓端完整 inflate）。
-/

namespace Admin

structure CpioEntry where
  name : String
  mode : Nat := 0o100644     -- 含檔案型別位（0o100000 一般、0o040000 目錄、0o120000 symlink）
  uid : Nat := 0
  gid : Nat := 0
  nlink : Nat := 1
  mtime : Nat := 0
  ino : Nat := 0
  devMajor : Nat := 0
  devMinor : Nat := 0
  rdevMajor : Nat := 0
  rdevMinor : Nat := 0
  data : ByteArray := ByteArray.empty
deriving Inhabited

namespace CpioEntry
def isDir (e : CpioEntry) : Bool := e.mode / 0o100000 == 0o04 || e.mode &&& 0o170000 == 0o040000
def isSymlink (e : CpioEntry) : Bool := e.mode &&& 0o170000 == 0o120000
def isRegular (e : CpioEntry) : Bool := e.mode &&& 0o170000 == 0o100000
end CpioEntry

/-- 8 位十六進位欄位（小寫，補零）。 -/
def hex8 (v : Nat) : String :=
  let digits := Nat.toDigits 16 v
  String.ofList (List.replicate (8 - digits.length) '0' ++ digits)

theorem hex8_zero : hex8 0 = "00000000" := by native_decide
theorem hex8_sample : hex8 0x1a2b = "00001a2b" := by native_decide
theorem hex8_length_sample : (hex8 255).length = 8 := by native_decide

private def pad4 (n : Nat) : Nat := (4 - n % 4) % 4

theorem pad4_align (n : Nat) : (n + pad4 n) % 4 = 0 := by
  unfold pad4; omega

private def entryBytes (e : CpioEntry) (ino : Nat) : ByteArray := Id.run do
  let nameBytes := e.name.toUTF8.push 0
  let fields := [ino, e.mode, e.uid, e.gid, e.nlink, e.mtime, e.data.size,
                 e.devMajor, e.devMinor, e.rdevMajor, e.rdevMinor,
                 nameBytes.size, 0]
  let header := "070701" ++ String.join (fields.map hex8)
  let mut out := header.toUTF8 ++ nameBytes
  out := out ++ ByteArray.mk (List.replicate (pad4 out.size) 0).toArray
  out := out ++ e.data
  out := out ++ ByteArray.mk (List.replicate (pad4 e.data.size) 0).toArray
  return out

/-- 產生 cpio newc 封存（自動配 ino、TRAILER 結尾、補齊 512 區塊）。 -/
def cpioCreate (entries : List CpioEntry) : ByteArray := Id.run do
  let mut out := ByteArray.empty
  let mut ino := 1
  for e in entries do
    out := out ++ entryBytes e (if e.ino == 0 then ino else e.ino)
    ino := ino + 1
  out := out ++ entryBytes { name := "TRAILER!!!", mode := 0, nlink := 1 } 0
  let pad := (512 - out.size % 512) % 512
  out := out ++ ByteArray.mk (List.replicate pad 0).toArray
  return out

private def parseHex (s : String) : Option Nat :=
  s.toList.foldlM (fun acc c =>
    let d := if '0' <= c && c <= '9' then c.toNat - '0'.toNat
      else if 'a' <= c && c <= 'f' then c.toNat - 'a'.toNat + 10
      else if 'A' <= c && c <= 'F' then c.toNat - 'A'.toNat + 10
      else 99
    if d > 15 then none else some (acc * 16 + d)) 0

/-- 解析 cpio newc（070701/070702）。 -/
partial def cpioParse (data : ByteArray) : Except String (List CpioEntry) := do
  let mut pos := 0
  let mut entries : List CpioEntry := []
  let mut done := false
  while !done do
    if pos + 110 > data.size then
      if entries.isEmpty then throw "cpio: 資料太短" else done := true
    else
      let magic := (String.fromUTF8? (data.extract pos (pos + 6))).getD ""
      if magic != "070701" && magic != "070702" then
        throw s!"cpio: magic 不符（{magic}，offset {pos}）"
      let field : Nat → Except String Nat := fun i =>
        match parseHex ((String.fromUTF8?
            (data.extract (pos + 6 + i * 8) (pos + 14 + i * 8))).getD "") with
        | some v => pure v
        | none => throw s!"cpio: 欄位 {i} 非十六進位（offset {pos}）"
      let ino ← field 0
      let mode ← field 1
      let uid ← field 2
      let gid ← field 3
      let nlink ← field 4
      let mtime ← field 5
      let filesize ← field 6
      let devMajor ← field 7
      let devMinor ← field 8
      let rdevMajor ← field 9
      let rdevMinor ← field 10
      let namesize ← field 11
      let nameStart := pos + 110
      if nameStart + namesize > data.size then throw "cpio: 檔名截斷"
      let nameRaw := data.extract nameStart (nameStart + namesize)
      let name := (String.fromUTF8?
        (ByteArray.mk (nameRaw.toList.takeWhile (· != 0)).toArray)).getD ""
      let dataStart := nameStart + namesize + pad4 (110 + namesize)
      if dataStart + filesize > data.size then throw "cpio: 資料截斷"
      if name == "TRAILER!!!" then
        done := true
      else
        let e : CpioEntry :=
          { name := name, mode := mode, uid := uid, gid := gid,
            nlink := nlink, mtime := mtime, ino := ino,
            devMajor := devMajor, devMinor := devMinor,
            rdevMajor := rdevMajor, rdevMinor := rdevMinor,
            data := data.extract dataStart (dataStart + filesize) }
        entries := entries ++ [e]
        pos := dataStart + filesize + pad4 filesize
  return entries

theorem cpio_roundtrip :
    (match cpioParse (cpioCreate
        [{ name := "init", mode := 0o100755, data := "#!/bin/sh\n".toUTF8 },
         { name := "etc/hostname", data := "leanux\n".toUTF8 }]) with
     | .ok es => es.map (fun e => (e.name, e.mode, e.data.size))
     | .error _ => []) =
    [("init", 0o100755, 10), ("etc/hostname", 0o100644, 7)] := by
  native_decide

/-! ## 最小 initramfs 組裝 -/

/-- 預設 /init script（busybox sh）。 -/
def defaultInitScript : String :=
  "#!/bin/busybox sh\n" ++
  "/bin/busybox --install -s /bin\n" ++
  "mount -t proc proc /proc\n" ++
  "mount -t sysfs sysfs /sys\n" ++
  "mount -t devtmpfs devtmpfs /dev\n" ++
  "echo 'leanux initramfs: hello from Lean'\n" ++
  "exec /bin/sh\n"

/-- 組裝最小 initramfs entries：目錄骨架 + busybox + /init + applet symlinks。 -/
def minimalInitramfs (busybox : ByteArray)
    (initScript : String := defaultInitScript)
    (extra : List CpioEntry := []) : List CpioEntry :=
  let dir (name : String) : CpioEntry :=
    { name, mode := 0o040755, nlink := 2 }
  let link (name target : String) : CpioEntry :=
    { name, mode := 0o120777, data := target.toUTF8 }
  [dir "bin", dir "dev", dir "proc", dir "sys", dir "etc", dir "root",
   { name := "bin/busybox", mode := 0o100755, data := busybox },
   link "bin/sh" "busybox",
   { name := "init", mode := 0o100755, data := initScript.toUTF8 },
   { name := "etc/hostname", mode := 0o100644, data := "leanux\n".toUTF8 }]
  ++ extra

/-- 組裝並 gzip 壓縮 initramfs（Tools.Archive.gzipCompress，stored block）。 -/
def buildInitramfsGz (busybox : ByteArray)
    (initScript : String := defaultInitScript)
    (extra : List CpioEntry := []) : ByteArray :=
  Tools.gzipCompress (cpioCreate (minimalInitramfs busybox initScript extra))

/-- 解壓並解析 initramfs（gzip 或未壓縮 cpio 皆可）。 -/
def parseInitramfs (data : ByteArray) : Except String (List CpioEntry) := do
  if data.size >= 2 && data[0]! == 0x1f && data[1]! == 0x8b then
    cpioParse (← Tools.gzipDecompress data)
  else
    cpioParse data

theorem initramfs_roundtrip :
    (match parseInitramfs (buildInitramfsGz "FAKEBUSYBOX".toUTF8) with
     | .ok es => es.map (·.name)
     | .error _ => []) =
    ["bin", "dev", "proc", "sys", "etc", "root", "bin/busybox",
     "bin/sh", "init", "etc/hostname"] := by
  native_decide

end Admin
