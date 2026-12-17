import Srv.Http
import Srv.H2
import Srv.Cache
import Svc.Dbus
import Svc.Unit
import Web.Json
import Tools.Archive
import Tools.Regex

/-! # FuzzCheck — 解析器 fuzz harness（leanux v1.0 穩定化）

固定 seed LCG 產生三類輸入餵每個解析器（每解析器 ≥10000 案例）：
1. 純隨機 bytes
2. 合法種子變異（byte 翻轉 / 截斷 / 插入有趣 token / 長度欄位灌大）
3. 結構化產生（接近合法文法的隨機組合）

斷言：不 crash（process 活著跑完即證）、不無限迴圈（run.sh 以 timeout
保護，逾時即失敗）、錯誤一律回 Except/None/needMore/incomplete，
且成功結果滿足基本不變量（消耗長度 ≤ 輸入、body ≤ 上限、
HPACK 動態表 ≤ maxSize、JSON render 後可再 parse 等）。

執行：`sh tests/fuzz/run.sh`（可傳 seed 與每解析器案例數）。
-/

namespace Fuzz

/-- LCG 隨機源（固定 seed 可重現）。 -/
structure Rng where
  state : UInt64

def Rng.next (r : Rng) : Rng × UInt64 :=
  let s := r.state * 6364136223846793005 + 1442695040888963407
  ({ state := s }, s >>> 33)

def Rng.below (r : Rng) (n : Nat) : Rng × Nat :=
  let (r, v) := r.next
  (r, if n == 0 then 0 else v.toNat % n)

def Rng.byte (r : Rng) : Rng × UInt8 :=
  let (r, v) := r.below 256
  (r, v.toUInt8)

def Rng.bytes (r : Rng) (len : Nat) : Rng × ByteArray := Id.run do
  let mut rng := r
  let mut out := ByteArray.empty
  for _ in [0:len] do
    let (r', b) := rng.byte
    rng := r'
    out := out.push b
  return (rng, out)

/-- 從 alphabet 隨機組字串（結構化產生用）。 -/
def Rng.pickStr (r : Rng) (alpha : Array String) (len : Nat) : Rng × String :=
  Id.run do
    let mut rng := r
    let mut out := ""
    for _ in [0:len] do
      let (r', i) := rng.below alpha.size
      rng := r'
      out := out ++ alpha[i]!
    return (rng, out)

/-- 有趣 token：邊界長度、分隔符、協定關鍵字。 -/
def tokens : Array ByteArray := #[
  "\r\n".toUTF8, "\r\n\r\n".toUTF8, "0".toUTF8, "-1".toUTF8,
  "999999999999999999999".toUTF8, "Content-Length: 5".toUTF8,
  "Transfer-Encoding: chunked".toUTF8, ":".toUTF8, "\x00".toUTF8,
  "HTTP/1.1".toUTF8, "*3\r\n".toUTF8, "$-1\r\n".toUTF8,
  "2147483647".toUTF8, "4294967295".toUTF8, "\xff\xff\xff\xff".toUTF8,
  "[]{}".toUTF8, "\"\\u00".toUTF8, "[Unit]\n".toUTF8, "a{sv}".toUTF8 ]

/-- 對種子做 1–4 次變異。 -/
def mutate (r : Rng) (seed : ByteArray) : Rng × ByteArray := Id.run do
  let mut rng := r
  let mut buf := seed
  let (r', nMut) := rng.below 4
  rng := r'
  for _ in [0:nMut + 1] do
    let (r', kind) := rng.below 5
    rng := r'
    match kind with
    | 0 =>  -- byte 翻轉
      if buf.size > 0 then
        let (r', i) := rng.below buf.size
        rng := r'
        let (r', b) := rng.byte
        rng := r'
        buf := buf.set! i b
    | 1 =>  -- 截斷
      if buf.size > 0 then
        let (r', i) := rng.below buf.size
        rng := r'
        buf := buf.extract 0 i
    | 2 =>  -- 插入 token
      let (r', ti) := rng.below tokens.size
      rng := r'
      let (r', i) := rng.below (buf.size + 1)
      rng := r'
      buf := buf.extract 0 i ++ tokens[ti]! ++ buf.extract i buf.size
    | 3 =>  -- 刪除一段
      if buf.size > 1 then
        let (r', i) := rng.below buf.size
        rng := r'
        let (r', len) := rng.below (buf.size - i)
        rng := r'
        buf := buf.extract 0 i ++ buf.extract (i + len) buf.size
    | _ =>  -- 重複一段（放大）
      if buf.size > 0 then
        let (r', i) := rng.below buf.size
        rng := r'
        let (r', len) := rng.below (min 64 (buf.size - i))
        rng := r'
        let seg := buf.extract i (i + len)
        buf := buf.extract 0 i ++ seg ++ seg ++ buf.extract i buf.size
  return (rng, buf)

/-- 產生一個案例：1/3 隨機、1/3 種子變異、1/3 結構化（由呼叫端給產生器）。 -/
def genCase (r : Rng) (seeds : Array ByteArray)
    (structured : Rng → Rng × ByteArray) : Rng × ByteArray :=
  let (r, kind) := r.below 3
  match kind with
  | 0 =>
    let (r, len) := r.below 512
    r.bytes len
  | 1 =>
    let (r, i) := r.below seeds.size
    mutate r seeds[i]!
  | _ => structured r

structure Stats where
  total : Nat := 0
  ok : Nat := 0
  err : Nat := 0
  incomplete : Nat := 0
  violations : Nat := 0
deriving Repr

def Stats.report (name : String) (s : Stats) : String :=
  s!"{name}: total={s.total} ok={s.ok} err={s.err} " ++
  s!"incomplete={s.incomplete} violations={s.violations}"

/-! ## 各解析器 fuzz -/

def httpSeeds : Array ByteArray := #[
  "GET /index.html HTTP/1.1\r\nHost: example.com\r\n\r\n".toUTF8,
  "POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: 5\r\n\r\nhello".toUTF8,
  "POST /up HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\n\r\n".toUTF8,
  "GET /a?b=c HTTP/1.0\r\nConnection: keep-alive\r\nX-Test: 1\r\n\r\n".toUTF8 ]

def fuzzHttp (r : Rng) (n : Nat) : Rng × Stats := Id.run do
  let mut rng := r
  let mut st : Stats := {}
  let alpha := #["GET ", "POST ", "/path", " HTTP/1.1", "\r\n", "Host: x",
    "Content-Length: ", "0", "5", "99999", "Transfer-Encoding: chunked",
    ":", " ", "body", "\r\n\r\n", "a"]
  for _ in [0:n] do
    let (r', buf) := genCase rng httpSeeds (fun r =>
      let (r, len) := r.below 12
      let (r, s) := r.pickStr alpha len
      (r, s.toUTF8))
    rng := r'
    st := { st with total := st.total + 1 }
    match Srv.parseRequest buf with
    | .needMore => st := { st with incomplete := st.incomplete + 1 }
    | .error _ => st := { st with err := st.err + 1 }
    | .ok req consumed =>
      st := { st with ok := st.ok + 1 }
      if consumed > buf.size || consumed == 0 || req.body.size > 16777216 then
        st := { st with violations := st.violations + 1 }
  return (rng, st)

def hpackSeeds : Array ByteArray := #[
  ByteArray.mk #[0x82, 0x84, 0x86],
  ByteArray.mk #[0x40, 0x03, 0x66, 0x6f, 0x6f, 0x03, 0x62, 0x61, 0x72],
  ByteArray.mk #[0x82, 0x86, 0x84, 0x41, 0x0f, 0x77, 0x77, 0x77, 0x2e,
    0x65, 0x78, 0x61, 0x6d, 0x70, 0x6c, 0x65, 0x2e, 0x63, 0x6f, 0x6d],
  -- Huffman 編碼樣本（RFC 7541 C.4.1 首請求）
  ByteArray.mk #[0x82, 0x86, 0x84, 0x41, 0x8c, 0xf1, 0xe3, 0xc2, 0xe5, 0xf2,
    0x3a, 0x6b, 0xa0, 0xab, 0x90, 0xf4, 0xff] ]

def fuzzHpack (r : Rng) (n : Nat) : Rng × Stats := Id.run do
  let mut rng := r
  let mut st : Stats := {}
  -- 跨案例共用 decoder（模擬同連線連續 header block，動態表累積）
  let mut decoder : Srv.H2.Decoder := {}
  for i in [0:n] do
    if i % 100 == 0 then decoder := {}
    let (r', buf) := genCase rng hpackSeeds (fun r =>
      let (r, len) := r.below 64
      r.bytes len)
    rng := r'
    st := { st with total := st.total + 1 }
    match Srv.H2.decodeHeaderBlock decoder buf with
    | .error _ => st := { st with err := st.err + 1 }
    | .ok (fields, d) =>
      decoder := d
      st := { st with ok := st.ok + 1 }
      if d.dynSize > d.maxSize || d.maxSize > 4096 then
        st := { st with violations := st.violations + 1 }
      -- 欄位數不應遠超輸入長度（每欄位至少 1 byte 輸入）
      if fields.length > buf.size then
        st := { st with violations := st.violations + 1 }
  return (rng, st)

def respSeeds : Array ByteArray := #[
  "*2\r\n$3\r\nGET\r\n$3\r\nfoo\r\n".toUTF8,
  "+PONG\r\n".toUTF8, ":12345\r\n".toUTF8, "$-1\r\n".toUTF8,
  "*3\r\n$3\r\nSET\r\n$1\r\nk\r\n$5\r\nvalue\r\n".toUTF8,
  "*-1\r\n".toUTF8, "-ERR unknown\r\n".toUTF8 ]

def fuzzResp (r : Rng) (n : Nat) : Rng × Stats := Id.run do
  let mut rng := r
  let mut st : Stats := {}
  let alpha := #["*", "$", "+", "-", ":", "0", "-1", "3", "999999999",
    "\r\n", "abc", "GET", " "]
  for _ in [0:n] do
    let (r', buf) := genCase rng respSeeds (fun r =>
      let (r, len) := r.below 16
      let (r, s) := r.pickStr alpha len
      (r, s.toUTF8))
    rng := r'
    st := { st with total := st.total + 1 }
    match Srv.Cache.parse buf with
    | .incomplete => st := { st with incomplete := st.incomplete + 1 }
    | .error _ => st := { st with err := st.err + 1 }
    | .ok _ next =>
      st := { st with ok := st.ok + 1 }
      if next > buf.size || next == 0 then
        st := { st with violations := st.violations + 1 }
  return (rng, st)

def dbusSeeds : Array ByteArray :=
  let m1 : Svc.Dbus.Message :=
    { msgType := 1, serial := 1,
      fields := [(6, .string "org.freedesktop.DBus"), (2, .string "ListNames"),
                 (1, .objectPath "/org/freedesktop/DBus")],
      body := [] }
  let m2 : Svc.Dbus.Message :=
    { msgType := 2, serial := 2,
      body := [.array .string [.string "a", .string "b"],
               .dictEntry (.string "k") (.variant .uint32 (.uint32 42)),
               .struct [.int32 (-7), .bool true, .double 3.5]] }
  #[Svc.Dbus.Message.encode m1, Svc.Dbus.Message.encode m2]

def fuzzDbus (r : Rng) (n : Nat) : Rng × Stats := Id.run do
  let mut rng := r
  let mut st : Stats := {}
  let sigAlpha := #["y", "b", "n", "q", "i", "u", "x", "t", "d", "s", "o",
    "g", "a", "v", "(", ")", "{", "}", "h", "z"]
  for _ in [0:n] do
    let (r', buf) := genCase rng dbusSeeds (fun r =>
      -- 結構化：隨機簽名 + 隨機 body bytes 走 decodeValues
      let (r, len) := r.below 8
      let (r, sig) := r.pickStr sigAlpha len
      let (r, blen) := r.below 64
      let (r, body) := r.bytes blen
      (r, sig.toUTF8 ++ ByteArray.mk #[0] ++ body))
    rng := r'
    st := { st with total := st.total + 1 }
    -- 一半案例走 Message.decode，一半走 decodeValues（以 0 分隔簽名/body）
    let (r', mode) := rng.below 2
    rng := r'
    if mode == 0 then
      match Svc.Dbus.Message.decode buf with
      | .error _ => st := { st with err := st.err + 1 }
      | .ok _ => st := { st with ok := st.ok + 1 }
    else
      match buf.toList.findIdx? (· == 0) with
      | none => st := { st with err := st.err + 1 }
      | some zi =>
        let sig := String.fromUTF8! (buf.extract 0 zi)
        let body := buf.extract (zi + 1) buf.size
        match Svc.Dbus.decodeValues body sig 0 with
        | .error _ => st := { st with err := st.err + 1 }
        | .ok _ => st := { st with ok := st.ok + 1 }
  return (rng, st)

def jsonSeeds : Array ByteArray := #[
  "{\"a\": [1, 2.5, true, null], \"b\": {\"c\": \"x\\u00e9\"}}".toUTF8,
  "[1,\"two\",false,{\"k\":[]}]".toUTF8,
  "\"hello\\nworld\"".toUTF8, "-1.5e10".toUTF8 ]

def fuzzJson (r : Rng) (n : Nat) : Rng × Stats := Id.run do
  let mut rng := r
  let mut st : Stats := {}
  let alpha := #["{", "}", "[", "]", "\"a\"", ":", ",", "1", "-2.5e3",
    "true", "false", "null", "\"\\u00e9\"", " ", "\"x\""]
  for _ in [0:n] do
    let (r', buf) := genCase rng jsonSeeds (fun r =>
      let (r, len) := r.below 24
      let (r, s) := r.pickStr alpha len
      (r, s.toUTF8))
    rng := r'
    st := { st with total := st.total + 1 }
    match String.fromUTF8? buf with
    | none => st := { st with err := st.err + 1 }
    | some s =>
      match Web.Json.parse s with
      | none => st := { st with err := st.err + 1 }
      | some j =>
        st := { st with ok := st.ok + 1 }
        -- render 後必須能再 parse（往返不變量）
        if (Web.Json.parse (Web.Json.render j)).isNone then
          st := { st with violations := st.violations + 1 }
  return (rng, st)

def tarSeeds : Array ByteArray :=
  match Tools.tarCreate [{ name := "a.txt", data := "hello\n".toUTF8 },
                         { name := "dir/b.bin", data := ByteArray.mk #[0, 1, 2, 3] }] with
  | .ok b => #[b]
  | .error _ => #["".toUTF8]

def fuzzTar (r : Rng) (n : Nat) : Rng × Stats := Id.run do
  let mut rng := r
  let mut st : Stats := {}
  for _ in [0:n] do
    let (r', buf) := genCase rng tarSeeds (fun r =>
      -- 結構化：512 對齊的隨機區塊（模擬 header 形狀）
      let (r, blocks) := r.below 4
      r.bytes ((blocks + 1) * 512))
    rng := r'
    st := { st with total := st.total + 1 }
    match Tools.tarParse buf with
    | .error _ => st := { st with err := st.err + 1 }
    | .ok entries =>
      st := { st with ok := st.ok + 1 }
      let totalData := entries.foldl (fun acc e => acc + e.data.size) 0
      if totalData > buf.size then
        st := { st with violations := st.violations + 1 }
  return (rng, st)

def regexSeeds : Array ByteArray := #[
  "(a+)+$".toUTF8, "[a-z]+@[a-z]+\\.(com|org)".toUTF8,
  "^(foo|bar|baz)*$".toUTF8, "a{2,5}b?c*".toUTF8,
  "[[:alpha:]][[:alnum:]_]*".toUTF8, "(?:x|y)+z".toUTF8 ]

def fuzzRegex (r : Rng) (n : Nat) : Rng × Stats := Id.run do
  let mut rng := r
  let mut st : Stats := {}
  let alpha := #["a", "b", ".", "*", "+", "?", "|", "(", ")", "[a-z]",
    "[^0-9]", "{2,3}", "^", "$", "\\d", "\\w", "(?:", "]", "x"]
  let inputs := ["", "a", "aaaaaaaaaaaa", "foo@bar.com", "xyz123",
    "aaaaaaaaaaaaaaaaaaaaaaaaaaaaab", "abababababababab"]
  for _ in [0:n] do
    let (r', buf) := genCase rng regexSeeds (fun r =>
      let (r, len) := r.below 14
      let (r, s) := r.pickStr alpha len
      (r, s.toUTF8))
    rng := r'
    st := { st with total := st.total + 1 }
    match String.fromUTF8? buf with
    | none => st := { st with err := st.err + 1 }
    | some pat =>
      match Tools.Regex.parse pat with
      | .error _ => st := { st with err := st.err + 1 }
      | .ok re =>
        st := { st with ok := st.ok + 1 }
        -- 對固定輸入跑匹配（ReDoS 形狀靠 run.sh timeout 抓）
        for inp in inputs do
          let _ := Tools.Regex.isMatch re inp
          let _ := Tools.Regex.fullMatch re inp
  return (rng, st)

def unitSeeds : Array ByteArray := #[
  "[Unit]\nDescription=Test\nAfter=network.target\n\n[Service]\nExecStart=/bin/true\nRestart=on-failure\n".toUTF8,
  "# comment\n[Install]\nWantedBy=multi-user.target\n".toUTF8,
  "[Service]\nEnvironment=A=1 \\\n  B=2\n".toUTF8 ]

def fuzzUnit (r : Rng) (n : Nat) : Rng × Stats := Id.run do
  let mut rng := r
  let mut st : Stats := {}
  let alpha := #["[Unit]", "[Service]", "Key=Value", "# comment", "; c",
    "ExecStart=/bin/sh -c 'x'", "", "  ", "Key=", "=[", "\\\\", "A=B=C"]
  for _ in [0:n] do
    let (r', buf) := genCase rng unitSeeds (fun r =>
      let (r, len) := r.below 10
      let (r, s) := r.pickStr alpha len
      (r, (s ++ "\n").toUTF8))
    rng := r'
    st := { st with total := st.total + 1 }
    match String.fromUTF8? buf with
    | none => st := { st with err := st.err + 1 }
    | some s =>
      match Svc.parseUnit s with
      | .error _ => st := { st with err := st.err + 1 }
      | .ok u =>
        st := { st with ok := st.ok + 1 }
        -- render 後必須能再 parse
        if (Svc.parseUnit (Svc.renderUnit u)).isOk == false then
          st := { st with violations := st.violations + 1 }
  return (rng, st)

end Fuzz

def main (args : List String) : IO UInt32 := do
  let seed := (args[0]?.bind (·.toNat?)).getD 20261217
  let n := (args[1]?.bind (·.toNat?)).getD 10000
  IO.println s!"fuzz seed={seed} casesPerParser={n}"
  let only := args[2]?.getD ""
  let rng : Fuzz.Rng := { state := seed.toUInt64 }
  let t0 ← IO.monoMsNow
  let run := fun (name : String) (f : Fuzz.Rng → Nat → Fuzz.Rng × Fuzz.Stats)
      (rng : Fuzz.Rng) => Id.run do
    if only.isEmpty || only == name then
      let (rng, st) := f rng n
      return (rng, st, st.report (name ++ String.ofList
        (List.replicate (7 - name.length) ' ')))
    else return (rng, ({} : Fuzz.Stats), "")
  let (rng, s1, r1) := run "http" Fuzz.fuzzHttp rng
  if !r1.isEmpty then IO.println r1
  let (rng, s2, r2) := run "hpack" Fuzz.fuzzHpack rng
  if !r2.isEmpty then IO.println r2
  let (rng, s3, r3) := run "resp" Fuzz.fuzzResp rng
  if !r3.isEmpty then IO.println r3
  let (rng, s4, r4) := run "dbus" Fuzz.fuzzDbus rng
  if !r4.isEmpty then IO.println r4
  let (rng, s5, r5) := run "json" Fuzz.fuzzJson rng
  if !r5.isEmpty then IO.println r5
  let (rng, s6, r6) := run "tar" Fuzz.fuzzTar rng
  if !r6.isEmpty then IO.println r6
  let (rng, s7, r7) := run "regex" Fuzz.fuzzRegex rng
  if !r7.isEmpty then IO.println r7
  let (_, s8, r8) := run "unit" Fuzz.fuzzUnit rng
  if !r8.isEmpty then IO.println r8
  let t1 ← IO.monoMsNow
  let total := s1.total + s2.total + s3.total + s4.total +
    s5.total + s6.total + s7.total + s8.total
  let violations := s1.violations + s2.violations + s3.violations +
    s4.violations + s5.violations + s6.violations + s7.violations +
    s8.violations
  IO.println s!"TOTAL cases={total} violations={violations} elapsedMs={t1 - t0}"
  if violations > 0 then
    IO.eprintln "FAIL: 不變量違反"
    return 1
  IO.println "ALL PASS"
  return 0
