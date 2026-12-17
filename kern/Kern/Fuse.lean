/-!
# Kern.Fuse — FUSE 檔案系統（leanux v1.3）

兩層設計：

1. **純 Lean 虛擬檔案系統邏輯層**（`MemFS`）：目錄樹 + 檔案內容，
   所有操作是純函數 `MemFS → Except FsError MemFS`，可單元測試與證明。
2. **FUSE 傳輸層**（C shim，libfuse3 high-level API）：每個 FUSE
   callback 轉呼叫本檔 `@[export]` 的 Lean 函數，操作全域 `MemFS` 狀態。
   FUSE 只是傳輸，邏輯全在 Lean。

跨 FFI 的資料以 hex 字串編碼（read/write），其餘回應為
`"ok ..."` / `"err <errno>"` 文字協定，C 端解析。

注意：VM 無 `/dev/fuse` 裝置，掛載無法在此實測（邏輯層與 callback
層已測試）；實機驗證步驟見 kern/README-fuse.md。掛載以單執行緒
（`-s`）執行，確保 Lean runtime 安全。
-/

namespace Kern.Fuse

/-- 檔案系統錯誤（對應 errno）。 -/
inductive FsError where
  | notFound      -- ENOENT 2
  | exists        -- EEXIST 17
  | notDir        -- ENOTDIR 20
  | isDir         -- EISDIR 21
  | invalid       -- EINVAL 22
  | notEmpty      -- ENOTEMPTY 39
  | permission    -- EPERM 1
deriving Repr, DecidableEq

def FsError.errno : FsError → Nat
  | .notFound => 2 | .exists => 17 | .notDir => 20 | .isDir => 21
  | .invalid => 22 | .notEmpty => 39 | .permission => 1

/-- 虛擬檔案系統節點。 -/
inductive Node where
  | file (data : ByteArray)
  | dir (entries : List (String × Node))
deriving Inhabited

/-- 記憶體檔案系統：根節點必為目錄。 -/
structure MemFS where
  root : Node := .dir []
deriving Inhabited

def Node.isDir : Node → Bool
  | .dir _ => true | .file _ => false

def Node.size : Node → Nat
  | .file d => d.size | .dir _ => 0

/-- 路徑切分："/a/b" → ["a","b"]；忽略空段與 "."；".." 視為 invalid。 -/
def splitPath (path : String) : Except FsError (List String) :=
  let parts := (path.splitOn "/").filter (fun s => !s.isEmpty && s != ".")
  if parts.contains ".." then .error .invalid else .ok parts

def lookupNode : Node → List String → Option Node
  | n, [] => some n
  | .dir entries, name :: rest =>
      match entries.lookup name with
      | some child => lookupNode child rest
      | none => none
  | .file _, _ :: _ => none

def MemFS.lookup (fs : MemFS) (path : String) : Except FsError Node := do
  let parts ← splitPath path
  match lookupNode fs.root parts with
  | some n => .ok n
  | none => .error .notFound

/-- 修改某路徑的父目錄 entries（path 不可為根）。 -/
def modifyParent (f : List (String × Node) → String → Except FsError (List (String × Node)))
    : Node → List String → Except FsError Node
  | .dir entries, [name] => do
      let entries' ← f entries name
      return .dir entries'
  | .dir entries, name :: rest => do
      match entries.lookup name with
      | some child@(.dir _) =>
          let child' ← modifyParent f child rest
          return .dir (entries.map fun (k, v) => if k == name then (k, child') else (k, v))
      | some (.file _) => .error .notDir
      | none => .error .notFound
  | _, _ => .error .invalid

private def withParent (fs : MemFS) (path : String)
    (f : List (String × Node) → String → Except FsError (List (String × Node))) :
    Except FsError MemFS := do
  let parts ← splitPath path
  if parts.isEmpty then .error .invalid
  else return { fs with root := ← modifyParent f fs.root parts }

def MemFS.createFile (fs : MemFS) (path : String) : Except FsError MemFS :=
  withParent fs path fun entries name =>
    if entries.lookup name |>.isSome then .error .exists
    else .ok (entries ++ [(name, .file ByteArray.empty)])

def MemFS.mkdir (fs : MemFS) (path : String) : Except FsError MemFS :=
  withParent fs path fun entries name =>
    if entries.lookup name |>.isSome then .error .exists
    else .ok (entries ++ [(name, .dir [])])

def MemFS.unlink (fs : MemFS) (path : String) : Except FsError MemFS :=
  withParent fs path fun entries name =>
    match entries.lookup name with
    | none => .error .notFound
    | some (.dir _) => .error .isDir
    | some (.file _) => .ok (entries.filter (fun (k, _) => k != name))

def MemFS.rmdir (fs : MemFS) (path : String) : Except FsError MemFS :=
  withParent fs path fun entries name =>
    match entries.lookup name with
    | none => .error .notFound
    | some (.file _) => .error .notDir
    | some (.dir []) => .ok (entries.filter (fun (k, _) => k != name))
    | some (.dir _) => .error .notEmpty

/-- 讀檔：offset 起 size bytes（超出回空/截斷）。 -/
def MemFS.read (fs : MemFS) (path : String) (offset size : Nat) :
    Except FsError ByteArray :=
  match fs.lookup path with
  | .error e => .error e
  | .ok node => match node with
  | .dir _ => .error .isDir
  | .file data =>
      if offset ≥ data.size then .ok ByteArray.empty
      else .ok (data.extract offset (min data.size (offset + size)))

/-- 寫檔：offset 處寫入，必要時以 0 填補空隙；回新 FS 與寫入 byte 數。 -/
def MemFS.write (fs : MemFS) (path : String) (offset : Nat) (data : ByteArray) :
    Except FsError (MemFS × Nat) := do
  let fs' ← withParent fs path fun entries name =>
    match entries.lookup name with
    | none => .error .notFound
    | some (.dir _) => .error .isDir
    | some (.file old) =>
        let gap := if offset > old.size then ByteArray.mk (Array.replicate (offset - old.size) 0) else ByteArray.empty
        let head := old.extract 0 (min offset old.size)
        let tailStart := offset + data.size
        let tail := if tailStart < old.size then old.extract tailStart old.size else ByteArray.empty
        .ok (entries.map fun (k, v) => if k == name then (k, .file (head ++ gap ++ data ++ tail)) else (k, v))
  return (fs', data.size)

def MemFS.truncate (fs : MemFS) (path : String) (size : Nat) : Except FsError MemFS :=
  withParent fs path fun entries name =>
    match entries.lookup name with
    | none => .error .notFound
    | some (.dir _) => .error .isDir
    | some (.file old) =>
        let data := if size ≤ old.size then old.extract 0 size
          else old ++ ByteArray.mk (Array.replicate (size - old.size) 0)
        .ok (entries.map fun (k, v) => if k == name then (k, .file data) else (k, v))

/-- 改名：目標存在則覆蓋檔案（目錄目標須為空目錄，簡化：目標存在即 exists，
    除非同為檔案）。 -/
def MemFS.rename (fs : MemFS) (src dst : String) : Except FsError MemFS := do
  let node ← fs.lookup src
  let fs1 ← match node with
    | .file _ => fs.unlink src
    | .dir [] => fs.rmdir src
    | .dir _ =>
        -- 非空目錄：先移除再插入（整棵搬移）
        withParent fs src fun entries name =>
          .ok (entries.filter (fun (k, _) => k != name))
  withParent fs1 dst fun entries name =>
    match entries.lookup name, node with
    | none, _ => .ok (entries ++ [(name, node)])
    | some (.file _), .file _ =>
        .ok (entries.map fun (k, v) => if k == name then (k, node) else (k, v))
    | _, _ => .error .exists

def MemFS.readdir (fs : MemFS) (path : String) : Except FsError (List String) := do
  match ← fs.lookup path with
  | .file _ => .error .notDir
  | .dir entries => .ok (entries.map Prod.fst)

/-! ## 定理 -/

theorem lookupNode_nil (n : Node) : lookupNode n [] = some n := rfl

theorem read_beyond (fs : MemFS) (path : String) (data : ByteArray)
    (h : fs.lookup path = .ok (.file data)) (offset size : Nat)
    (ho : offset ≥ data.size) :
    fs.read path offset size = .ok ByteArray.empty := by
  simp only [ge_iff_le] at ho
  simp [MemFS.read, h, ho]

private def sampleFS : MemFS :=
  { root := .dir [("hello.txt", .file "hi".toUTF8), ("sub", .dir [])] }

theorem sample_readdir : (sampleFS.readdir "/").toOption = some ["hello.txt", "sub"] := by
  native_decide

theorem sample_create_lookup :
    ((sampleFS.createFile "/new.txt").map
      (fun fs => fs.lookup "/new.txt" |>.toOption |>.isSome)).toOption = some true := by
  native_decide

/-! ## FUSE 傳輸層（callback 橋接） -/

/-- 全域狀態：MemFS + proc 映射（虛擬路徑 → 真實 /proc 路徑，讀取時即時重讀）。 -/
initialize fuseState : IO.Ref (MemFS × List (String × String)) ←
  IO.mkRef ({}, [])

private def hexEncode (data : ByteArray) : String :=
  data.foldl (fun acc b => acc ++ String.ofList
    ["0123456789abcdef".toList[b.toNat / 16]!, "0123456789abcdef".toList[b.toNat % 16]!]) ""

private def hexVal (c : Char) : Nat :=
  if '0' ≤ c && c ≤ '9' then c.toNat - '0'.toNat
  else if 'a' ≤ c && c ≤ 'f' then c.toNat - 'a'.toNat + 10
  else 0

private def hexDecode (s : String) : ByteArray :=
  let chars := s.toList
  let rec go : List Char → List UInt8
    | a :: b :: rest => (hexVal a * 16 + hexVal b).toUInt8 :: go rest
    | _ => []
  ByteArray.mk (go chars).toArray

private def errStr (e : FsError) : String := s!"err {e.errno}"

private def procTarget (path : String) : IO (Option String) := do
  let (_, procMap) ← fuseState.get
  return procMap.lookup path

@[export leanux_fuse_cb_getattr]
def cbGetattr (path : String) : IO String := do
  if let some real ← procTarget path then
    try
      let content ← IO.FS.readFile real
      return s!"ok file {content.toUTF8.size}"
    catch _ => return errStr .notFound
  let (fs, _) ← fuseState.get
  match fs.lookup path with
  | .ok (.dir _) => return "ok dir 0"
  | .ok (.file d) => return s!"ok file {d.size}"
  | .error e => return errStr e

@[export leanux_fuse_cb_readdir]
def cbReaddir (path : String) : IO String := do
  let (fs, procMap) ← fuseState.get
  match fs.readdir path with
  | .ok names =>
      let extra := if path == "/" then
        procMap.map (fun (v, _) => (v.splitOn "/").getLast!) |>.filter (fun n => !names.contains n)
        else []
      return "ok\n" ++ String.intercalate "\n" (names ++ extra)
  | .error e => return errStr e

@[export leanux_fuse_cb_read]
def cbRead (path : String) (offset size : UInt64) : IO String := do
  if let some real ← procTarget path then
    try
      let content ← IO.FS.readBinFile real
      let off := offset.toNat; let sz := size.toNat
      if off ≥ content.size then return "ok:"
      return "ok:" ++ hexEncode (content.extract off (min content.size (off + sz)))
    catch _ => return errStr .notFound
  let (fs, _) ← fuseState.get
  match fs.read path offset.toNat size.toNat with
  | .ok data => return "ok:" ++ hexEncode data
  | .error e => return errStr e

@[export leanux_fuse_cb_write]
def cbWrite (path : String) (offset : UInt64) (hex : String) : IO String := do
  if (← procTarget path).isSome then return errStr .permission
  let (fs, procMap) ← fuseState.get
  match fs.write path offset.toNat (hexDecode hex) with
  | .ok (fs', n) => fuseState.set (fs', procMap); return s!"ok {n}"
  | .error e => return errStr e

private def mutate (f : MemFS → Except FsError MemFS) : IO String := do
  let (fs, procMap) ← fuseState.get
  match f fs with
  | .ok fs' => fuseState.set (fs', procMap); return "ok"
  | .error e => return errStr e

@[export leanux_fuse_cb_create]
def cbCreate (path : String) : IO String := mutate (·.createFile path)

@[export leanux_fuse_cb_unlink]
def cbUnlink (path : String) : IO String := mutate (·.unlink path)

@[export leanux_fuse_cb_mkdir]
def cbMkdir (path : String) : IO String := mutate (·.mkdir path)

@[export leanux_fuse_cb_rmdir]
def cbRmdir (path : String) : IO String := mutate (·.rmdir path)

@[export leanux_fuse_cb_rename]
def cbRename (src dst : String) : IO String := mutate (·.rename src dst)

@[export leanux_fuse_cb_truncate]
def cbTruncate (path : String) (size : UInt64) : IO String :=
  mutate (·.truncate path size.toNat)

/-- 設定全域狀態（mount 內部使用；測試可直接呼叫驗證 callback 層）。 -/
def initState (fs : MemFS) (procMap : List (String × String) := []) : IO Unit :=
  fuseState.set (fs, procMap)

@[extern "leanux_fuse_mount"]
private opaque mountRaw (mountpoint : String) : IO Int32

/-- /dev/fuse 是否存在（VM 無此裝置時掛載不可用）。 -/
def deviceAvailable : IO Bool := System.FilePath.pathExists "/dev/fuse"

/-- 掛載 MemFS 到 mountpoint（阻塞至卸載；單執行緒）。
    procMap：虛擬路徑 → 真實檔案路徑，讀取時即時重讀（procfs 映射）。 -/
def mount (fs : MemFS) (mountpoint : String)
    (procMap : List (String × String) := []) : IO Int32 := do
  initState fs procMap
  mountRaw mountpoint

end Kern.Fuse
