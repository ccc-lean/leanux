/-! # Kern.StructDecode — strace struct 參數解碼（leanux v1.8）

純 Lean 解碼 tracee 記憶體中的 struct（x86_64 佈局），資料經
`peekRawFF`（PTRACE_PEEKDATA 逐字讀取）取得 ByteArray 後解碼：

- `sockaddr`：AF_INET（`{sa_family=AF_INET, sin_port=htons(80),
  sin_addr=inet_addr("127.0.0.1")}`）、AF_INET6（sin6_addr 全展開
  hex 群組 + scope_id）、AF_UNIX（路徑 / abstract `@name`）、
  AF_NETLINK（nl_pid/nl_groups）、其他 family 只印編號。
- `stat`（144 bytes）/ `statx`（256 bytes）：st_mode 型別+權限、
  st_size、st_ino、st_nlink、st_uid/gid、時間戳 sec.nsec。
- `timespec` / `timeval` / `itimerspec`。
- `pollfd` 陣列：fd/events（POLLIN|POLLOUT…）/revents。
- `iovec` 陣列標頭（ptr/len；buf 預覽由 Ptrace 逐段 peek）。

誠實限制：x86_64 佈局 only（stat/statx 欄位 offset 為 x86_64
kernel ABI）；sockaddr_in6 不做 :: 壓縮（全展開）；讀不到的
記憶體（PEEKDATA 失敗）回空 ByteArray，解碼端印位址不假裝；
pollfd/iovec 陣列上限各 16/8 個，超出以 `...` 標示。
-/

namespace Kern

@[extern "leanux_kern_peek_raw"]
opaque peekRawFF (pid : Int32) (addr : UInt64) (len : UInt32) :
  IO ByteArray

/-- 讀 tracee 記憶體原始 bytes（失敗/短讀回實際讀到的前綴）。 -/
def peekRaw (pid : Int32) (addr : Int) (len : Nat) : IO ByteArray :=
  if addr == 0 || len == 0 then return ByteArray.empty
  else peekRawFF pid addr.toNat.toUInt64 len.toUInt32

/-! ## 小端欄位讀取（越界回 0） -/

def rdU16 (b : ByteArray) (off : Nat) : Nat :=
  (b[off]?.map UInt8.toNat |>.getD 0) |||
    ((b[off + 1]?.map UInt8.toNat |>.getD 0) <<< 8)

def rdU32 (b : ByteArray) (off : Nat) : Nat :=
  rdU16 b off ||| (rdU16 b (off + 2) <<< 16)

def rdU64 (b : ByteArray) (off : Nat) : Nat :=
  rdU32 b off ||| (rdU32 b (off + 4) <<< 32)

def rdI64 (b : ByteArray) (off : Nat) : Int :=
  let v := rdU64 b off
  if v >= 0x8000000000000000 then (v : Int) - 0x10000000000000000
  else v

def rdI32 (b : ByteArray) (off : Nat) : Int :=
  let v := rdU32 b off
  if v >= 0x80000000 then (v : Int) - 0x100000000 else v

def rdI16 (b : ByteArray) (off : Nat) : Int :=
  let v := rdU16 b off
  if v >= 0x8000 then (v : Int) - 0x10000 else v

private def hex2 (n : Nat) : String :=
  let d := Nat.toDigits 16 n
  String.ofList (List.replicate (2 - d.length) '0' ++ d)

private def hex4 (n : Nat) : String :=
  let d := Nat.toDigits 16 n
  String.ofList (List.replicate (4 - d.length) '0' ++ d)

/-! ## sockaddr -/

def afName : Nat → String
  | 0 => "AF_UNSPEC" | 1 => "AF_UNIX" | 2 => "AF_INET" | 10 => "AF_INET6"
  | 16 => "AF_NETLINK" | 17 => "AF_PACKET" | n => s!"AF_{n}"

/-- 解碼 sockaddr（addrLen 為 syscall 傳入長度，0 = 不明用緩衝長度）。 -/
def decodeSockaddr (b : ByteArray) (addrLen : Nat := 0) : String :=
  if b.size < 2 then "{sa_family=?}"
  else
    let family := rdU16 b 0
    match family with
    | 2 =>  -- AF_INET: port BE @2, addr @4
      let port := ((b[2]?.map UInt8.toNat |>.getD 0) <<< 8) |||
        (b[3]?.map UInt8.toNat |>.getD 0)
      let ip := String.intercalate "."
        ((List.range 4).map fun i =>
          toString (b[4 + i]?.map UInt8.toNat |>.getD 0))
      s!"\{sa_family=AF_INET, sin_port=htons({port}), sin_addr=inet_addr(\"{ip}\")}"
    | 10 =>  -- AF_INET6: port BE @2, flowinfo @4, addr @8..24, scope @24
      let port := ((b[2]?.map UInt8.toNat |>.getD 0) <<< 8) |||
        (b[3]?.map UInt8.toNat |>.getD 0)
      let groups := (List.range 8).map fun i =>
        hex4 (((b[8 + 2 * i]?.map UInt8.toNat |>.getD 0) <<< 8) |||
          (b[9 + 2 * i]?.map UInt8.toNat |>.getD 0))
      let scope := rdU32 b 24
      let scopePart := if scope == 0 then ""
        else s!", sin6_scope_id={scope}"
      s!"\{sa_family=AF_INET6, sin6_port=htons({port}), sin6_flowinfo=htonl({rdU32 b 4}), inet_pton(AF_INET6, \"{String.intercalate ":" groups}\", &sin6_addr){scopePart}}"
    | 1 =>  -- AF_UNIX: sun_path @2（首 byte 0 = abstract）
      let avail := if addrLen > 2 then min (addrLen - 2) (b.size - 2)
                   else b.size - 2
      let raw := b.extract 2 (2 + avail)
      if raw.size > 0 && raw[0]! == 0 then
        let name := String.fromUTF8? (raw.extract 1 raw.size)
          |>.getD "<binary>"
        s!"\{sa_family=AF_UNIX, sun_path=@{name}}"
      else
        let nul := (List.range raw.size).find? (fun i => raw[i]! == 0)
          |>.getD raw.size
        let path := String.fromUTF8? (raw.extract 0 nul) |>.getD "<binary>"
        s!"\{sa_family=AF_UNIX, sun_path=\"{path}\"}"
    | 16 =>  -- AF_NETLINK: pad @2, nl_pid @4, nl_groups @8
      s!"\{sa_family=AF_NETLINK, nl_pid={rdU32 b 4}, nl_groups={rdU32 b 8}}"
    | n => s!"\{sa_family={afName n}}"

/-! ## stat / statx -/

/-- st_mode → `S_IFREG|0644` 形式。 -/
def modeString (mode : Nat) : String :=
  let typeName := match mode &&& 0o170000 with
    | 0o100000 => "S_IFREG" | 0o040000 => "S_IFDIR"
    | 0o120000 => "S_IFLNK" | 0o020000 => "S_IFCHR"
    | 0o060000 => "S_IFBLK" | 0o010000 => "S_IFIFO"
    | 0o140000 => "S_IFSOCK" | _ => "S_IF?"
  let perm := mode &&& 0o7777
  let digits := Nat.toDigits 8 perm
  let padded := String.ofList
    (List.replicate (4 - digits.length) '0' ++ digits)
  s!"{typeName}|{padded}"

private def fmtTs (sec : Int) (nsec : Nat) : String :=
  let d := toString nsec
  s!"{sec}.{String.ofList (List.replicate (9 - d.length) '0')}{d}"

/-- struct stat（x86_64，144 bytes）：
    dev@0 ino@8 nlink@16 mode@24 uid@28 gid@32 rdev@40 size@48
    blksize@56 blocks@64 atime@72/80 mtime@88/96 ctime@104/112。 -/
def decodeStat (b : ByteArray) : String :=
  if b.size < 120 then "{st_mode=?}"
  else
    s!"\{st_dev=makedev({rdU64 b 0 / 256}, {rdU64 b 0 % 256}), st_ino={rdU64 b 8}, st_mode={modeString (rdU32 b 24)}, st_nlink={rdU64 b 16}, st_uid={rdU32 b 28}, st_gid={rdU32 b 32}, st_blksize={rdI64 b 56}, st_blocks={rdI64 b 64}, st_size={rdI64 b 48}, st_atime={fmtTs (rdI64 b 72) (rdU64 b 80)}, st_mtime={fmtTs (rdI64 b 88) (rdU64 b 96)}, st_ctime={fmtTs (rdI64 b 104) (rdU64 b 112)}}"

/-- struct statx（256 bytes）：mask@0 blksize@4 attributes@8 nlink@16
    uid@20 gid@24 mode@28(u16) ino@32 size@40 blocks@48
    atime@64/72 btime@80/88 ctime@96/104 mtime@112/120
    rdev_major@128 rdev_minor@132 dev_major@136 dev_minor@140。 -/
def decodeStatx (b : ByteArray) : String :=
  if b.size < 144 then "{stx_mask=?}"
  else
    s!"\{stx_mask=0x{String.ofList (Nat.toDigits 16 (rdU32 b 0))}, stx_blksize={rdU32 b 4}, stx_attributes=0x{String.ofList (Nat.toDigits 16 (rdU64 b 8))}, stx_nlink={rdU32 b 16}, stx_uid={rdU32 b 20}, stx_gid={rdU32 b 24}, stx_mode={modeString (rdU16 b 28)}, stx_ino={rdU64 b 32}, stx_size={rdU64 b 40}, stx_blocks={rdU64 b 48}, stx_atime={fmtTs (rdI64 b 64) (rdU32 b 72)}, stx_btime={fmtTs (rdI64 b 80) (rdU32 b 88)}, stx_ctime={fmtTs (rdI64 b 96) (rdU32 b 104)}, stx_mtime={fmtTs (rdI64 b 112) (rdU32 b 120)}, stx_rdev_major={rdU32 b 128}, stx_rdev_minor={rdU32 b 132}, stx_dev_major={rdU32 b 136}, stx_dev_minor={rdU32 b 140}}"

/-! ## timespec / timeval / itimerspec -/

def decodeTimespec (b : ByteArray) (off : Nat := 0) : String :=
  if b.size < off + 16 then "{tv_sec=?, tv_nsec=?}"
  else s!"\{tv_sec={rdI64 b off}, tv_nsec={rdI64 b (off + 8)}}"

def decodeTimeval (b : ByteArray) (off : Nat := 0) : String :=
  if b.size < off + 16 then "{tv_sec=?, tv_usec=?}"
  else s!"\{tv_sec={rdI64 b off}, tv_usec={rdI64 b (off + 8)}}"

/-- itimerspec：it_interval timespec + it_value timespec。 -/
def decodeItimerspec (b : ByteArray) : String :=
  s!"\{it_interval={decodeTimespec b 0}, it_value={decodeTimespec b 16}}"

/-! ## pollfd 陣列 -/

def pollEventNames (mask : Nat) : String :=
  let table : List (Nat × String) := [
    (0x001, "POLLIN"), (0x002, "POLLPRI"), (0x004, "POLLOUT"),
    (0x008, "POLLERR"), (0x010, "POLLHUP"), (0x020, "POLLNVAL"),
    (0x040, "POLLRDNORM"), (0x080, "POLLRDBAND"), (0x100, "POLLWRNORM"),
    (0x200, "POLLWRBAND"), (0x400, "POLLMSG"), (0x2000, "POLLRDHUP") ]
  let names := table.filterMap fun (bit, name) =>
    if mask &&& bit != 0 then some name else none
  if names.isEmpty then "0" else String.intercalate "|" names

/-- pollfd 陣列（每項 8 bytes：fd i32、events i16、revents i16）。
    showRevents：exit 停點才有意義。 -/
def decodePollfds (b : ByteArray) (count : Nat)
    (showRevents : Bool := false) : String :=
  let shown := min count 16
  let items := (List.range shown).map fun i =>
    let off := i * 8
    let fd := rdI32 b off
    let ev := pollEventNames (rdU16 b (off + 4))
    if showRevents then
      s!"\{fd={fd}, events={ev}, revents={pollEventNames (rdU16 b (off + 6))}}"
    else s!"\{fd={fd}, events={ev}}"
  let suffix := if count > shown then ", ..." else ""
  s!"[{String.intercalate ", " items}{suffix}]"

/-! ## iovec 標頭 -/

/-- iovec 陣列標頭（每項 16 bytes：iov_base ptr、iov_len）。
    回 (base, len) 清單（上限 8）。 -/
def decodeIovecHeaders (b : ByteArray) (count : Nat) :
    List (Nat × Nat) :=
  (List.range (min count 8)).map fun i =>
    (rdU64 b (i * 16), rdU64 b (i * 16 + 8))

theorem modeString_reg : modeString 0o100644 = "S_IFREG|0644" := by
  native_decide
theorem pollEventNames_inout :
    pollEventNames (0x001 ||| 0x004) = "POLLIN|POLLOUT" := by native_decide
theorem decodeTimespec_sample :
    decodeTimespec ⟨#[5,0,0,0,0,0,0,0, 0x40,0xe2,0x01,0,0,0,0,0]⟩
      = "{tv_sec=5, tv_nsec=123456}" := by native_decide
theorem decodeSockaddr_in_sample :
    decodeSockaddr ⟨#[2,0, 0x1f,0x90, 127,0,0,1, 0,0,0,0,0,0,0,0]⟩ 16
      = "{sa_family=AF_INET, sin_port=htons(8080), sin_addr=inet_addr(\"127.0.0.1\")}" := by
  native_decide
theorem decodeSockaddr_un_sample :
    decodeSockaddr (⟨#[1,0]⟩ ++ "/tmp/x.sock".toUTF8 ++ ⟨#[0]⟩) 13
      = "{sa_family=AF_UNIX, sun_path=\"/tmp/x.sock\"}" := by native_decide
theorem decodeSockaddr_un_abstract :
    decodeSockaddr (⟨#[1,0,0]⟩ ++ "leanux".toUTF8) 9
      = "{sa_family=AF_UNIX, sun_path=@leanux}" := by native_decide

end Kern
