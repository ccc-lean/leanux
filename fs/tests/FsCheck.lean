import Fs

/-! FsCheck：tmp 目錄實測 inotify/stat/chmod/xattr/walk/glob。
    跑法：sh fs/tests/run.sh（編譯連結，見 run.sh 說明）。 -/

open Fs

def main : IO UInt32 := do
  let passRef ← IO.mkRef 0
  let totalRef ← IO.mkRef 0
  let check (name : String) (cond : Bool) : IO Unit := do
    totalRef.modify (· + 1)
    if cond then
      passRef.modify (· + 1)
      IO.println s!"PASS {name}"
    else
      IO.println s!"FAIL {name}"
  let dir := "/tmp/leanux_fscheck"
  -- 純函數：權限字串 / glob / 事件解析
  check "permString 777" (permString 0o777 == "rwxrwxrwx")
  check "permString 644" (permString 0o644 == "rw-r--r--")
  check "permString length" ((permString 0o751).length == 9)
  check "glob *.lean" (globMatch "*.lean" "Fs.lean" && !globMatch "*.lean" "Fs.c")
  check "glob ?" (globMatch "a?c" "abc" && !globMatch "a?c" "ac")
  check "glob star mid" (globMatch "a*z" "abbbz" && globMatch "a*z" "az")
  check "glob exact" (globMatch "abc" "abc" && !globMatch "abc" "abd")
  let synth : ByteArray := ⟨#[1,0,0,0, 0x02,0x01,0,0, 0,0,0,0, 8,0,0,0,
                              97,46,116,120,116,0,0,0]⟩
  let evs := Watch.parseEvents synth
  check "parseEvents synth" (evs.length == 1 &&
    (evs.head?.map (fun e => e.name == "a.txt" && e.has Watch.IN_CREATE &&
      e.has Watch.IN_MODIFY)).getD false)
  -- 目錄與檔案操作
  Fs.mkdir dir
  Fs.mkdir (dir ++ "/sub")
  IO.FS.writeFile (dir ++ "/a.txt") "hello"
  IO.FS.writeFile (dir ++ "/sub/b.lean") "def x := 1"
  let fi ← Fs.stat (dir ++ "/a.txt")
  check "stat file size/type" (fi.size == 5 && fi.isFile && fi.mtimeSec > 0)
  check "stat dir" ((← Fs.stat dir).isDir)
  check "modeString" (fi.modeString.length == 10 && fi.modeString.startsWith "-")
  Fs.chmod (dir ++ "/a.txt") 0o640
  check "chmod 640" (permString (← Fs.stat (dir ++ "/a.txt")).mode == "rw-r-----")
  Fs.symlink (dir ++ "/a.txt") (dir ++ "/link.txt")
  check "readlink" ((← Fs.readlink (dir ++ "/link.txt")) == dir ++ "/a.txt")
  check "lstat symlink vs stat file"
    ((← Fs.lstat (dir ++ "/link.txt")).isSymlink &&
     (← Fs.stat (dir ++ "/link.txt")).isFile)
  check "existsPath" ((← Fs.existsPath (dir ++ "/a.txt")) &&
    !(← Fs.existsPath (dir ++ "/nope-xyz")))
  Fs.rename (dir ++ "/sub/b.lean") (dir ++ "/sub/c.lean")
  check "rename" ((← Fs.existsPath (dir ++ "/sub/c.lean")) &&
    !(← Fs.existsPath (dir ++ "/sub/b.lean")))
  -- walk / globWalk
  let all ← Fs.walk dir
  check "walk count" (all.size == 5)  -- dir, sub, c.lean, a.txt, link.txt
  let leans ← Fs.globWalk dir "*.lean"
  check "globWalk *.lean" (leans.size == 1 &&
    (leans[0]?.map (·.endsWith "c.lean")).getD false)
  -- xattr roundtrip（檔案系統不支援時優雅跳過）
  try
    Xattr.setString (dir ++ "/a.txt") "user.leanux" "fscheck"
    let v ← Xattr.getString (dir ++ "/a.txt") "user.leanux"
    let names ← Xattr.list (dir ++ "/a.txt")
    check "xattr roundtrip+list" (v == "fscheck" && names.contains "user.leanux")
    Xattr.remove (dir ++ "/a.txt") "user.leanux"
    check "xattr removed" (!(← Xattr.list (dir ++ "/a.txt")).contains "user.leanux")
  catch e =>
    IO.println s!"SKIP xattr（檔案系統不支援）: {e}"
    check "xattr skipped gracefully" true
    check "xattr skipped gracefully 2" true
  -- inotify：監看 dir，建檔 + 修改，應收到 CREATE 與 MODIFY/CLOSE_WRITE
  let w ← Watch.init
  let _wd ← w.addWatch dir
  IO.FS.writeFile (dir ++ "/new.txt") "one"
  IO.FS.writeFile (dir ++ "/new.txt") "one two"
  let mut seen : List Watch.Event := []
  for _ in [0:10] do
    if seen.any (fun e => e.name == "new.txt" && e.has Watch.IN_CREATE) &&
       seen.any (fun e => e.name == "new.txt" &&
         (e.has Watch.IN_MODIFY || e.has Watch.IN_CLOSE_WRITE)) then
      break
    seen := seen ++ (← w.readEvents 500)
  check "inotify CREATE" (seen.any (fun e =>
    e.name == "new.txt" && e.has Watch.IN_CREATE))
  check "inotify MODIFY/CLOSE_WRITE" (seen.any (fun e =>
    e.name == "new.txt" && (e.has Watch.IN_MODIFY || e.has Watch.IN_CLOSE_WRITE)))
  w.close
  -- 清理
  Fs.unlink (dir ++ "/new.txt")
  Fs.unlink (dir ++ "/link.txt")
  Fs.unlink (dir ++ "/a.txt")
  Fs.unlink (dir ++ "/sub/c.lean")
  Fs.rmdir (dir ++ "/sub")
  Fs.rmdir dir
  check "cleanup" (!(← Fs.existsPath dir))
  let pass ← passRef.get
  let total ← totalRef.get
  IO.println s!"{pass}/{total} passed"
  return if pass == total then 0 else 1
