import Fs.Stat

/-! # Fs.Watch：inotify 檔案系統事件監看。
    事件原始位元組由 shim 回傳，`parseEvents` 純函數解析 struct inotify_event
    （wd/mask/cookie/len 各 u32 LE，後接 len bytes 名稱含 NUL padding）。 -/
namespace Fs.Watch

/-- inotify mask 常數（Linux）。 -/
def IN_ACCESS : UInt32 := 0x00000001
def IN_MODIFY : UInt32 := 0x00000002
def IN_ATTRIB : UInt32 := 0x00000004
def IN_CLOSE_WRITE : UInt32 := 0x00000008
def IN_CLOSE_NOWRITE : UInt32 := 0x00000010
def IN_OPEN : UInt32 := 0x00000020
def IN_MOVED_FROM : UInt32 := 0x00000040
def IN_MOVED_TO : UInt32 := 0x00000080
def IN_CREATE : UInt32 := 0x00000100
def IN_DELETE : UInt32 := 0x00000200
def IN_DELETE_SELF : UInt32 := 0x00000400
def IN_MOVE_SELF : UInt32 := 0x00000800
def IN_UNMOUNT : UInt32 := 0x00002000
def IN_Q_OVERFLOW : UInt32 := 0x00004000
def IN_IGNORED : UInt32 := 0x00008000
def IN_ONLYDIR : UInt32 := 0x01000000
def IN_DONT_FOLLOW : UInt32 := 0x02000000
def IN_ONESHOT : UInt32 := 0x80000000
/-- 常用組合：建立/修改/刪除/移動/屬性。 -/
def IN_ALL_EVENTS : UInt32 := 0x00000fff

/-- 一個 inotify 事件。name 為目錄內檔名（監看檔案本身時為空）。 -/
structure Event where
  wd : Int32
  mask : UInt32
  cookie : UInt32
  name : String
deriving Repr, BEq, DecidableEq, Inhabited

def Event.has (ev : Event) (m : UInt32) : Bool := ev.mask &&& m != 0
def Event.isDir (ev : Event) : Bool := ev.mask &&& 0x40000000 != 0

/-- mask → 可讀名稱清單（除錯/顯示用）。 -/
def maskNames (mask : UInt32) : List String :=
  let table : List (UInt32 × String) :=
    [(IN_ACCESS, "ACCESS"), (IN_MODIFY, "MODIFY"), (IN_ATTRIB, "ATTRIB"),
     (IN_CLOSE_WRITE, "CLOSE_WRITE"), (IN_CLOSE_NOWRITE, "CLOSE_NOWRITE"),
     (IN_OPEN, "OPEN"), (IN_MOVED_FROM, "MOVED_FROM"), (IN_MOVED_TO, "MOVED_TO"),
     (IN_CREATE, "CREATE"), (IN_DELETE, "DELETE"), (IN_DELETE_SELF, "DELETE_SELF"),
     (IN_MOVE_SELF, "MOVE_SELF"), (IN_UNMOUNT, "UNMOUNT"),
     (IN_Q_OVERFLOW, "Q_OVERFLOW"), (IN_IGNORED, "IGNORED"),
     (0x40000000, "ISDIR")]
  (table.filter (fun p => mask &&& p.1 != 0)).map (·.2)

private def getU32le (b : ByteArray) (off : Nat) : UInt32 :=
  (b.get! off).toUInt32 ||| ((b.get! (off + 1)).toUInt32 <<< 8) |||
  ((b.get! (off + 2)).toUInt32 <<< 16) ||| ((b.get! (off + 3)).toUInt32 <<< 24)

/-- 解析原始事件位元組串；尾端不完整資料忽略。（fuel = 剩餘 bytes 上界） -/
def parseEvents (b : ByteArray) : List Event :=
  go (b.size + 1) 0 []
where
  go : Nat → Nat → List Event → List Event
    | 0, _, acc => acc.reverse
    | fuel + 1, off, acc =>
      if off + 16 ≤ b.size then
        let len := (getU32le b (off + 12)).toNat
        if off + 16 + len ≤ b.size then
          let nameBytes := b.extract (off + 16) (off + 16 + len)
          let name := (String.fromUTF8? ⟨nameBytes.data.filter (· != 0)⟩).getD ""
          go fuel (off + 16 + len)
            ({ wd := (getU32le b off).toInt32, mask := getU32le b (off + 4),
               cookie := getU32le b (off + 8), name } :: acc)
        else acc.reverse
      else acc.reverse

theorem parseEvents_empty : parseEvents ByteArray.empty = [] := by decide

@[extern "leanux_fs_inotify_init"] opaque initFF : IO Int32
@[extern "leanux_fs_inotify_add_watch"]
opaque addWatchFF (fd : Int32) (path : @& String) (mask : UInt32) : IO Int32
@[extern "leanux_fs_inotify_rm_watch"]
opaque rmWatchFF (fd : Int32) (wd : Int32) : IO Bool
@[extern "leanux_fs_inotify_read"]
opaque readFF (fd : Int32) (timeoutMs : Int32) : IO ByteArray

/-- inotify 監看器（持有 fd；用完 `close`）。 -/
structure Watcher where
  fd : Int32
deriving Repr

def init : IO Watcher := do
  let fd ← initFF
  if fd < 0 then throw (IO.userError s!"inotify_init: {← Fs.lastError}")
  return ⟨fd⟩

/-- 監看 path（檔案或目錄），回 watch descriptor。 -/
def Watcher.addWatch (w : Watcher) (path : String)
    (mask : UInt32 := IN_ALL_EVENTS) : IO Int32 := do
  let wd ← addWatchFF w.fd path mask
  if wd < 0 then throw (IO.userError s!"inotify_add_watch({path}): {← Fs.lastError}")
  return wd

def Watcher.rmWatch (w : Watcher) (wd : Int32) : IO Unit := do
  unless ← rmWatchFF w.fd wd do
    throw (IO.userError s!"inotify_rm_watch({wd}): {← Fs.lastError}")

/-- 等事件至多 timeoutMs 毫秒（-1 無限）；逾時回空清單。 -/
def Watcher.readEvents (w : Watcher) (timeoutMs : Int32 := -1) : IO (List Event) := do
  return parseEvents (← readFF w.fd timeoutMs)

def Watcher.close (w : Watcher) : IO Unit := do
  unless ← Fs.closeFF w.fd do
    throw (IO.userError s!"close(inotify fd {w.fd}): {← Fs.lastError}")

end Fs.Watch
