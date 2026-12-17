/-!
# Admin.Security — SELinux/AppArmor/PAM/NSS 解析子集（leanux v1.6）

只讀解析，不修改任何安全設定：

- SELinux：`/sys/fs/selinux` 狀態探測、security context
  （`user:role:type:level`）解析、政策規則子集
  （`allow src tgt:class { perms };` 等 type enforcement 語句）。
- AppArmor：`/sys/kernel/security/apparmor` 探測、profile 解析子集
  （profile 名稱/flags、capability、檔案規則路徑+權限、network）。
- PAM：`/etc/pam.d/*` 設定解析（type/control/module/args，
  control 的 `[value=action ...]` 形式）。
- NSS：`/etc/nsswitch.conf` 解析（database → 來源清單含狀態動作）。
- passwd/group/shadow 格式解析。**shadow 只解析欄位結構，
  不做密碼驗證、不輸出雜湊內容到報告**（呼叫端自行負責）。

VM 現況（2026-12-17 實測）：`/sys/fs/selinux` 存在但為空
（SELinux 未啟用）、AppArmor securityfs 不存在；探測函數誠實回報。
-/

namespace Admin.Security

private def trim (s : String) : String := s.trimAscii.toString

private def splitWs (s : String) : List String :=
  (s.splitOn " ").flatMap (fun x => x.splitOn "\t") |>.filter (fun x => !x.isEmpty)

/-! ## SELinux -/

/-- SELinux security context：`user:role:type:level`
    （level 可含 `s0-s0:c0.c1023` 等冒號，取剩餘全部）。 -/
structure SeContext where
  user : String
  role : String
  type_ : String
  level : String := ""
deriving Repr, BEq, Inhabited

def parseSeContext (s : String) : Option SeContext :=
  match (trim s).splitOn ":" with
  | u :: r :: t :: rest =>
    some { user := u, role := r, type_ := t, level := String.intercalate ":" rest }
  | _ => none

/-- type enforcement 規則子集：`allow src tgt:class { p1 p2 };`
    與 `allow src tgt:class perm;`；auditallow/dontaudit/neverallow 同形。 -/
structure SeRule where
  kind : String        -- allow / auditallow / dontaudit / neverallow
  source : String
  target : String
  class_ : String
  perms : List String
deriving Repr, BEq, Inhabited

def parseSeRule (line : String) : Option SeRule :=
  let t := trim line
  let t := if t.endsWith ";" then (t.dropEnd 1).toString else t
  match splitWs t with
  | kind :: src :: rest =>
    if !["allow", "auditallow", "dontaudit", "neverallow"].contains kind then none
    else match rest with
      | tgtClass :: permParts =>
        match tgtClass.splitOn ":" with
        | [tgt, cls] =>
          let perms := permParts.flatMap (fun p =>
            splitWs ((p.replace "{" " ").replace "}" " "))
          some { kind, source := src, target := tgt, class_ := cls, perms }
        | _ => none
      | [] => none
  | _ => none

/-- 解析政策文字中的全部 TE 規則（跳過註解與其他語句）。 -/
def parseSePolicy (content : String) : List SeRule :=
  (content.splitOn "\n").filterMap (fun line =>
    let t := trim line
    if t.isEmpty || t.startsWith "#" then none else parseSeRule t)

/-- SELinux 狀態探測結果。 -/
structure SeStatus where
  present : Bool       -- /sys/fs/selinux 存在
  enforcing : Option Bool  -- enforce 檔內容（未啟用時 none）
deriving Repr, Inhabited

def probeSelinux : IO SeStatus := do
  let dir : System.FilePath := "/sys/fs/selinux"
  if !(← dir.pathExists) then return { present := false, enforcing := none }
  let enforceFile := dir / "enforce"
  if !(← enforceFile.pathExists) then
    return { present := true, enforcing := none }
  let content ← IO.FS.readFile enforceFile
  return { present := true, enforcing := some (trim content == "1") }

/-! ## AppArmor -/

/-- AppArmor profile 規則子集。 -/
inductive AaRule where
  | capability (name : String)
  | file (path : String) (perms : String)
  | network (family : String) (type_ : String)
  | other (raw : String)
deriving Repr, BEq, Inhabited

structure AaProfile where
  name : String
  flags : List String := []
  rules : List AaRule := []
deriving Repr, Inhabited

private def parseAaRule (line : String) : AaRule :=
  let t := trim (if line.endsWith "," then (line.dropEnd 1).toString else line)
  match splitWs t with
  | "capability" :: name :: _ => .capability name
  | "network" :: fam :: rest => .network fam (rest.headD "")
  | [path, perms] =>
    if path.startsWith "/" || path.startsWith "@" then .file path perms
    else .other t
  | _ => .other t

/-- 解析 AppArmor profile 文字（支援多個 profile、flags=(...)）。 -/
def parseAaProfiles (content : String) : List AaProfile :=
  let lines := content.splitOn "\n"
  let rec go : List String → Option AaProfile → List AaProfile → List AaProfile
    | [], cur, acc => (cur.map (· :: acc)).getD acc |>.reverse
    | line :: rest, cur, acc =>
      let t := trim line
      if t.isEmpty || t.startsWith "#" || t.startsWith "#include" then
        go rest cur acc
      else if t.endsWith "{" && cur.isNone then
        -- profile 標頭：`name flags=(complain) {` 或 `/path {`
        let header := trim (t.dropEnd 1).toString
        let parts := splitWs header
        let name := parts.headD ""
        let flags := parts.filterMap (fun p =>
          if p.startsWith "flags=" then
            some (((p.drop 6).toString.replace "(" "").replace ")" "")
          else none)
        go rest (some { name, flags }) acc
      else if t == "}" then
        go rest none ((cur.map (· :: acc)).getD acc)
      else match cur with
        | some prof =>
          go rest (some { prof with rules := prof.rules ++ [parseAaRule t] }) acc
        | none => go rest none acc
  go lines none []

/-- AppArmor 是否可用（securityfs 介面存在）。 -/
def probeAppArmor : IO Bool :=
  ("/sys/kernel/security/apparmor" : System.FilePath).pathExists

/-! ## PAM -/

/-- PAM 設定一行：`type control module-path [args...]`。 -/
structure PamEntry where
  type_ : String       -- auth / account / password / session
  control : String     -- required/requisite/sufficient/optional/[value=action ...]
  module_ : String
  args : List String := []
deriving Repr, BEq, Inhabited

def parsePamLine (line : String) : Option PamEntry :=
  let t := trim line
  if t.isEmpty || t.startsWith "#" then none
  else
    -- control 可能是 [success=ok default=ignore] 含空白形式
    let (type_, rest) := match splitWs t with
      | ty :: _ => (ty, trim ((t.drop ty.length).toString))
      | [] => ("", "")
    if !["auth", "account", "password", "session", "-auth", "-account",
          "-password", "-session"].contains type_ then none
    else if rest.startsWith "[" then
      match rest.splitOn "]" with
      | ctrl :: after :: _ =>
        match splitWs (trim after) with
        | mod :: args =>
          some { type_, control := ctrl ++ "]", module_ := mod, args }
        | [] => none
      | _ => none
    else match splitWs rest with
      | ctrl :: mod :: args =>
        some { type_, control := ctrl, module_ := mod, args }
      | _ => none

def parsePamConfig (content : String) : List PamEntry :=
  (content.splitOn "\n").filterMap parsePamLine

/-! ## NSS -/

/-- nsswitch 一行：database 與來源（含 `[STATUS=action]` 註記）。 -/
structure NssEntry where
  database : String
  sources : List String
deriving Repr, BEq, Inhabited

def parseNsswitch (content : String) : List NssEntry :=
  (content.splitOn "\n").filterMap (fun line =>
    let t := trim line
    if t.isEmpty || t.startsWith "#" then none
    else match t.splitOn ":" with
      | db :: rest :: _ =>
        some { database := trim db, sources := splitWs (trim rest) }
      | _ => none)

/-! ## passwd / group / shadow 格式 -/

structure PasswdEntry where
  name : String
  uid : Nat
  gid : Nat
  gecos : String := ""
  home : String := ""
  shell : String := ""
deriving Repr, BEq, Inhabited

def parsePasswdLine (line : String) : Option PasswdEntry :=
  match (trim line).splitOn ":" with
  | [name, _pw, uid, gid, gecos, home, shell] =>
    match uid.toNat?, gid.toNat? with
    | some u, some g => some { name, uid := u, gid := g, gecos, home, shell }
    | _, _ => none
  | _ => none

structure GroupEntry where
  name : String
  gid : Nat
  members : List String := []
deriving Repr, BEq, Inhabited

def parseGroupLine (line : String) : Option GroupEntry :=
  match (trim line).splitOn ":" with
  | [name, _pw, gid, members] =>
    gid.toNat?.map (fun g => {
      name, gid := g,
      members := if members.isEmpty then []
                 else members.splitOn "," })
  | _ => none

/-- shadow 欄位結構。`passwordField` 只標示種類
    （locked/empty/hash），**不保留雜湊內容**，避免外洩到報告。 -/
structure ShadowEntry where
  name : String
  passwordKind : String  -- "locked" / "empty" / "hash" / "disabled"
  lastChange : Option Nat := none
  minDays : Option Nat := none
  maxDays : Option Nat := none
  warnDays : Option Nat := none
deriving Repr, BEq, Inhabited

def parseShadowLine (line : String) : Option ShadowEntry :=
  match (trim line).splitOn ":" with
  | name :: pw :: rest =>
    let kind :=
      if pw.isEmpty then "empty"
      else if pw.startsWith "!" || pw.startsWith "*" then
        if pw.length > 1 then "locked" else "disabled"
      else "hash"
    let num (i : Nat) : Option Nat := (rest[i]?).bind (·.toNat?)
    some { name, passwordKind := kind,
           lastChange := num 0, minDays := num 1,
           maxDays := num 2, warnDays := num 3 }
  | _ => none

/-! ## 定理（樣本） -/

theorem parseSeContext_sample :
    (parseSeContext "system_u:system_r:httpd_t:s0").map SeContext.type_
      = some "httpd_t" := by native_decide

theorem parsePamLine_sample :
    (parsePamLine "auth required pam_unix.so nullok").map PamEntry.module_
      = some "pam_unix.so" := by native_decide

theorem parseShadowLine_no_hash :
    (parseShadowLine "root:$6$salt$hashvalue:19000:0:99999:7:::").map
      ShadowEntry.passwordKind = some "hash" := by native_decide

end Admin.Security
