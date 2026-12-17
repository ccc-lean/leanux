import Kern.Fuse

/-! 範例：procfs 映射 FUSE 檔案系統。
    掛載後根目錄出現 uptime/meminfo/version/loadavg/cpuinfo（即時重讀
    /proc 對應檔）與一個可寫的 hello.txt（記憶體 FS）。
    用法：fuseproc <mountpoint>；卸載：fusermount3 -u <mountpoint> -/
open Kern.Fuse

def main (args : List String) : IO UInt32 := do
  match args with
  | [mountpoint] =>
      if !(← deviceAvailable) then
        IO.eprintln "錯誤：/dev/fuse 不存在，此環境無法掛載 FUSE"
        return 1
      let fs : MemFS := { root := .dir [("hello.txt", .file "hello from Lean FUSE\n".toUTF8)] }
      let procMap := [("/uptime", "/proc/uptime"), ("/meminfo", "/proc/meminfo"),
        ("/version", "/proc/version"), ("/loadavg", "/proc/loadavg"),
        ("/cpuinfo", "/proc/cpuinfo")]
      IO.println s!"掛載於 {mountpoint}（Ctrl-C 或 fusermount3 -u 卸載）"
      let rc ← mount fs mountpoint procMap
      return rc.toUInt32
  | _ =>
      IO.eprintln "usage: fuseproc <mountpoint>"
      return 2
