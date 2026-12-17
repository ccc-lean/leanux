import Fs.Stat

/-! # Fs.Xattr：extended attributes（user.* 命名空間等）。
    注意：檔案系統支援度不一（tmpfs 支援 user.*；部分 FS/掛載選項不支援），
    失敗擲 IO 例外含 errno（如 ENOTSUP=95），呼叫端可優雅跳過。 -/
namespace Fs.Xattr

/-- setxattr flags。 -/
def XATTR_CREATE : Int32 := 1
def XATTR_REPLACE : Int32 := 2

@[extern "leanux_fs_xattr_get"]
opaque getFF (path : @& String) (name : @& String) : IO ByteArray
@[extern "leanux_fs_xattr_set"]
opaque setFF (path : @& String) (name : @& String) (value : @& ByteArray)
  (flags : Int32) : IO Bool
@[extern "leanux_fs_xattr_list"] opaque listFF (path : @& String) : IO String
@[extern "leanux_fs_xattr_remove"]
opaque removeFF (path : @& String) (name : @& String) : IO Bool

/-- 讀 xattr；不存在或不支援擲 IO 例外。 -/
def get (path name : String) : IO ByteArray := do
  let r ← getFF path name
  if r.size == 0 || r.get! 0 == 0 then
    throw (IO.userError s!"getxattr({path}, {name}): {← Fs.lastError}")
  return r.extract 1 r.size

/-- 讀 xattr 為字串（UTF-8，失敗回空字串內容以外的例外同 `get`）。 -/
def getString (path name : String) : IO String := do
  return (String.fromUTF8? (← get path name)).getD ""

def set (path name : String) (value : ByteArray) (flags : Int32 := 0) : IO Unit := do
  unless ← setFF path name value flags do
    throw (IO.userError s!"setxattr({path}, {name}): {← Fs.lastError}")

def setString (path name value : String) : IO Unit :=
  set path name value.toUTF8

/-- 列出 xattr 名稱（可能為空清單）。 -/
def list (path : String) : IO (List String) := do
  let s ← listFF path
  if s.isEmpty then
    let err ← Fs.lastError
    unless err.isEmpty do
      throw (IO.userError s!"listxattr({path}): {err}")
    return []
  return (s.splitOn "\n").filter (!·.isEmpty)

def remove (path name : String) : IO Unit := do
  unless ← removeFF path name do
    throw (IO.userError s!"removexattr({path}, {name}): {← Fs.lastError}")

end Fs.Xattr
