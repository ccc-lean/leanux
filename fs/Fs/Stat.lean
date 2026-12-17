/-! # Fs.Stat：stat/lstat、權限位元解碼、chmod 與基本檔案操作。
    底層 C shim：fs/c/leanux_fs_shim.c（符號前綴 `leanux_fs_`）。 -/
namespace Fs

@[extern "leanux_fs_last_error"] opaque lastErrorFF : IO String
@[extern "leanux_fs_close"] opaque closeFF (fd : Int32) : IO Bool
@[extern "leanux_fs_stat"]
opaque statFF (path : @& String) (follow : UInt8) : IO String
@[extern "leanux_fs_chmod"]
opaque chmodFF (path : @& String) (mode : UInt32) : IO Bool
@[extern "leanux_fs_readlink"] opaque readlinkFF (path : @& String) : IO String
@[extern "leanux_fs_symlink"]
opaque symlinkFF (target : @& String) (linkpath : @& String) : IO Bool
@[extern "leanux_fs_mkdir"]
opaque mkdirFF (path : @& String) (mode : UInt32) : IO Bool
@[extern "leanux_fs_rmdir"] opaque rmdirFF (path : @& String) : IO Bool
@[extern "leanux_fs_unlink"] opaque unlinkFF (path : @& String) : IO Bool
@[extern "leanux_fs_rename"]
opaque renameFF (oldpath : @& String) (newpath : @& String) : IO Bool

/-- 最近一次 shim 錯誤訊息（含 errno）。 -/
def lastError : IO String := lastErrorFF

/-- 檔案類型（由 mode 的 S_IFMT 解碼）。 -/
inductive FileType where
  | regular | directory | symlink | fifo | socket | charDevice | blockDevice | unknown
deriving Repr, BEq, Inhabited

def FileType.ofMode (mode : UInt32) : FileType :=
  match mode &&& 0o170000 with
  | 0o100000 => .regular
  | 0o040000 => .directory
  | 0o120000 => .symlink
  | 0o010000 => .fifo
  | 0o140000 => .socket
  | 0o020000 => .charDevice
  | 0o060000 => .blockDevice
  | _ => .unknown

/-- ls 風格類型字元。 -/
def FileType.char : FileType → Char
  | .regular => '-'
  | .directory => 'd'
  | .symlink => 'l'
  | .fifo => 'p'
  | .socket => 's'
  | .charDevice => 'c'
  | .blockDevice => 'b'
  | .unknown => '?'

/-- stat 結果。mode 含類型位元與權限位元；mtime 為 Unix 秒 + 奈秒。 -/
structure FileInfo where
  mode : UInt32
  size : Int64
  mtimeSec : Int64
  mtimeNsec : Int64
  uid : UInt32
  gid : UInt32
  nlink : UInt64
  ino : UInt64
  dev : UInt64
deriving Repr, Inhabited

def FileInfo.fileType (fi : FileInfo) : FileType := FileType.ofMode fi.mode
def FileInfo.isDir (fi : FileInfo) : Bool := fi.fileType == .directory
def FileInfo.isFile (fi : FileInfo) : Bool := fi.fileType == .regular
def FileInfo.isSymlink (fi : FileInfo) : Bool := fi.fileType == .symlink
/-- 權限位元（mode 低 12 位，含 setuid/setgid/sticky）。 -/
def FileInfo.permBits (fi : FileInfo) : UInt32 := fi.mode &&& 0o7777

/-- 權限位元 → "rwxrwxrwx" 九字元字串（不含 setuid 等特殊位元顯示）。 -/
def permString (mode : UInt32) : String :=
  let bit (b : UInt32) (c : Char) : Char := if mode &&& b != 0 then c else '-'
  String.ofList [bit 0o400 'r', bit 0o200 'w', bit 0o100 'x',
             bit 0o040 'r', bit 0o020 'w', bit 0o010 'x',
             bit 0o004 'r', bit 0o002 'w', bit 0o001 'x']

/-- ls -l 風格十字元：類型字元 + rwxrwxrwx。 -/
def FileInfo.modeString (fi : FileInfo) : String :=
  String.ofList [fi.fileType.char] ++ permString fi.mode

theorem permString_length (mode : UInt32) : (permString mode).length = 9 := by
  simp [permString]

theorem permString_all : permString 0o777 = "rwxrwxrwx" := by decide
theorem permString_none : permString 0 = "---------" := by decide
theorem permString_644 : permString 0o644 = "rw-r--r--" := by decide

private def parseStat (s : String) : Option FileInfo :=
  match (s.splitOn " ").map (·.toInt?) with
  | [some mode, some size, some sec, some nsec, some uid, some gid,
     some nlink, some ino, some dev] =>
    some { mode := mode.toNat.toUInt32, size := size.toInt64, mtimeSec := sec.toInt64,
           mtimeNsec := nsec.toInt64, uid := uid.toNat.toUInt32, gid := gid.toNat.toUInt32,
           nlink := nlink.toNat.toUInt64, ino := ino.toNat.toUInt64, dev := dev.toNat.toUInt64 }
  | _ => none

/-- stat（跟隨 symlink）；失敗擲 IO 例外（含 errno 訊息）。 -/
def stat (path : String) : IO FileInfo := do
  let s ← statFF path 1
  match parseStat s with
  | some fi => return fi
  | none => throw (IO.userError s!"stat({path}): {← lastError}")

/-- lstat（不跟隨 symlink，連結本身的資訊）。 -/
def lstat (path : String) : IO FileInfo := do
  let s ← statFF path 0
  match parseStat s with
  | some fi => return fi
  | none => throw (IO.userError s!"lstat({path}): {← lastError}")

/-- 路徑是否存在（lstat 成功即存在，含 dangling symlink）。 -/
def existsPath (path : String) : IO Bool := do
  return (parseStat (← statFF path 0)).isSome

def chmod (path : String) (mode : UInt32) : IO Unit := do
  unless ← chmodFF path mode do
    throw (IO.userError s!"chmod({path}): {← lastError}")

/-- 讀 symlink 目標。 -/
def readlink (path : String) : IO String := do
  let s ← readlinkFF path
  if s.isEmpty then throw (IO.userError s!"readlink({path}): {← lastError}")
  return s

def symlink (target linkpath : String) : IO Unit := do
  unless ← symlinkFF target linkpath do
    throw (IO.userError s!"symlink({target} -> {linkpath}): {← lastError}")

def mkdir (path : String) (mode : UInt32 := 0o755) : IO Unit := do
  unless ← mkdirFF path mode do
    throw (IO.userError s!"mkdir({path}): {← lastError}")

def rmdir (path : String) : IO Unit := do
  unless ← rmdirFF path do throw (IO.userError s!"rmdir({path}): {← lastError}")

def unlink (path : String) : IO Unit := do
  unless ← unlinkFF path do throw (IO.userError s!"unlink({path}): {← lastError}")

def rename (oldpath newpath : String) : IO Unit := do
  unless ← renameFF oldpath newpath do
    throw (IO.userError s!"rename({oldpath} -> {newpath}): {← lastError}")

end Fs
