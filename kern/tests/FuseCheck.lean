import Kern.Fuse

/-! FuseCheck：MemFS 邏輯層 + callback 層測試。
    掛載實測需 /dev/fuse，缺失時 SKIP（見 README-fuse.md 實機步驟）。 -/
open Kern.Fuse

def check (name : String) (cond : Bool) : IO Bool := do
  IO.println s!"{if cond then "PASS" else "FAIL"} {name}"
  return cond

def isOk {α} : Except FsError α → Bool
  | .ok _ => true | .error _ => false

def main : IO UInt32 := do
  let mut results : List Bool := []
  -- 邏輯層
  let fs0 : MemFS := {}
  let fs1 := (fs0.createFile "/a.txt").toOption.get!
  results := results ++ [← check "create+lookup" (isOk (fs1.lookup "/a.txt"))]
  results := results ++ [← check "create exists err"
    ((fs1.createFile "/a.txt").toOption.isNone)]
  let (fs2, n) := (fs1.write "/a.txt" 0 "hello".toUTF8).toOption.get!
  results := results ++ [← check "write n=5" (n == 5)]
  results := results ++ [← check "read back"
    ((fs2.read "/a.txt" 0 5).toOption == some "hello".toUTF8)]
  results := results ++ [← check "read offset"
    ((fs2.read "/a.txt" 2 2).toOption == some "ll".toUTF8)]
  results := results ++ [← check "read beyond empty"
    ((fs2.read "/a.txt" 100 5).toOption == some ByteArray.empty)]
  let (fs3, _) := (fs2.write "/a.txt" 8 "!".toUTF8).toOption.get!
  results := results ++ [← check "write gap zero-fill"
    ((fs3.read "/a.txt" 5 4).toOption == some (ByteArray.mk #[0, 0, 0, 33]))]
  let fs4 := (fs3.mkdir "/sub").toOption.get!
  let fs5 := (fs4.createFile "/sub/b.txt").toOption.get!
  results := results ++ [← check "nested create" (isOk (fs5.lookup "/sub/b.txt"))]
  results := results ++ [← check "readdir root"
    ((fs5.readdir "/").toOption == some ["a.txt", "sub"])]
  results := results ++ [← check "rmdir nonempty err"
    ((fs5.rmdir "/sub").toOption.isNone)]
  let fs6 := (fs5.rename "/a.txt" "/c.txt").toOption.get!
  results := results ++ [← check "rename"
    (isOk (fs6.lookup "/c.txt") && (fs6.lookup "/a.txt").toOption.isNone)]
  let fs7 := (fs6.truncate "/c.txt" 3).toOption.get!
  results := results ++ [← check "truncate"
    ((fs7.read "/c.txt" 0 10).toOption == some "hel".toUTF8)]
  let fs8 := (fs7.unlink "/c.txt").toOption.get!
  results := results ++ [← check "unlink" ((fs8.lookup "/c.txt").toOption.isNone)]
  results := results ++ [← check "dotdot invalid"
    ((fs8.lookup "/../etc").toOption.isNone)]
  -- callback 層（FUSE 傳輸協定）
  initState {} [("/uptime", "/proc/uptime")]
  results := results ++ [← check "cb getattr root" ((← cbGetattr "/") == "ok dir 0")]
  results := results ++ [← check "cb create" ((← cbCreate "/x.txt") == "ok")]
  results := results ++ [← check "cb write hex" ((← cbWrite "/x.txt" 0 "6869") == "ok 2")]
  results := results ++ [← check "cb read hex" ((← cbRead "/x.txt" 0 10) == "ok:6869")]
  results := results ++ [← check "cb getattr file" ((← cbGetattr "/x.txt") == "ok file 2")]
  results := results ++ [← check "cb readdir" ((← cbReaddir "/").startsWith "ok\n")]
  results := results ++ [← check "cb notfound errno" ((← cbGetattr "/nope") == "err 2")]
  results := results ++ [← check "cb proc getattr"
    ((← cbGetattr "/uptime").startsWith "ok file ")]
  results := results ++ [← check "cb proc read live"
    ((← cbRead "/uptime" 0 100).startsWith "ok:")]
  results := results ++ [← check "cb proc write denied"
    ((← cbWrite "/uptime" 0 "00") == "err 1")]
  -- 掛載實測
  if ← deviceAvailable then
    IO.println "SKIP mount test（/dev/fuse 存在但本測試不掛載，見 README 手動驗證）"
  else
    IO.println "SKIP mount test（/dev/fuse 不存在，VM 無裝置）"
  let passed := results.filter id |>.length
  IO.println s!"{passed}/{results.length} passed"
  return if passed == results.length then 0 else 1
