import Admin.Sat
import Admin.PkgSolve
import Admin.Security

/-! SatCheck：DPLL（鴿籠 unsat、隨機 vs 暴力）、套件求解樣本 +
真實 apt 對照子集、SELinux/AppArmor/PAM/NSS/passwd 解析樣本。 -/

open Admin.Sat Admin.PkgSolve Admin.Security

/-- 鴿籠原理：n+1 隻鴿子放 n 個洞（變數 p_{i,j} = i*n+j+1）。 -/
def pigeonhole (n : Nat) : Formula :=
  let var (i j : Nat) : Lit := Int.ofNat (i * n + j + 1)
  let eachPigeon := (List.range (n + 1)).map (fun i =>
    (List.range n).map (fun j => var i j))
  let noShare := (List.range n).flatMap (fun j =>
    (List.range (n + 1)).flatMap (fun i =>
      (List.range (n + 1)).filterMap (fun k =>
        if i < k then some [-(var i j), -(var k j)] else none)))
  eachPigeon ++ noShare

/-- 簡易 LCG 隨機公式產生器（固定種子可重現）。 -/
def randFormula (seed nVars nClauses : Nat) : Formula :=
  let rec go : Nat → Nat → Formula → Formula
    | 0, _, acc => acc
    | k + 1, s, acc =>
      let s1 := (s * 1103515245 + 12345) % 2147483648
      let s2 := (s1 * 1103515245 + 12345) % 2147483648
      let s3 := (s2 * 1103515245 + 12345) % 2147483648
      let lit (x : Nat) : Lit :=
        let v := x % nVars + 1
        if (x / nVars) % 2 == 0 then Int.ofNat v else -(Int.ofNat v)
      go k s3 ([lit s1, lit s2, lit s3] :: acc)
  go nClauses seed []

def sampleUniverse : List PkgInfo := [
  { name := "app", depends := [["liba", "libb"], ["libc"]] },
  { name := "liba", depends := [["libc"]], conflicts := ["libb"] },
  { name := "libb", provides := ["virt-lib"] },
  { name := "libc" },
  { name := "tool", depends := [["virt-lib"]] },
  { name := "bad", depends := [["nonexistent"]] }
]

def main : IO UInt32 := do
  let fails ← IO.mkRef 0
  let check (name : String) (cond : Bool) : IO Unit := do
    if cond then IO.println s!"PASS {name}"
    else IO.println s!"FAIL {name}"; fails.modify (· + 1)

  -- SAT 基本
  check "empty sat" (isSat [])
  check "empty clause unsat" (!isSat [[]])
  check "unit" (solve [[1]] == some [(1, true)])
  check "contradiction unsat" (!isSat [[1], [-1]])
  check "2sat sample" (isSat [[1, 2], [-1, 2], [-2, 3]])
  -- 鴿籠
  check "pigeonhole 3 unsat" (!isSat (pigeonhole 3))
  check "pigeonhole 4 unsat" (!isSat (pigeonhole 4))
  -- 隨機 vs 暴力（20 組，8 變數 30 子句）
  let mut agree := true
  for seed in List.range 20 do
    let f := randFormula (seed * 7919 + 13) 8 30
    if isSat f != (bruteForce f).isSome then agree := false
    match solve f with
    | some a => if !satFormula a f then agree := false
    | none => pure ()
  check "random vs brute 20" agree

  -- 套件求解樣本
  let sol := solveInstall sampleUniverse ["app"]
  check "pkg app sat" sol.isSome
  check "pkg app satisfies" (sol.map
    (satisfies sampleUniverse ["app"] []) |>.getD false)
  check "pkg app minimal" (sol.map (fun l => decide (l.length ≤ 3)) |>.getD false)
  let solTool := solveInstall sampleUniverse ["tool"]
  check "pkg provides" (solTool.map (·.contains "libb") |>.getD false)
  check "pkg missing dep unsat" (solveInstall sampleUniverse ["bad"]).isNone
  check "pkg conflict unsat"
    (solveInstall sampleUniverse ["liba", "libb"]).isNone
  let solFixed := solveInstall sampleUniverse ["app"] ["libc"]
  check "pkg fixed installed" (solFixed.map (·.contains "libc") |>.getD false)

  -- 真實資料：dpkg 已安裝 + apt 索引，求解 hello（apt-get -s 對照子集）
  let status ← Pkg.readStatus
  let installedInfos := (Pkg.installed status).toList.map ofPackage
  let indexFiles ← Pkg.Apt.listIndexFiles
  if indexFiles.isEmpty then
    IO.println "SKIP apt index unavailable"
  else
    -- 只讀 main 索引找 hello（避免掃全部）
    let mut helloEntry : Option Pkg.Apt.IndexEntry := none
    for f in indexFiles do
      if helloEntry.isNone then
        let entries ← Pkg.Apt.readIndexFile f
        helloEntry := entries.find? (fun e => e.name == "hello")
    match helloEntry with
    | none => IO.println "SKIP hello not in index"
    | some e =>
      let uni := closureUniverse installedInfos [ofIndexEntry e] ["hello"]
      let sol := solveInstall uni ["hello"]
        (installedInfos.map PkgInfo.name |>.filter
          (fun n => uni.any (fun p => p.name == n)))
      check "real hello sat" sol.isSome
      check "real hello in set" (sol.map (·.contains "hello") |>.getD false)
      IO.println s!"INFO real hello uni={uni.length} sol={sol}"

  -- Security 解析樣本
  check "secontext" (((parseSeContext "system_u:system_r:httpd_t:s0-s0:c0.c1023").map SeContext.level) == some "s0-s0:c0.c1023")
  check "se rule" (((parseSeRule "allow httpd_t httpd_log_t:file { read write };").map SeRule.perms) == some ["read", "write"])
  check "se policy" ((parseSePolicy
    "# comment\nallow a_t b_t:tcp_socket name_bind;\nneverallow a_t c_t:file write;\ntype x_t;").length == 2)
  let aa := parseAaProfiles
    "/usr/bin/foo flags=(complain) {\n  capability net_bind_service,\n  /etc/foo.conf r,\n  network inet stream,\n}\n"
  check "apparmor profile" (aa.length == 1 &&
    (aa.head?.map AaProfile.name) == some "/usr/bin/foo" &&
    (aa.head?.map (·.rules.length)) == some 3)
  check "pam line" (((parsePamLine "auth [success=1 default=ignore] pam_unix.so nullok").map PamEntry.control) == some "[success=1 default=ignore]")
  check "pam config" ((parsePamConfig
    "# c\nauth required pam_env.so\nsession optional pam_systemd.so\n").length == 2)
  check "nsswitch" ((parseNsswitch "passwd: files systemd\n#x\nhosts: files dns\n").length == 2)
  check "passwd" (((parsePasswdLine "root:x:0:0:root:/root:/bin/bash").map PasswdEntry.uid) == some 0)
  check "group" (((parseGroupLine "sudo:x:27:alice,bob").map GroupEntry.members) == some ["alice", "bob"])
  check "shadow locked" (((parseShadowLine "daemon:*:19000:0:99999:7:::").map ShadowEntry.passwordKind) == some "disabled")
  -- 真實檔案冒煙
  let nss ← IO.FS.readFile "/etc/nsswitch.conf"
  check "real nsswitch" (!(parseNsswitch nss).isEmpty)
  let passwd ← IO.FS.readFile "/etc/passwd"
  let pwEntries := (passwd.splitOn "\n").filterMap parsePasswdLine
  check "real passwd root" (pwEntries.any (fun e => e.name == "root" && e.uid == 0))
  let pam ← IO.FS.readFile "/etc/pam.d/common-auth"
  check "real pam" (!(parsePamConfig pam).isEmpty)
  let se ← probeSelinux
  let aaAvail ← probeAppArmor
  IO.println s!"INFO selinux present={se.present} enforcing={se.enforcing} apparmor={aaAvail}"

  let nFails ← fails.get
  if nFails == 0 then IO.println "ALL PASS"; return 0
  else IO.println s!"{nFails} FAILURES"; return 1
