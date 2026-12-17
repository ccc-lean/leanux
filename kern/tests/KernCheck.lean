import Kern.Elf
import Kern.Ptrace

/-! KernCheck：ELF 解析對照 readelf、DWARF 樣本、strace 對照系統 strace。
由 kern/tests/run.sh 編譯連結後執行；參數為 DWARF 測試 binary 路徑。
`elfdump <path>` 模式印關鍵欄位供 run.sh 與 readelf 比對；
`strace-names` 模式只印 syscall 名稱序列供對照。 -/

open Kern

def check (name : String) (cond : Bool) : IO Bool := do
  IO.println s!"{if cond then "PASS" else "FAIL"} {name}"
  return cond

def main (args : List String) : IO UInt32 := do
  match args with
  | "elfdump" :: path :: _ =>
    match ← readElfFile path with
    | .error e => IO.eprintln e; return 1
    | .ok elf =>
      IO.println s!"type={elf.typeName} machine={elf.machineName} entry={elf.header.entry}"
      IO.println s!"sections={String.intercalate "," (elf.shdrs.map (·.name)).toList}"
      IO.println s!"needed={String.intercalate "," elf.neededLibs.toList}"
      IO.println s!"interp={elf.interpreter.getD "-"}"
      IO.println s!"dynsym={elf.dynSymbols.size} symtab={elf.symbols.size}"
      IO.println s!"dynamic={elf.dynamic.map (fun d => s!"{d.tag}:{d.val}:{d.str}")}"
      return 0
  | "strace-struct" :: bin :: _ =>
    let r ← traceCommand [bin] { print := false }
    for ev in r.events do
      IO.println s!"{ev.name}({ev.argsText}) = {ev.ret}"
    return 0
  | "strace-names" :: _ =>
    let r ← traceCommand ["/bin/echo", "hello"]
      { print := false, filter := ["execve", "write", "exit_group"] }
    for ev in r.events do IO.println ev.name
    return 0
  | _ =>
    let dwarfBin := args[0]?.getD "/bin/true"
    let resultsRef ← IO.mkRef (#[] : Array Bool)
    let t := fun (name : String) (cond : Bool) => do
      let r ← check name cond
      resultsRef.modify (·.push r)

    -- ELF: /bin/true
    match ← readElfFile "/bin/true" with
    | .error e => t s!"elf /bin/true parse ({e})" false
    | .ok elf =>
      t "elf class64" (elf.header.elfClass == 2)
      t "elf machine x86_64" (elf.header.machine == 62)
      t "elf type DYN" (elf.header.elfType == 3)
      t "elf entry nonzero" (elf.header.entry > 0)
      t "elf has .text" (elf.sectionByName ".text").isSome
      t "elf has .dynsym section" (elf.sectionByName ".dynsym").isSome
      t "elf dynsym nonempty" (elf.dynSymbols.size > 0)
      t "elf needed libc" (elf.neededLibs.any (·.startsWith "libc"))
      t "elf interp ld-linux"
        ((elf.interpreter.getD "").contains "ld-linux")
      t "elf isPie" elf.isPie
      t "elf LOAD segments" (elf.phdrs.any (·.pType == 1))
    -- ELF: leanux 執行檔（若存在）或 /bin/ls
    let bigPath := if ← System.FilePath.pathExists ".lake/build/bin/leanux"
      then ".lake/build/bin/leanux" else "/bin/ls"
    match ← readElfFile bigPath with
    | .error e => t s!"elf {bigPath} parse ({e})" false
    | .ok elf =>
      t s!"elf {bigPath} machine" (elf.header.machine == 62)
      t s!"elf {bigPath} sections>10" (elf.shdrs.size > 10)
      t s!"elf {bigPath} dynsym>0" (elf.dynSymbols.size > 0)
    -- ELF 錯誤路徑
    t "elf bad magic rejected"
      ((parseElf (ByteArray.mk (Array.replicate 64 0))).isOk == false)
    t "elf tiny rejected" ((parseElf ⟨#[0x7f, 0x45]⟩).isOk == false)

    -- DWARF: -g 編譯的測試 binary
    match ← readElfFile dwarfBin with
    | .error e => t s!"dwarf bin parse ({e})" false
    | .ok elf =>
      match elf.sectionByName ".debug_line" with
      | none => t "dwarf .debug_line exists" false
      | some sec =>
        match parseDebugLine (elf.sectionData sec) with
        | .error e => t s!"dwarf line parse ({e})" false
        | .ok lp =>
          t "dwarf line version 2-4" (lp.version >= 2 && lp.version <= 4)
          t "dwarf line files nonempty" (lp.files.size > 1)
          t "dwarf line rows nonempty" (lp.rows.size > 0)
          t "dwarf line row addr nonzero" (lp.rows.any (·.address > 0))
          t "dwarf line row line>0" (lp.rows.any (·.line > 0))
      match elf.sectionByName ".debug_abbrev" with
      | none => t "dwarf .debug_abbrev exists" false
      | some sec =>
        let abbrevs := parseDebugAbbrev (elf.sectionData sec)
        t "dwarf abbrev nonempty" (abbrevs.size > 0)
        t "dwarf abbrev has attrs" (abbrevs.any (·.attrs.size > 0))
      match elf.sectionByName ".debug_info" with
      | none => t "dwarf .debug_info exists" false
      | some sec =>
        match parseDebugInfoHeader (elf.sectionData sec) with
        | .error e => t s!"dwarf info header ({e})" false
        | .ok h =>
          t "dwarf info version" (h.version >= 2 && h.version <= 5)
          t "dwarf info addrSize 8" (h.addressSize == 8)

    -- strace: /bin/echo hello
    let r ← traceCommand ["/bin/echo", "hello"] { print := false }
    let names := r.events.map (·.name)
    t "strace echo exit 0" (r.exitCode == 0)
    t "strace echo execve" (names.contains "execve")
    t "strace echo write" (names.contains "write")
    t "strace echo exit_group" (names.contains "exit_group")
    t "strace execve path arg"
      (r.events.any fun ev => ev.name == "execve" && ev.argsText.contains "/bin/echo")
    t "strace write buf preview"
      (r.events.any fun ev => ev.name == "write" && ev.argsText.contains "hello")
    t "strace write ret 6"
      (r.events.any fun ev => ev.name == "write" && ev.ret == 6)
    -- 過濾
    let rf ← traceCommand ["/bin/echo", "x"]
      { print := false, filter := ["write"] }
    t "strace filter only write"
      (rf.events.all (·.name == "write") && rf.events.size >= 1)
    -- 統計
    t "strace stats write>=1"
      (r.stats.any fun (n, c, _) => n == "write" && c >= 1)
    -- -f 跟隨 fork：sh -c 'echo hi' 應見至少 2 次 execve
    let rfork ← traceCommand ["/bin/sh", "-c", "/bin/echo hi"]
      { print := false, followFork := true }
    let execCount := (rfork.events.filter (·.name == "execve")).size
    t s!"strace -f execve>=2 (got {execCount})" (execCount >= 2)
    t "strace -f exit 0" (rfork.exitCode == 0)
    -- pathname 字串：cat 不存在檔案 → openat 路徑 + 錯誤
    let rcat ← traceCommand ["/bin/cat", "/nonexistent-leanux-xyz"]
      { print := false }
    t "strace openat path+error"
      (rcat.events.any fun ev =>
        ev.name == "openat" && ev.argsText.contains "nonexistent-leanux-xyz"
          && ev.isError)
    -- attach：sleep 0.3
    let pid ← spawnPlain ["/bin/sleep", "0.3"]
    let ratt ← traceAttach pid { print := false }
    t "strace attach exit 0" (ratt.exitCode == 0)
    t "strace attach saw nanosleep/clock_nanosleep"
      (ratt.events.any fun ev =>
        ev.name == "nanosleep" || ev.name == "clock_nanosleep"
          || ev.name == "restart_syscall")

    -- struct 解碼（v1.8）：純函數
    t "decode sockaddr_in"
      (decodeSockaddr ⟨#[2,0, 0x1f,0x90, 127,0,0,1, 0,0,0,0,0,0,0,0]⟩ 16
        == "{sa_family=AF_INET, sin_port=htons(8080), sin_addr=inet_addr(\"127.0.0.1\")}")
    t "decode sockaddr_un abstract"
      ((decodeSockaddr (⟨#[1,0,0]⟩ ++ "leanux".toUTF8) 9).contains "sun_path=@leanux")
    t "decode modeString" (modeString 0o100644 == "S_IFREG|0644" &&
      modeString 0o040755 == "S_IFDIR|0755")
    t "decode pollfds"
      (decodePollfds ⟨#[3,0,0,0, 1,0, 1,0]⟩ 1 true
        == "[{fd=3, events=POLLIN, revents=POLLIN}]")
    t "structArgs statx exit"
      (structArgs "statx" == [(4, .statx, true)] && hasExitStruct "statx")
    -- struct 解碼實測：樣本程式（run.sh 編譯傳入 arg2）
    let structBin := args[1]?.getD "kern/build/struct_sample"
    if ← System.FilePath.pathExists structBin then
      let rs ← traceCommand [structBin] { print := false }
      let has := fun (name sub : String) => rs.events.any fun ev =>
        ev.name == name && ev.argsText.contains sub
      IO.println "  --- struct sample trace（節錄）---"
      for ev in rs.events do
        if ["stat", "newfstatat", "statx", "clock_gettime", "nanosleep",
            "gettimeofday", "poll", "writev", "bind", "connect",
            "getsockname"].contains ev.name then
          IO.println s!"  {ev.name}({ev.argsText}) = {ev.ret}"
      t "strace struct stat/newfstatat st_mode+st_size"
        (has "newfstatat" "st_mode=S_IFREG" || has "stat" "st_mode=S_IFREG")
      t "strace struct statx stx_mode+stx_size"
        (has "statx" "stx_mode=S_IFREG" && has "statx" "stx_size=")
      t "strace struct clock_gettime tv_sec"
        (has "clock_gettime" "tv_sec=")
      t "strace struct nanosleep timespec"
        (has "nanosleep" "{tv_sec=0, tv_nsec=1000000}")
      t "strace struct gettimeofday tv_usec"
        (has "gettimeofday" "tv_usec=")
      t "strace struct poll revents=POLLIN"
        (has "poll" "revents=POLLIN")
      t "strace struct writev iovec preview"
        (has "writev" "iov_base=\"hello \"" && has "writev" "iov_len=6")
      t "strace struct bind sockaddr_in"
        (has "bind" "sin_port=htons(18080)" &&
         has "bind" "inet_addr(\"127.0.0.1\")")
      t "strace struct bind sockaddr_in6"
        (has "bind" "AF_INET6" && has "bind" "sin6_port=htons(18081)")
      t "strace struct bind sockaddr_un"
        (has "bind" "sun_path=\"/tmp/leanux-struct-test.sock\"")
      t "strace struct getsockname exit decode"
        (has "getsockname" "sin_port=htons(18080)")
      t "strace struct connect sockaddr_in"
        (has "connect" "sin_port=htons(9)")
    else
      IO.println s!"  (struct 樣本 {structBin} 不存在，跳過實測——誠實標示)"

    let results ← resultsRef.get
    let passed := (results.filter id).size
    IO.println s!"{passed}/{results.size} passed"
    return if passed == results.size then 0 else 1
